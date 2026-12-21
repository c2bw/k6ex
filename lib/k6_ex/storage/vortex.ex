defmodule K6Ex.Storage.Vortex do
  @moduledoc false
  @behaviour K6Ex.Storage
  alias K6Ex.{Query, ReadError, Sample}
  alias Vortex.{Array, Cursor, Expr, Scan, Writer}
  @compile {:no_warn_undefined, [Vortex, Array, Cursor, Expr, Scan, Writer]}

  @tags ~w(scenario name method status group expected_response)
  @nullable {:nullable, :utf8}
  @schema [
            {"seq", :u64},
            {"timestamp_ns", :i64},
            {"metric", :utf8},
            {"value", :f64},
            {"integer_value", @nullable},
            {"tags_present", :bool},
            {"extra_tags_json", @nullable},
            {"metadata_json", @nullable}
          ] ++ Enum.map(@tags, &{&1, @nullable})
  @all ~w(seq timestamp_ns metric value tags tags_present? metadata)a
  @min -9_223_372_036_854_775_808
  @max 9_223_372_036_854_775_807
  @filename "samples.vortex"

  def descriptor,
    do: %{
      "id" => "vortex",
      "version" => 1,
      "promoted_tags" => @tags,
      "units" => "metrics.json",
      "timestamp" => "utc_epoch_nanoseconds"
    }

  def available? do
    Code.ensure_loaded?(Vortex) and Code.ensure_loaded?(Vortex.Native) and
      match?({:ok, _}, Application.ensure_all_started(:vortex))
  end

  @impl true
  def open_writer(dir, _, _) do
    path = Path.join(dir, @filename)

    with {:ok, writer} <-
           Writer.open(path, @schema, metadata: %{"k6ex" => JSON.encode!(descriptor())}) do
      {:ok, {writer, path, 0}}
    end
  end

  @impl true
  def append({writer, path, count}, batch) do
    with {:ok, array} <- Array.from_rows(Enum.map(batch, &encode/1), schema: @schema),
         :ok <- Writer.append(writer, array) do
      {:ok, {writer, path, count + length(batch)}}
    end
  end

  @impl true
  def finish({writer, path, count}) do
    with {:ok, _} <- Writer.finish(writer),
         :ok <- File.chmod(path, 0o600),
         :ok <- verify(path, count) do
      {:ok, [@filename]}
    end
  end

  @impl true
  def abort({writer, _, _}) do
    Writer.abort(writer)
    :ok
  end

  def verify(path, count) do
    with {:ok, file} <- Vortex.open(path) do
      try do
        check(file, count)
      after
        unwrap(Vortex.close(file), path)
      end
    end
  rescue
    error in ReadError -> {:error, error}
  end

  defp check(file, count) do
    cond do
      Vortex.schema(file) != @schema -> {:error, :incompatible_schema}
      not is_nil(count) and Vortex.row_count(file) != count -> {:error, :unexpected_row_count}
      true -> :ok
    end
  end

  # k6 normally emits doubles, but the JSON reader also accepts exact integers
  # beyond 2^53. Keep their representation as well as a numeric scan column.
  defp encode(s) do
    tags = s.tags || %{}
    promoted = Map.new(@tags, fn key -> {key, if(is_binary(tags[key]), do: tags[key])} end)
    extras = Map.reject(tags, fn {key, v} -> key in @tags and is_binary(v) end)

    Map.merge(promoted, %{
      "seq" => s.seq,
      "timestamp_ns" => s.timestamp_ns,
      "metric" => s.metric,
      "value" => s.value * 1.0,
      "integer_value" => if(is_integer(s.value), do: Integer.to_string(s.value)),
      "tags_present" => s.tags_present?,
      "extra_tags_json" => if(s.tags, do: JSON.encode!(extras)),
      "metadata_json" => if(s.metadata != %{}, do: JSON.encode!(s.metadata))
    })
  end

  defp columns(:tags), do: ["extra_tags_json" | @tags]
  defp columns(:tags_present?), do: ["tags_present"]
  defp columns(:metadata), do: ["metadata_json"]
  defp columns(:value), do: ["value", "integer_value"]
  defp columns(key), do: [Atom.to_string(key)]

  defp decode(:tags, %{"extra_tags_json" => nil}), do: nil

  defp decode(:tags, row) do
    Enum.reduce(@tags, JSON.decode!(row["extra_tags_json"]), fn key, tags ->
      if row[key], do: Map.put(tags, key, row[key]), else: tags
    end)
  end

  defp decode(:tags_present?, row), do: row["tags_present"]

  defp decode(:metadata, row),
    do: if(row["metadata_json"], do: JSON.decode!(row["metadata_json"]), else: %{})

  defp decode(:value, %{"integer_value" => int}) when is_binary(int), do: String.to_integer(int)
  defp decode(key, row), do: Map.fetch!(row, Atom.to_string(key))

  @impl true
  def stream_batches(paths, opts) do
    {:ok, q} = Query.new(opts)
    Stream.flat_map(List.wrap(paths), &batches(&1, q, nil))
  end

  def samples(path, q, count) do
    batches(path, q, count) |> Stream.flat_map(& &1)
  end

  defp batches(path, q, count) do
    # Out-of-domain bounds cannot be passed to an i64 literal.
    if (q.from_ns && q.from_ns > @max) || (q.until_ns && q.until_ns <= @min) ||
         (q.metric && !String.valid?(q.metric)) do
      []
    else
      {push, residual} = Enum.split_with(q.tags, fn {k, v} -> k in @tags and is_binary(v) end)
      fields = q.fields || @all
      selected = if residual == [], do: fields, else: Enum.uniq([:tags | fields])
      filter = %Query{tags: Map.new(residual)}

      Stream.resource(
        fn -> open_scan(path, q, count, push, selected) end,
        fn {file, cursor} = state ->
          case Cursor.next(cursor) do
            :eof ->
              {:halt, {file, cursor, :done}}

            {:error, reason} ->
              fail(path, reason)

            {:ok, array} ->
              rows = unwrap(Array.to_rows(array, max_bytes: 64 * 1024 * 1024), path)

              batch =
                for row <- rows,
                    sample = decode_row(path, row, selected),
                    Query.matches?(filter, sample) do
                  if q.fields, do: Map.take(sample, fields), else: struct!(Sample, sample)
                end

              {[batch], state}
          end
        end,
        fn state -> close(state, path) end
      )
    end
  end

  defp decode_row(path, row, fields) do
    Map.new(fields, &{&1, decode(&1, row)})
  rescue
    _ -> fail(path, :invalid_vortex_row)
  end

  defp open_scan(path, q, count, push, fields) do
    file = unwrap(Vortex.open(path), path)

    try do
      unwrap(check(file, count), path)
      plan = Vortex.scan(file)

      plan =
        if q.metric, do: Vortex.filter(plan, Expr.eq(Expr.col("metric"), q.metric)), else: plan

      plan =
        if q.from_ns && q.from_ns > @min,
          do: Vortex.filter(plan, Expr.gte(Expr.col("timestamp_ns"), Expr.lit(q.from_ns, :i64))),
          else: plan

      plan =
        if q.until_ns && q.until_ns <= @max,
          do: Vortex.filter(plan, Expr.lt(Expr.col("timestamp_ns"), Expr.lit(q.until_ns, :i64))),
          else: plan

      plan =
        Enum.reduce(push, plan, fn {k, v}, p -> Vortex.filter(p, Expr.eq(Expr.col(k), v)) end)

      plan = Vortex.select(plan, Enum.flat_map(fields, &columns/1))
      {file, unwrap(Scan.cursor(plan), path)}
    rescue
      error ->
        Vortex.close(file)
        fail(path, error)
    end
  end

  defp close({file, cursor}, path) do
    try do
      unwrap(Cursor.cancel(cursor), path)
    after
      close({file, cursor, :done}, path)
    end
  end

  defp close({file, cursor, :done}, path) do
    try do
      unwrap(Cursor.close(cursor), path)
    after
      unwrap(Vortex.close(file), path)
    end
  end

  defp unwrap(:ok, _), do: :ok
  defp unwrap({:ok, result}, _), do: result
  defp unwrap({:error, reason}, path), do: fail(path, reason)
  defp fail(path, reason), do: raise(ReadError, source: path, reason: {:vortex, reason})
end
