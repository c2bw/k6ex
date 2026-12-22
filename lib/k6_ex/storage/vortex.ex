defmodule K6Ex.Storage.Vortex do
  @moduledoc false
  @behaviour K6Ex.Storage
  alias K6Ex.{Query, ReadError, Sample}
  alias Vortex.{Array, Cursor, Expr, Scan, Writer}
  @compile {:no_warn_undefined, [Vortex, Vortex.Storage, Array, Cursor, Expr, Scan, Writer]}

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
    with {:ok, array} <- Array.from_columns(encode(batch), schema: @schema),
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

  # Column by column, because a map for every row takes longer to build than to store.
  #
  # k6 normally emits doubles, but the JSON reader also accepts exact integers
  # beyond 2^53. Keep their representation as well as a numeric scan column.
  defp encode(batch) do
    [
      {"seq", Enum.map(batch, & &1.seq)},
      {"timestamp_ns", Enum.map(batch, & &1.timestamp_ns)},
      {"metric", Enum.map(batch, & &1.metric)},
      {"value", Enum.map(batch, &(&1.value * 1.0))},
      {"integer_value",
       Enum.map(batch, &if(is_integer(&1.value), do: Integer.to_string(&1.value)))},
      {"tags_present", Enum.map(batch, & &1.tags_present?)},
      {"extra_tags_json", Enum.map(batch, &if(&1.tags, do: extra_tags(&1.tags)))},
      {"metadata_json", Enum.map(batch, &if(&1.metadata != %{}, do: JSON.encode!(&1.metadata)))}
    ] ++ Enum.map(@tags, fn key -> {key, Enum.map(batch, &promoted(&1.tags, key))} end)
  end

  defp promoted(tags, key) do
    case tags do
      %{^key => value} when is_binary(value) -> value
      _ -> nil
    end
  end

  defp extra_tags(tags) do
    extra = for {key, value} <- tags, key not in @tags or not is_binary(value), do: {key, value}
    if extra == [], do: "{}", else: JSON.encode!(Map.new(extra))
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

  @doc "A source in object storage, which `Vortex.open/1` reads by range."
  def remote(s3, key) do
    with :ok <- K6Ex.Results.storage_available(:vortex) do
      opts = [
        backend: :s3,
        endpoint: s3.endpoint,
        bucket: s3.bucket,
        region: s3.region,
        credentials: s3.credentials.(),
        allow_http: String.starts_with?(s3.endpoint, "http://"),
        request_timeout: min(s3.timeout, 120_000)
      ]

      case Vortex.Storage.new(opts) do
        {:ok, client} ->
          {:ok, Vortex.Storage.object(client, key)}

        {:error, error} ->
          {:error,
           %K6Ex.Error{
             kind: :remote_failure,
             message: "Vortex cannot use this object storage",
             causes: [error]
           }}
      end
    end
  end

  @doc "Tags with a column of their own, for string values."
  def promoted_tags, do: @tags

  @doc """
  Splits the conditions of a query into those that the native scan applies exactly, and the
  rest, which need decoded samples.
  """
  def pushdown(q) do
    {tags, other_tags} = Enum.split_with(q.tags, fn {k, v} -> k in @tags and is_binary(v) end)
    {values, other_values} = Enum.split_with(q.value, fn {_, n} -> exact?(n) end)

    {%{q | tags: Map.new(tags), value: values},
     %Query{tags: Map.new(other_tags), value: other_values}}
  end

  # The value column holds doubles. Rounding an integer sample cannot move it across a
  # bound of this size.
  defp exact?(n), do: abs(n) < 9_007_199_254_740_992

  @doc "Whether no sample can match, which also covers bounds beyond the column type."
  def empty?(q) do
    (q.from_ns != nil and q.from_ns > @max) or (q.until_ns != nil and q.until_ns <= @min) or
      (q.metric != nil and not String.valid?(q.metric))
  end

  @doc """
  Computes aggregates in the native engine. `spec` has `:base`, `:window`, `:tags`, `:metric?`
  and `:aggregates`, whose items are `:count`, `:nonzero`, `{function, nil}`,
  `{:quantile, fraction}` or `{:between, low, high}`. Returns rows as lists: the window, the
  keys, then the aggregates.
  """
  def aggregate(path, q, spec, limits, timeout) do
    with_plan(path, q, fn plan ->
      window = if spec.window, do: [{"window", window(spec)}], else: []
      keys = window ++ if(spec.metric?, do: ["metric"], else: []) ++ spec.tags

      aggregates =
        spec.aggregates |> Enum.with_index() |> Enum.map(fn {a, i} -> {"a#{i}", native(a)} end)

      names = Enum.map(aggregates, &elem(&1, 0))

      if keys == [] do
        with {:ok, row} <-
               Vortex.aggregate(plan, aggregates,
                 max_bytes: limits.max_bytes,
                 timeout: timeout
               ),
             do: {:ok, [Enum.map(names, &row[&1])]}
      else
        opts = [max_rows: limits.max_rows, max_bytes: limits.max_bytes, timeout: timeout]

        with {:ok, table} <- Vortex.group_by(plan, keys, aggregates, opts),
             {:ok, columns} <- Array.to_columns(table, max_bytes: 1_073_741_824) do
          order = Enum.map(keys, &if(is_tuple(&1), do: elem(&1, 0), else: &1)) ++ names
          {:ok, Enum.zip_with(Enum.map(order, &columns[&1]), & &1)}
        end
      end
    end)
  end

  @doc "Counts matching samples natively."
  def count(path, q, timeout), do: with_plan(path, q, &Vortex.count(&1, timeout: timeout))

  @doc """
  Counts samples without a string for a promoted tag that have another value for it, such as a
  number or null. The column alone cannot tell them from samples without the tag.
  """
  def hidden_tags(path, q, tag, timeout) do
    with_plan(path, q, fn plan ->
      text = JSON.encode!(tag) <> ":"

      plan
      |> Vortex.filter(Expr.is_null(Expr.col(tag)))
      |> Vortex.filter(Expr.contains(Expr.col("extra_tags_json"), text))
      |> Vortex.count(timeout: timeout)
    end)
  end

  @doc "Streams batches of the given columns as `{length, %{column => list}}`."
  def columns(path, q, names) do
    Stream.resource(
      fn -> open_scan(path, q, nil, &Vortex.select(&1, names)) end,
      fn {_, cursor} = state ->
        case Cursor.next(cursor) do
          :eof ->
            {:halt, Tuple.insert_at(state, 2, :done)}

          {:error, reason} ->
            fail(path, reason)

          {:ok, array} ->
            {[{Array.length(array), unwrap(Array.to_columns(array), path)}], state}
        end
      end,
      fn state -> close(state, path) end
    )
  end

  defp with_plan(path, q, fun) do
    file = unwrap(Vortex.open(path), path)

    try do
      unwrap(check(file, nil), path)
      fun.(filtered(file, q))
    after
      unwrap(Vortex.close(file), path)
    end
  end

  defp window(%{base: base, window: size}) do
    Expr.divide(
      Expr.subtract(Expr.col("timestamp_ns"), Expr.lit(base, :i64)),
      Expr.lit(size, :i64)
    )
  end

  defp native(:count), do: :count
  defp native(:nonzero), do: {:count, where: compare(:!=, 0)}
  defp native({:quantile, fraction}), do: {:quantile, "value", fraction}

  defp native({:between, low, high}) do
    conditions =
      if(low, do: [compare(:>=, low)], else: []) ++ if(high, do: [compare(:<, high)], else: [])

    {:count, where: Expr.all_of(conditions)}
  end

  defp native({function, nil}), do: {function, "value"}

  defp compare(operator, n) do
    function = %{==: :eq, !=: :neq, <: :lt, <=: :lte, >: :gt, >=: :gte}[operator]
    apply(Expr, function, [Expr.col("value"), Expr.lit(n * 1.0, :f64)])
  end

  defp batches(path, q, count) do
    if empty?(q) do
      []
    else
      {push, filter} = pushdown(q)
      fields = q.fields || @all

      # What the remaining conditions need is read, and removed again.
      selected =
        Enum.uniq(
          if(filter.tags == %{}, do: [], else: [:tags]) ++
            if(filter.value == [], do: [], else: [:value]) ++ fields
        )

      Stream.resource(
        fn ->
          columns = Enum.flat_map(selected, &columns/1)
          open_scan(path, push, count, &Vortex.select(&1, columns))
        end,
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

  defp open_scan(path, q, count, select) do
    file = unwrap(Vortex.open(path), path)

    try do
      unwrap(check(file, count), path)
      {file, unwrap(file |> filtered(q) |> select.() |> Scan.cursor(), path)}
    rescue
      error ->
        Vortex.close(file)
        fail(path, error)
    end
  end

  # Out-of-domain bounds cannot be passed to an i64 literal, see `empty?/1`.
  defp filtered(file, q) do
    conditions =
      if(q.metric, do: [Expr.eq(Expr.col("metric"), q.metric)], else: []) ++
        if(q.from_ns && q.from_ns > @min,
          do: [Expr.gte(Expr.col("timestamp_ns"), Expr.lit(q.from_ns, :i64))],
          else: []
        ) ++
        if(q.until_ns && q.until_ns <= @max,
          do: [Expr.lt(Expr.col("timestamp_ns"), Expr.lit(q.until_ns, :i64))],
          else: []
        ) ++
        Enum.map(q.tags, fn {key, value} -> Expr.eq(Expr.col(key), value) end) ++
        Enum.map(q.value, fn {operator, n} -> compare(operator, n) end)

    Enum.reduce(conditions, Vortex.scan(file), &Vortex.filter(&2, &1))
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
  defp fail({:object, _, key}, reason), do: fail(key, reason)
  defp fail(path, reason), do: raise(ReadError, source: path, reason: {:vortex, reason})
end
