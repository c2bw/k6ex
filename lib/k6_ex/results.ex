defmodule K6Ex.Results do
  @moduledoc """
  Imports, reopens and reads granular k6 samples from local run directories.

  Sample order is source order, even when timestamps repeat or arrive out of order.
  Use `reduce_samples/4` when you need tagged read errors.
  """

  alias K6Ex.{Error, Import, Manifest, Query, ReadError, Run, Sample, Summary}
  alias K6Ex.Storage.JSON, as: JSONStorage

  alias K6Ex.Storage.Vortex, as: Columnar

  @import_options [
    :mode,
    :max_line_bytes,
    :chunk_bytes,
    :max_metrics,
    :batch_rows,
    :batch_bytes
  ]
  @metrics_limit 67_108_864

  @doc """
  Copies samples recorded with `k6 run --out json=FILE` into a new run and checks
  them. The file can be gzip compressed, and stays in place.

    * `:results_dir` - where the run is stored, `".k6ex/runs"` by default
    * `:storage` - `:json` (default) or `:vortex` with the optional Vortex dependency
    * `:label` - describes the run
    * `:mode` - `:strict` fails at the first invalid record. `:salvage` skips and
      counts them, and marks the run as partial

  These limits protect against unusual files: `:max_line_bytes` (1 MiB),
  `:max_metrics` (10,000 names), `:chunk_bytes` (64 KiB for each read), and
  `:batch_rows` (16,384) and `:batch_bytes` (8 MiB) for each batch.
  """
  @spec import(Path.t(), keyword()) :: {:ok, Run.t()} | {:error, Error.t()}
  def import(path, opts \\ []) do
    with :ok <- validate_import(path, opts) do
      attrs = %{"label" => opts[:label], "provenance" => "import"}

      case Manifest.create(Keyword.get(opts, :results_dir, K6Ex.Config.results_dir()), attrs) do
        {:ok, run} ->
          raw_path = Path.join(run.path, "raw.ndjson")

          with :ok <- copy_import(path, raw_path),
               :ok <- File.chmod(raw_path, 0o600) do
            finalize(run, raw_path, Keyword.take(opts, [:storage | @import_options]))
          else
            {:error, reason} -> mark_failure(run, :storage_failure, reason, raw_path)
          end

        {:error, {:preparing, run, reason}} ->
          {:error, error(:storage_failure, "Could not prepare the run directory", reason, run)}

        {:error, reason} ->
          {:error, error(:storage_failure, "Could not create the run directory", reason)}
      end
    end
  end

  @doc """
  Opens a run directory after checking its manifest, storage version and artifact paths.

  A run whose writer died before finishing opens with `engine_status`
  `"interrupted"` and `data_state` `"partial"` or `"absent"`. Opening never
  changes the files. This needs Linux and the machine that recorded the run.
  Elsewhere such a run keeps its last recorded status.
  """
  @spec open(Path.t()) :: {:ok, Run.t()} | {:error, Error.t()}
  def open(path) when is_binary(path) do
    with {:ok, run} <- Manifest.open(path),
         :ok <- check_storage(run) do
      {:ok, run}
    else
      {:error, %Error{}} = failure ->
        failure

      {:error, :incompatible_schema} ->
        {:error, error(:incompatible_schema, "Unsupported run schema or storage version")}

      {:error, reason} ->
        {:error, error(:invalid_output, "Could not open run manifest", reason)}
    end
  end

  def open(_), do: {:error, error(:invalid_options, "Run path must be a string")}

  @doc "Opens the most recently created run in a results directory."
  @spec latest(Path.t()) :: {:ok, Run.t()} | {:error, Error.t()}
  def latest(results_dir \\ K6Ex.Config.results_dir()) do
    names =
      case File.ls(results_dir) do
        {:ok, names} -> names
        _ -> []
      end

    runs =
      for name <- names,
          path = Path.join(results_dir, name),
          {:ok, time} <- [Manifest.created_at(path)],
          do: {time, path}

    case runs do
      [] -> {:error, error(:invalid_options, "No runs in #{results_dir}")}
      runs -> runs |> Enum.max() |> elem(1) |> open()
    end
  end

  @doc "Loads the metric definitions keyed by their k6 metric names."
  @spec metrics(Run.t()) :: {:ok, map()} | {:error, Error.t()}
  def metrics(%Run{} = run) do
    with {:ok, path} <- artifact(run, "metrics"),
         {:ok, definitions} when is_map(definitions) <- Manifest.read_json(path, @metrics_limit) do
      {:ok, definitions}
    else
      failure ->
        {:error, error(:invalid_output, "Could not read metric definitions", failure, run)}
    end
  end

  @doc """
  Streams the samples of a run as `K6Ex.Sample` structs.

    * `:metric` - only this metric
    * `:tags` - only samples with all of these tags, as a string-keyed map
    * `:from_ns` and `:until_ns` - only this time range in UTC epoch nanoseconds,
      without its end
    * `:value` - only values that meet all of these conditions, such as `[>: 500]` or
      `[>=: 100, <: 200]`
    * `:fields` - return maps with only these keys of `K6Ex.Sample`

  Raises `K6Ex.ReadError` while streaming when the file is damaged.
  """
  @spec samples(Run.t(), keyword()) :: Enumerable.t()
  def samples(%Run{} = run, opts \\ []), do: scan(run, opts, false)

  @doc false
  # With `ahead?`, JSON is decoded on several cores. That wastes work when few samples are taken.
  def scan(run, opts, ahead?) do
    case Query.new(opts) do
      {:ok, query} ->
        Stream.flat_map([run], fn current ->
          case artifact(current, "samples") do
            {:ok, path} ->
              if current.manifest["storage"]["id"] == "vortex" do
                Columnar.samples(path, query, current.manifest["sample_count"])
              else
                JSONStorage.samples(
                  path,
                  [ahead: ahead?] ++
                    (current.manifest |> Map.get("decoder", %{}) |> decoder_opts())
                )
                |> Stream.filter(&Query.matches?(query, &1))
                |> project(query.fields)
              end

            {:error, reason} ->
              raise ReadError, source: current.path, reason: reason
          end
        end)

      {:error, :invalid_query} ->
        raise ArgumentError, "invalid sample query"
    end
  end

  defp project(samples, nil), do: samples
  defp project(samples, fields), do: Stream.map(samples, &Map.take(&1, fields))

  @doc "Reduces filtered samples with `Enum.reduce_while/3` semantics and tagged read errors."
  @spec reduce_samples(Run.t(), keyword(), acc, (Sample.t() | map(), acc -> step)) ::
          {:ok, acc} | {:error, ReadError.t() | :invalid_query}
        when acc: term(), step: {:cont, acc} | {:halt, acc}
  def reduce_samples(%Run{} = run, opts, initial, reducer) when is_function(reducer, 2) do
    with {:ok, query} <- Query.new(opts) do
      {:ok, run |> scan(query, true) |> Enum.reduce_while(initial, reducer)}
    end
  rescue
    error in ReadError -> {:error, error}
  end

  @doc false
  @spec finalize(Run.t(), Path.t(), keyword()) :: {:ok, Run.t()} | {:error, Error.t()}
  def finalize(%Run{} = run, raw_path, opts \\ []) do
    decode_opts = Keyword.take(opts, @import_options)

    storage = Keyword.get(opts, :storage, :json)

    case check_raw(raw_path, decode_opts, storage) do
      {:ok, stats, totals} ->
        stats = Map.put(stats, :analysis, Summary.analyze(totals))

        case commit_samples(run, raw_path, stats, opts, decode_opts) do
          {:ok, _} = success -> success
          {:error, reason} -> mark_failure(run, :storage_failure, reason, raw_path)
        end

      {:error, {:storage, _, _} = reason} ->
        mark_failure(run, :storage_failure, reason, raw_path)

      {:error, reason} ->
        mark_failure(run, :invalid_output, reason, raw_path)
    end
  end

  defp check_raw(path, opts, storage) do
    case File.lstat(path) do
      {:ok, %{type: :regular}} when storage == :vortex ->
        with {:ok, stats, ["samples.vortex"], totals} <-
               Import.write_reduce(
                 path,
                 Columnar,
                 Path.dirname(path),
                 %{},
                 opts,
                 Summary.initial(),
                 &Summary.add/2
               ),
             do: {:ok, stats, totals}

      {:ok, %{type: :regular}} ->
        Import.reduce(path, opts, Summary.initial(), &Summary.add/2)

      {:ok, _} ->
        {:error, :unsafe_artifact}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp commit_samples(run, raw_path, stats, opts, decode_opts) do
    metrics_path = Path.join(run.path, "metrics.json")
    vortex? = opts[:storage] == :vortex
    filename = if vortex?, do: "samples.vortex", else: "samples.ndjson.gz"
    destination = Path.join(run.path, filename)

    decoder =
      Map.new(decode_opts, fn
        {:mode, mode} -> {"mode", Atom.to_string(mode)}
        {key, value} -> {Atom.to_string(key), value}
      end)

    artifacts =
      run.manifest["artifacts"]
      |> Map.delete("raw")
      |> Map.merge(%{
        "metrics" => "metrics.json",
        "samples" => filename,
        "analysis" => "analysis.json"
      })

    attrs = %{
      "data_state" =>
        if(stats.skipped > 0, do: "partial", else: Keyword.get(opts, :data_state, "complete")),
      "sample_count" => stats.count,
      "min_timestamp_ns" => stats.min_timestamp_ns,
      "max_timestamp_ns" => stats.max_timestamp_ns,
      "unresolved_metrics" => stats.unresolved_metrics,
      "skipped_records" => stats.skipped,
      "decoder" => decoder,
      "storage" =>
        if(vortex?, do: Columnar.descriptor(), else: %{"id" => "json", "version" => 2}),
      "artifacts" => artifacts
    }

    definitions =
      Map.new(stats.metrics, fn {name, definition} -> {name, Map.from_struct(definition)} end)

    with :ok <- Manifest.write_json(metrics_path, to_json_keys(definitions)),
         :ok <- Manifest.write_json(Path.join(run.path, "analysis.json"), stats.analysis),
         :ok <- if(vortex?, do: :ok, else: JSONStorage.compress(raw_path, destination)),
         {:ok, next} <- Manifest.update(run, attrs) do
      # The manifest no longer needs the raw file. A leftover copy does no harm.
      File.rm(raw_path)
      {:ok, next}
    end
  end

  defp to_json_keys(map) when is_map(map) do
    Map.new(map, fn {key, value} -> {to_string(key), to_json_keys(value)} end)
  end

  defp to_json_keys(values) when is_list(values), do: Enum.map(values, &to_json_keys/1)
  defp to_json_keys(value), do: value

  defp mark_failure(run, kind, reason, raw_path) do
    present? = match?({:ok, %{type: :regular, size: size}} when size > 0, File.lstat(raw_path))

    artifacts =
      if present?,
        do: Map.put(run.manifest["artifacts"], "raw", Path.basename(raw_path)),
        else: run.manifest["artifacts"]

    state =
      cond do
        kind == :storage_failure -> "failed"
        not present? -> "absent"
        true -> "partial"
      end

    message =
      if kind == :storage_failure,
        do: "Could not finalize run artifacts",
        else: "Invalid or missing k6 samples"

    attrs = %{"data_state" => state, "artifacts" => artifacts, "data_error" => safe_error(reason)}

    case Manifest.update(run, attrs) do
      {:ok, next} ->
        {:error, error(kind, message, reason, next)}

      {:error, failure} ->
        {:error, %{error(kind, message, reason, run) | causes: [reason, failure]}}
    end
  end

  defp copy_import(source, destination) do
    with {:ok, %{type: :regular}} <- File.stat(source) do
      File.cp(source, destination)
    else
      {:ok, _} -> {:error, :not_regular_file}
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_import(path, opts) do
    cond do
      not is_binary(path) or not String.valid?(path) or path == "" or
          String.contains?(path, <<0>>) ->
        {:error, error(:invalid_options, "Input path must be a nonempty string")}

      not is_list(opts) or not Keyword.keyword?(opts) or
          Keyword.keys(opts) -- ([:label, :results_dir, :storage] ++ @import_options) != [] ->
        {:error, error(:invalid_options, "Unknown import options")}

      opts[:label] != nil and (not is_binary(opts[:label]) or not String.valid?(opts[:label])) ->
        {:error, error(:invalid_options, "Label must be a UTF-8 string")}

      not valid_directory?(Keyword.get(opts, :results_dir, K6Ex.Config.results_dir())) ->
        {:error, error(:invalid_options, "Results directory must be a nonempty path")}

      Keyword.get(opts, :mode, :strict) not in [:strict, :salvage] or
          Enum.any?(Keyword.take(opts, @import_options -- [:mode]), fn {_k, v} ->
            not is_integer(v) or v <= 0
          end) ->
        {:error, error(:invalid_options, "Invalid decoder options")}

      true ->
        storage_available(Keyword.get(opts, :storage, :json))
    end
  end

  @doc false
  def storage_available(:json), do: :ok

  def storage_available(:vortex) do
    if Columnar.available?(),
      do: :ok,
      else:
        {:error,
         error(
           :storage_failure,
           "Vortex storage requires the optional :vortex dependency (~> 0.1.2) and its native library"
         )}
  end

  def storage_available(_), do: {:error, error(:invalid_options, "Unsupported storage selection")}

  defp valid_directory?(value) do
    is_binary(value) and String.valid?(value) and value != "" and
      not String.contains?(value, <<0>>)
  end

  defp decoder_opts(decoder) do
    Enum.flat_map(@import_options, fn
      :mode ->
        if decoder["mode"] == "salvage", do: [mode: :salvage], else: []

      key ->
        case decoder[Atom.to_string(key)] do
          n when is_integer(n) and n > 0 -> [{key, n}]
          _ -> []
        end
    end)
  end

  defp artifact(run, name) do
    case run.manifest["artifacts"][name] do
      nil -> {:error, :artifact_unavailable}
      path -> Manifest.artifact_path(run.path, path)
    end
  end

  # Version 1 kept plain NDJSON. Version 2 compresses it.
  defp check_storage(%Run{manifest: %{"storage" => %{"id" => "json", "version" => version}}})
       when version in [1, 2] do
    :ok
  end

  defp check_storage(
         %Run{
           manifest: %{"storage" => %{"id" => "vortex", "version" => 1}, "sample_count" => count}
         } = run
       )
       when is_integer(count) and count >= 0 do
    with :ok <- storage_available(:vortex),
         {:ok, path} <- artifact(run, "samples"),
         do: Columnar.verify(path, count)
  end

  defp check_storage(_), do: {:error, :incompatible_schema}

  defp error(kind, message, reason \\ nil, run \\ nil) do
    %Error{
      kind: kind,
      message: if(reason, do: message <> ": " <> safe_error(reason), else: message),
      causes: if(reason, do: [reason], else: []),
      run: run,
      exit_status: if(run, do: run.manifest["exit_status"])
    }
  end

  defp safe_error({:storage, step, %{code: code}}), do: "Vortex #{step} failed (#{code})"
  defp safe_error(%ReadError{} = error), do: Exception.message(error)
  defp safe_error(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp safe_error({:error, reason}), do: safe_error(reason)
  defp safe_error({:artifact, reason}), do: "artifact " <> safe_error(reason)
  defp safe_error(_), do: "artifact operation failed"
end
