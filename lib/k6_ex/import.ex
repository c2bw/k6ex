defmodule K6Ex.Import do
  @moduledoc false

  alias K6Ex.{Metric, ReadError, Sample}

  @read_bytes 65_536
  @default_limits %{
    max_line_bytes: 1_048_576,
    chunk_bytes: @read_bytes,
    max_metrics: 10_000,
    batch_rows: 16_384,
    batch_bytes: 8_388_608
  }

  @epoch_days Date.to_gregorian_days(~D[1970-01-01])
  @i64_min -9_223_372_036_854_775_808
  @i64_max 9_223_372_036_854_775_807
  @max_float_integer trunc(1.7976931348623157e308)

  @type report :: %{
          metrics: %{String.t() => Metric.t()},
          count: non_neg_integer(),
          min_timestamp_ns: integer() | nil,
          max_timestamp_ns: integer() | nil,
          unresolved_metrics: [String.t()],
          skipped: non_neg_integer()
        }

  @doc "Validates an entire source, returning declarations and aggregate import metadata."
  @spec validate(Path.t(), keyword()) ::
          {:ok, report()} | {:error, ReadError.t() | {:invalid_option, atom()}}
  def validate(path, opts \\ []) do
    with {:ok, report, nil} <- reduce(path, opts, nil, fn _, nil -> nil end), do: {:ok, report}
  end

  @doc "Validates like `validate/2` and reduces the samples in the same pass."
  @spec reduce(Path.t(), keyword(), acc, (Sample.t(), acc -> acc)) ::
          {:ok, report(), acc} | {:error, ReadError.t() | {:invalid_option, atom()}}
        when acc: term()
  def reduce(path, opts, initial, fun) do
    accept = fn {sample, _, _}, acc -> {:ok, fun.(sample, acc)} end

    with {:ok, config} <- config(opts),
         {:ok, state, acc} <- scan(path, config, initial, accept) do
      {:ok, report(state), acc}
    else
      {:error, reason, _sink} -> {:error, reason}
      {:error, _} = error -> error
    end
  end

  @doc """
  Streams samples lazily. Enumeration may raise `K6Ex.ReadError`.

  `ahead: true` decodes on several cores, for readers that want most of the file.
  """
  @spec samples(Path.t(), keyword()) :: Enumerable.t()
  def samples(path, opts \\ []) do
    {ahead?, opts} = Keyword.pop(opts, :ahead, false)
    config = config!(opts)

    path
    |> lines(config)
    |> then(&if(ahead?, do: decode_ahead(&1), else: &1))
    |> points(path, config)
    |> Stream.map(fn {sample, _line, _bytes} -> sample end)
  end

  @doc "Streams batches within the configured row and point record byte limits."
  @spec batches(Path.t(), keyword()) :: Enumerable.t()
  def batches(path, opts \\ []) do
    config = config!(opts)

    path
    |> lines(config)
    |> points(path, config)
    |> Stream.chunk_while(
      empty_batch(),
      fn point, batch ->
        case add_to_batch(path, config, point, batch) do
          {:ok, nil, next} -> {:cont, next}
          {:ok, ready, next} -> {:cont, ready, next}
          {:error, error} -> raise error
        end
      end,
      fn batch ->
        case flush(batch) do
          nil -> {:cont, empty_batch()}
          ready -> {:cont, ready, empty_batch()}
        end
      end
    )
  end

  @doc """
  Streams a source through a batch writer and returns the report and committed artifacts.

  Storage callback failures are tagged with the callback name.
  """
  @spec write(Path.t(), module(), Path.t(), map(), keyword()) ::
          {:ok, report(), [Path.t()]} | {:error, term()}
  def write(path, adapter, staging_dir, schema, opts \\ []) do
    with {:ok, report, artifacts, _} <-
           write_reduce(path, adapter, staging_dir, schema, opts, nil, fn _, acc -> acc end) do
      {:ok, report, artifacts}
    end
  end

  @doc false
  def write_reduce(path, adapter, dir, schema, opts, initial, reduce) do
    with {:ok, config} <- config(opts),
         {:ok, writer} <- storage(adapter, :open_writer, [dir, schema, opts]) do
      accept = fn {sample, _, _} = point, {sink, acc} ->
        case write_point(adapter, path, config, point, sink) do
          {:ok, next} -> {:ok, {next, reduce.(sample, acc)}}
          {:error, reason, last} -> {:error, reason, {last, acc}}
        end
      end

      try do
        case scan(path, config, {{writer, empty_batch()}, initial}, accept) do
          {:ok, state, {{last, batch}, acc}} ->
            with {:ok, report, artifacts} <- finish(adapter, last, batch, state),
                 do: {:ok, report, artifacts, acc}

          {:error, reason, {{last, _}, _}} ->
            abort(adapter, last, reason)
        end
      catch
        kind, reason ->
          abort(adapter, writer, reason)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end
    end
  end

  defp write_point(adapter, path, config, point, {writer, batch} = sink) do
    with {:ok, ready, next} <- add_to_batch(path, config, point, batch),
         {:ok, writer} <- append(adapter, writer, ready) do
      {:ok, {writer, next}}
    else
      {:error, reason} -> {:error, reason, sink}
    end
  end

  defp finish(adapter, writer, batch, state) do
    case append(adapter, writer, flush(batch)) do
      {:ok, writer} ->
        case storage(adapter, :finish, [writer]) do
          {:ok, artifacts} -> {:ok, report(state), artifacts}
          {:error, reason} -> abort(adapter, writer, reason)
        end

      {:error, reason} ->
        abort(adapter, writer, reason)
    end
  end

  defp append(_adapter, writer, nil), do: {:ok, writer}
  defp append(adapter, writer, batch), do: storage(adapter, :append, [writer, batch])

  defp abort(adapter, writer, reason) do
    try do
      adapter.abort(writer)
    catch
      _, _ -> :ok
    end

    {:error, reason}
  end

  defp storage(adapter, callback, args) do
    case apply(adapter, callback, args) do
      {:ok, _} = result -> result
      {:error, reason} -> {:error, {:storage, callback, reason}}
      _ -> {:error, {:storage, callback, :invalid_return}}
    end
  catch
    kind, reason -> {:error, {:storage, callback, {kind, reason}}}
  end

  defp empty_batch, do: {[], 0, 0}
  defp flush({[], 0, 0}), do: nil
  defp flush({samples, _rows, _bytes}), do: Enum.reverse(samples)

  defp add_to_batch(path, config, {_sample, line, bytes}, _batch)
       when bytes > config.batch_bytes do
    {:error, error(path, line, nil, {:batch_too_large, config.batch_bytes})}
  end

  defp add_to_batch(_path, config, {sample, _line, bytes}, {samples, rows, used} = batch) do
    next = {[sample | samples], rows + 1, used + bytes}

    cond do
      rows == config.batch_rows or used + bytes > config.batch_bytes ->
        {:ok, flush(batch), {[sample], 1, bytes}}

      rows + 1 == config.batch_rows or used + bytes == config.batch_bytes ->
        {:ok, flush(next), empty_batch()}

      true ->
        {:ok, nil, next}
    end
  end

  defp scan(path, config, sink, accept) do
    path
    |> lines(config)
    |> decode_ahead()
    |> Enum.reduce_while({:ok, initial_state(), sink}, fn event, {:ok, state, sink} ->
      case consume(event, state, path, config) do
        {:point, {sample, _, _} = point, state} ->
          case accept.(point, sink) do
            {:ok, sink} -> {:cont, {:ok, count(state, sample), sink}}
            {:error, reason, sink} -> {:halt, {:error, reason, sink}}
          end

        {:continue, state} ->
          {:cont, {:ok, state, sink}}

        {:error, error} ->
          {:halt, {:error, error, sink}}
      end
    end)
  end

  # Decoding is most of the work of a full scan, so it uses several cores. Order
  # is kept, and the amount decoded ahead is bounded.
  defp decode_ahead(events) do
    events
    |> Stream.chunk_every(1_000)
    |> Task.async_stream(&Enum.map(&1, fn event -> decode_event(event) end),
      max_concurrency: min(System.schedulers_online(), 8),
      timeout: :infinity
    )
    |> Stream.flat_map(fn {:ok, events} -> events end)
  end

  defp decode_event({:line, input, line, bytes}),
    do: {:decoded, decode_record(input), line, bytes}

  defp decode_event(event), do: event

  defp points(events, path, config) do
    events
    |> Stream.transform(initial_state(), fn event, state ->
      case consume(event, state, path, config) do
        {:point, point, state} -> {[point], state}
        {:continue, state} -> {[], state}
        {:error, error} -> raise error
      end
    end)
  end

  defp initial_state do
    %{metrics: %{}, seq: 0, count: 0, min: nil, max: nil, skipped: 0}
  end

  defp count(%{count: 0} = state, sample) do
    %{state | count: 1, min: sample.timestamp_ns, max: sample.timestamp_ns}
  end

  defp count(state, sample) do
    %{
      state
      | count: state.count + 1,
        min: min(state.min, sample.timestamp_ns),
        max: max(state.max, sample.timestamp_ns)
    }
  end

  defp report(state) do
    {unresolved, metrics} =
      Enum.reduce(state.metrics, {[], %{}}, fn
        {name, nil}, {unresolved, metrics} -> {[name | unresolved], metrics}
        {name, metric}, {unresolved, metrics} -> {unresolved, Map.put(metrics, name, metric)}
      end)

    %{
      metrics: metrics,
      count: state.count,
      min_timestamp_ns: state.min,
      max_timestamp_ns: state.max,
      unresolved_metrics: Enum.sort(unresolved),
      skipped: state.skipped
    }
  end

  defp consume({:fatal, error}, _state, _path, _config), do: {:error, error}

  defp consume({:oversized, line}, state, path, config) do
    reject(state, config, error(path, line, nil, {:line_too_large, config.max_line_bytes}))
  end

  defp consume({:line, _, _, _} = event, state, path, config),
    do: event |> decode_event() |> consume(state, path, config)

  defp consume({:decoded, result, line, bytes}, state, path, config) do
    case result do
      {:ok, %Sample{} = sample} ->
        sample = %{sample | seq: state.seq}
        state = %{state | seq: state.seq + 1}

        case register(state, sample.metric, nil, config) do
          {:ok, state} -> {:point, {sample, line, bytes}, state}
          {:error, reason} -> {:error, error(path, line, "metric", reason)}
        end

      {:ok, %Metric{name: name} = metric} ->
        case register(state, name, metric, config) do
          {:ok, state} ->
            {:continue, state}

          {:error, :conflicting_metric} ->
            reject(state, config, error(path, line, "metric", :conflicting_metric))

          {:error, reason} ->
            {:error, error(path, line, "metric", reason)}
        end

      {:error, field, reason, point?} ->
        state = if point?, do: %{state | seq: state.seq + 1}, else: state
        reject(state, config, error(path, line, field, reason))
    end
  end

  defp register(state, name, definition, config) do
    case Map.fetch(state.metrics, name) do
      {:ok, existing} when is_nil(definition) or definition === existing ->
        {:ok, state}

      {:ok, nil} ->
        {:ok, put_in(state.metrics[name], definition)}

      {:ok, _existing} ->
        {:error, :conflicting_metric}

      :error when map_size(state.metrics) >= config.max_metrics ->
        {:error, {:too_many_metrics, config.max_metrics}}

      :error ->
        {:ok, put_in(state.metrics[name], definition)}
    end
  end

  defp reject(state, %{mode: :salvage}, _error),
    do: {:continue, %{state | skipped: state.skipped + 1}}

  defp reject(_state, _config, error), do: {:error, error}

  defp decode_record(input) do
    case JSON.decode(input) do
      {:ok, %{"type" => "Point"} = record} ->
        case point(record) do
          {:error, field, reason} -> {:error, field, reason, true}
          result -> result
        end

      {:ok, %{"type" => "Metric"} = record} ->
        case metric(record) do
          {:error, field, reason} -> {:error, field, reason, false}
          result -> result
        end

      {:ok, %{"type" => type}} when is_binary(type) ->
        {:error, "type", :unsupported_record_type, false}

      {:ok, record} when is_map(record) ->
        {:error, "type", :expected_string, false}

      {:ok, _} ->
        {:error, nil, :expected_object, false}

      {:error, _} ->
        {:error, nil, :invalid_json, false}
    end
  end

  defp point(record) do
    with {:ok, name} <- string(record["metric"], "metric"),
         {:ok, data} <- object(record["data"], "data"),
         {:ok, timestamp_ns} <- timestamp(data["time"]),
         {:ok, value} <- number(data["value"]),
         {:ok, tags} <- tags(data["tags"]) do
      {:ok,
       %Sample{
         seq: 0,
         timestamp_ns: timestamp_ns,
         metric: name,
         value: value,
         tags: tags,
         tags_present?: Map.has_key?(data, "tags"),
         metadata: metadata(record, data, ["time", "value", "tags"])
       }}
    end
  end

  defp metric(record) do
    with {:ok, name} <- string(record["metric"], "metric"),
         {:ok, data} <- object(record["data"], "data"),
         {:ok, type} <- string(data["type"], "data.type"),
         {:ok, contains} <- optional_string(data["contains"], "data.contains") do
      {:ok,
       %Metric{
         name: name,
         type: type,
         contains: contains,
         thresholds: data["thresholds"],
         submetrics: data["submetrics"],
         metadata: metadata(record, data, ["type", "contains", "thresholds", "submetrics"])
       }}
    end
  end

  defp metadata(record, data, known_data) do
    %{}
    |> put_extra("record", Map.drop(record, ["type", "metric", "data"]))
    |> put_extra("data", Map.drop(data, known_data))
  end

  defp put_extra(metadata, _key, extra) when map_size(extra) == 0, do: metadata
  defp put_extra(metadata, key, extra), do: Map.put(metadata, key, extra)

  defp string(value, _field) when is_binary(value), do: {:ok, value}
  defp string(_value, field), do: {:error, field, :expected_string}

  defp optional_string(nil, _field), do: {:ok, nil}
  defp optional_string(value, field), do: string(value, field)

  defp object(value, _field) when is_map(value), do: {:ok, value}
  defp object(_value, field), do: {:error, field, :expected_object}

  defp number(value) when is_float(value), do: {:ok, value}

  defp number(value)
       when is_integer(value) and value >= -@max_float_integer and value <= @max_float_integer,
       do: {:ok, value}

  defp number(_value), do: {:error, "data.value", :expected_number}

  defp tags(value) when is_map(value) or is_nil(value), do: {:ok, value}
  defp tags(_value), do: {:error, "data.tags", :expected_tags}

  defguardp digits(a, b) when a in ?0..?9 and b in ?0..?9

  # Matched by hand because this runs for every sample.
  defp timestamp(
         <<y1, y2, y3, y4, ?-, mo1, mo2, ?-, d1, d2, t, h1, h2, ?:, m1, m2, ?:, s1, s2,
           rest::binary>>
       )
       when digits(y1, y2) and digits(y3, y4) and digits(mo1, mo2) and digits(d1, d2) and
              t in [?T, ?t] and digits(h1, h2) and digits(m1, m2) and digits(s1, s2) do
    date = {two(y1, y2) * 100 + two(y3, y4), two(mo1, mo2), two(d1, d2)}
    {hour, minute, second} = {two(h1, h2), two(m1, m2), two(s1, s2)}

    with true <- :calendar.valid_date(date) and hour < 24 and minute < 60 and second < 60,
         {:ok, fraction, zone} <- fraction(rest),
         {:ok, offset} <- offset_seconds(zone) do
      days = :calendar.date_to_gregorian_days(date) - @epoch_days
      seconds = days * 86_400 + hour * 3600 + minute * 60 + second - offset
      ns = seconds * 1_000_000_000 + fraction

      if ns >= @i64_min and ns <= @i64_max,
        do: {:ok, ns},
        else: {:error, "data.time", :timestamp_out_of_range}
    else
      _ -> {:error, "data.time", :invalid_timestamp}
    end
  end

  defp timestamp(_value), do: {:error, "data.time", :invalid_timestamp}

  defp two(a, b), do: (a - ?0) * 10 + b - ?0

  defp fraction(<<?., digit, rest::binary>>) when digit in ?0..?9,
    do: fraction(rest, digit - ?0, 100_000_000)

  defp fraction(<<?., _::binary>>), do: :error
  defp fraction(rest), do: {:ok, 0, rest}

  defp fraction(<<digit, rest::binary>>, value, scale) when digit in ?0..?9 and scale > 1,
    do: fraction(rest, value * 10 + digit - ?0, div(scale, 10))

  defp fraction(rest, value, scale), do: {:ok, value * scale, rest}

  defp offset_seconds(zone) when zone in ["Z", "z"], do: {:ok, 0}

  defp offset_seconds(<<sign, h1, h2, ?:, m1, m2>>)
       when sign in [?+, ?-] and digits(h1, h2) and digits(m1, m2) do
    {hour, minute} = {two(h1, h2), two(m1, m2)}

    if hour < 24 and minute < 60 do
      direction = if sign == ?-, do: -1, else: 1
      {:ok, direction * (hour * 3600 + minute * 60)}
    else
      :error
    end
  end

  defp offset_seconds(_), do: :error

  defp config(opts) do
    mode = Keyword.get(opts, :mode, :strict)

    with true <- mode in [:strict, :salvage],
         limits =
           Map.new(@default_limits, fn {key, value} -> {key, Keyword.get(opts, key, value)} end),
         nil <- Enum.find(limits, fn {_, value} -> not (is_integer(value) and value > 0) end) do
      {:ok, Map.put(limits, :mode, mode)}
    else
      false -> {:error, {:invalid_option, :mode}}
      {key, _} -> {:error, {:invalid_option, key}}
    end
  end

  defp config!(opts) do
    case config(opts) do
      {:ok, config} ->
        config

      {:error, {:invalid_option, key}} ->
        raise ArgumentError, "invalid import option #{inspect(key)}"
    end
  end

  defp lines(path, config) do
    Stream.resource(
      fn -> open(path, config) end,
      &next_line/1,
      fn
        %{file: file, inflate: z} ->
          if z, do: :zlib.close(z)
          File.close(file)

        _ ->
          :ok
      end
    )
  end

  defp open(path, config) do
    case File.open(path, [:read, :binary, :raw]) do
      {:ok, file} ->
        %{
          file: file,
          inflate: if(gzip?(path), do: open_inflate()),
          path: path,
          config: config,
          line: 1,
          chunk: "",
          parts: [],
          size: 0,
          done?: false
        }

      {:error, reason} ->
        {:open_error, error(path, nil, nil, {:file, :open, reason})}
    end
  end

  defp read(%{inflate: nil} = state), do: IO.binread(state.file, state.config.chunk_bytes)

  # Reads less at a time because the data grows. Unlike the `:compressed` file
  # mode, this reports a file that was cut off.
  defp read(%{inflate: z} = state) do
    case IO.binread(state.file, 16_384) do
      :eof ->
        :zlib.inflateEnd(z)
        :eof

      bytes when is_binary(bytes) ->
        case z |> :zlib.inflate(bytes) |> IO.iodata_to_binary() do
          "" -> read(state)
          chunk -> chunk
        end

      error ->
        error
    end
  rescue
    ErlangError -> {:error, :corrupt_gzip}
  end

  defp open_inflate do
    z = :zlib.open()
    # A gzip file can have several members, as after `cat a.gz b.gz`. By default the
    # rest of the file would be dropped after the first.
    :ok = :zlib.inflateInit(z, 31, :reset)
    z
  end

  defp gzip?(path) do
    match?({:ok, <<0x1F, 0x8B>>}, File.open(path, [:read, :binary, :raw], &read_magic/1))
  end

  defp read_magic(file) do
    case :file.read(file, 2) do
      {:ok, bytes} -> bytes
      _ -> ""
    end
  end

  defp next_line(:done), do: {:halt, :done}
  defp next_line(%{done?: true} = state), do: {:halt, state}
  defp next_line({:open_error, error}), do: {[{:fatal, error}], :done}

  defp next_line(%{chunk: ""} = state) do
    case read(state) do
      :eof when state.line == 1 and state.size == 0 ->
        {[{:fatal, error(state.path, nil, nil, :empty_output)}], %{state | done?: true}}

      :eof when state.size == 0 ->
        {:halt, state}

      :eof ->
        {[line_event(state)], %{state | done?: true}}

      {:error, reason} ->
        {[{:fatal, error(state.path, state.line, nil, {:file, :read, reason})}],
         %{state | done?: true}}

      chunk when is_binary(chunk) ->
        next_line(%{state | chunk: chunk})
    end
  end

  defp next_line(state) do
    case :binary.match(state.chunk, "\n") do
      {index, 1} ->
        {part, <<?\n, rest::binary>>} = :erlang.split_binary(state.chunk, index)
        state = add_part(state, part)
        {[line_event(state)], %{state | chunk: rest, parts: [], size: 0, line: state.line + 1}}

      :nomatch ->
        state = add_part(state, state.chunk)

        if state.parts == :oversized and state.config.mode == :strict do
          {[line_event(state)], %{state | done?: true}}
        else
          next_line(%{state | chunk: ""})
        end
    end
  end

  defp add_part(%{parts: :oversized} = state, _part), do: state

  defp add_part(state, part) do
    size = state.size + byte_size(part)

    if size > state.config.max_line_bytes do
      %{state | parts: :oversized, size: size}
    else
      %{state | parts: [part | state.parts], size: size}
    end
  end

  defp line_event(%{parts: :oversized, line: line}), do: {:oversized, line}

  defp line_event(state) do
    input = state.parts |> Enum.reverse() |> IO.iodata_to_binary()
    {:line, input, state.line, state.size}
  end

  defp error(path, line, field, reason) do
    %ReadError{source: path, line: line, field: field, reason: reason}
  end
end
