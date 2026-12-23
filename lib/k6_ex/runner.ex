defmodule K6Ex.Runner do
  @moduledoc false

  alias K6Ex.{Error, Execution, Handle, Manifest, Progress, Results, Run, Telemetry, Validator}

  @options [
    :base_url,
    :duration,
    :env,
    :grace_period,
    :inherit_env,
    :k6_path,
    :label,
    :max_log_bytes,
    :on_progress,
    :results_dir,
    :storage,
    :retention,
    :retain_logs,
    :retain_script,
    :source_revision,
    :target_alias,
    :telemetry,
    :query_events,
    :timeout,
    :vus
  ]

  @version_timeout 5_000
  # Exit codes and the summary format were confirmed at both ends of this range.
  @tested_versions ["1.6.1", "2.4.0"]
  @supported_versions ">= 1.6.1 and < 3.0.0"
  @installed ".k6ex/bin/k6"
  @type input :: Path.t() | {:generated, binary(), binary(), map()}

  @spec run(input(), keyword()) :: {:ok, Run.t()} | {:error, Error.t()}
  def run(input, options) do
    with {:ok, handle} <- start(input, options), do: Handle.await(handle, :infinity)
  end

  @spec start(input(), keyword()) :: {:ok, Handle.t()} | {:error, Error.t()}
  def start(input, options) do
    with {:ok, options} <- validate_options(options),
         do: {:ok, Handle.start(&run_owned(input, options, &1))}
  end

  @spec tested_versions() :: [String.t()]
  def tested_versions, do: @tested_versions

  @spec supported?(String.t()) :: boolean()
  def supported?(version), do: Version.match?(version, @supported_versions)

  @doc "Where `mix k6ex.install` puts k6 for this project."
  @spec installed_path() :: Path.t()
  def installed_path, do: Path.expand(@installed)

  # Finds k6 and reads its version without running a workload.
  @spec probe(Path.t() | nil) :: {:ok, Path.t(), String.t()} | {:error, Error.t()}
  def probe(path) do
    task =
      Task.async(fn ->
        with {:ok, options} <- validate_options(if(path, do: [k6_path: path], else: [])),
             {:ok, executable} <- executable(options.k6_path),
             {:ok, version} <- version(executable, options, {make_ref(), make_ref()}),
             do: {:ok, executable, version}
      end)

    Task.await(task, :infinity)
  end

  defp run_owned(input, options, cancel) do
    with :ok <- Results.storage_available(options.storage),
         {:ok, script} <- prepare_script(input, options.retain_script),
         {:ok, executable} <- executable(options.k6_path),
         {:ok, version} <- version(executable, options, cancel),
         {:ok, run} <- create_run(script, options, version) do
      result = run_script(run, script, executable, version, options, cancel)
      if options.retention == :minimal, do: K6Ex.Retention.finish(result), else: result
    end
  end

  defp validate_options(options) do
    if Keyword.keyword?(options) and
         Enum.all?(Keyword.keys(options), &(&1 in @options)) and
         length(Keyword.keys(options) |> Enum.uniq()) == length(options) do
      parsed = %{
        base_url: options[:base_url],
        duration: options[:duration],
        env: Keyword.get(options, :env, %{}),
        grace_period: Keyword.get(options, :grace_period, 2_000),
        inherit_env: Keyword.get(options, :inherit_env, true),
        k6_path: options[:k6_path],
        label: options[:label],
        max_log_bytes: Keyword.get(options, :max_log_bytes, 65_536),
        on_progress: options[:on_progress],
        results_dir: Keyword.get(options, :results_dir, ".k6ex/runs"),
        storage: Keyword.get(options, :storage, :json),
        retention: Keyword.get(options, :retention, :standard),
        retain_logs: Keyword.get(options, :retain_logs, true),
        retain_script: options[:retain_script],
        source_revision: options[:source_revision],
        target_alias: options[:target_alias],
        telemetry: Keyword.get(options, :telemetry, false),
        query_events: Keyword.get(options, :query_events, []),
        timeout: Keyword.get(options, :timeout, :infinity),
        vus: options[:vus]
      }

      case Enum.find(parsed, fn {key, value} -> not valid_option?(key, value) end) do
        nil ->
          validate_load(parsed)

        {key, _} ->
          {:error,
           %Error{kind: :invalid_options, field: key, message: "invalid value for #{key}"}}
      end
    else
      {:error, error(:invalid_options, "expected supported, unique runner options")}
    end
  end

  # Both values are needed for k6 to replace the script's whole load profile.
  defp validate_load(%{vus: vus, duration: duration}) when is_nil(vus) != is_nil(duration),
    do: {:error, error(:invalid_options, "vus and duration must be given together")}

  defp validate_load(options), do: {:ok, options}

  defp valid_option?(:storage, value), do: value in [:json, :vortex]
  defp valid_option?(:retention, value), do: value in [:standard, :debug, :minimal]
  defp valid_option?(:vus, value), do: is_nil(value) or Validator.valid_vus?(value)

  defp valid_option?(:duration, value),
    do: is_nil(value) or Validator.valid_constant_duration?(value)

  defp valid_option?(key, value) when key in [:label, :k6_path, :source_revision, :target_alias],
    do: is_nil(value) or clean_string?(value)

  defp valid_option?(:on_progress, value), do: is_nil(value) or is_function(value, 1)

  defp valid_option?(:query_events, events) do
    is_list(events) and
      Enum.all?(
        events,
        &(is_list(&1) and &1 != [] and Enum.all?(&1, fn name -> is_atom(name) end))
      )
  end

  defp valid_option?(:results_dir, value), do: clean_string?(value)

  defp valid_option?(key, value) when key in [:inherit_env, :retain_logs, :telemetry],
    do: is_boolean(value)

  defp valid_option?(:retain_script, value), do: is_nil(value) or is_boolean(value)

  defp valid_option?(:timeout, value),
    do: value == :infinity or (is_integer(value) and value in 1..4_294_967_295)

  defp valid_option?(:grace_period, value), do: is_integer(value) and value in 1..60_000
  defp valid_option?(:max_log_bytes, value), do: is_integer(value) and value >= 0

  defp valid_option?(:base_url, nil), do: true

  defp valid_option?(:base_url, value) do
    clean_string?(value) and
      case URI.new(value) do
        {:ok, %URI{scheme: scheme, host: host}} ->
          scheme in ["http", "https"] and host not in [nil, ""]

        _ ->
          false
      end
  end

  defp valid_option?(:env, value) when is_map(value) do
    Enum.all?(value, fn {key, val} ->
      clean_string?(key) and not String.contains?(key, "=") and
        (val == false or
           (is_binary(val) and String.valid?(val) and not String.contains?(val, <<0>>)))
    end)
  end

  defp valid_option?(:env, _), do: false

  defp clean_string?(value),
    do:
      is_binary(value) and value != "" and String.valid?(value) and
        not String.contains?(value, <<0>>)

  defp prepare_script({:generated, js, label, declared}, retain_script)
       when is_binary(js) and is_binary(label) and is_map(declared) do
    {:ok,
     %{
       source: :generated,
       js: js,
       label: label,
       declared: declared,
       digest: digest(js),
       retain: retain_script != false
     }}
  end

  defp prepare_script(path, retain_script) when is_binary(path) do
    if clean_string?(path) do
      path = Path.expand(path)

      with {:ok, %{type: :regular}} <- File.stat(path),
           {:ok, digest} <- digest_file(path) do
        {:ok,
         %{
           source: :external,
           path: path,
           label: Path.basename(path, ".js"),
           declared: nil,
           digest: digest,
           retain: retain_script == true
         }}
      else
        _ -> {:error, error(:invalid_specification, "could not read the JavaScript file")}
      end
    else
      {:error, error(:invalid_specification, "expected a JavaScript file path")}
    end
  end

  defp prepare_script(_, _),
    do: {:error, error(:invalid_specification, "expected a test or a JavaScript file path")}

  defp digest(js), do: :crypto.hash(:sha256, js) |> Base.encode16(case: :lower)

  defp digest_file(path) do
    hash =
      Enum.reduce(File.stream!(path, 65_536), :crypto.hash_init(:sha256), fn chunk, hash ->
        :crypto.hash_update(hash, chunk)
      end)

    {:ok, :crypto.hash_final(hash) |> Base.encode16(case: :lower)}
  rescue
    exception in File.Error -> {:error, exception.reason}
  end

  defp executable(nil) do
    if File.regular?(installed_path()),
      do: find_executable(installed_path()),
      else: find_executable("k6")
  end

  defp executable(path), do: path |> Path.expand() |> find_executable()

  defp find_executable(path) do
    case System.find_executable(path) do
      nil ->
        {:error,
         error(
           :missing_executable,
           "k6 was not found. Run mix k6ex.install, or give an executable with :k6_path"
         )}

      executable ->
        {:ok, Path.expand(executable)}
    end
  end

  defp version(executable, options, cancel) do
    probe = %{
      timeout: @version_timeout,
      max_log_bytes: 4096,
      grace_period: options.grace_period,
      cwd: File.cwd!(),
      env: child_env(options),
      inherit_env: options.inherit_env
    }

    result = Execution.run([executable, "version"], cancel, probe)

    # k6 may answer despite the signal, or just before it. It must not start then.
    with false <- result.cancelled or Execution.cancelled?(cancel),
         %{exit_status: 0, interruption: nil, failure: nil} <- result,
         [_, version] <- Regex.run(~r/\bk6\S* v(\d+\.\d+\.\d+(?:[-+][\w.+-]+)?)/, result.tail) do
      {:ok, version}
    else
      true ->
        {:error, error(:cancelled, "the run was stopped before k6 started")}

      _ ->
        {:error, error(:spawn_failure, "could not verify the k6 executable with `k6 version`")}
    end
  end

  defp create_run(script, options, version) do
    attrs = %{
      "label" => options.label || script.label,
      "retention" => Atom.to_string(options.retention),
      "provenance" => Atom.to_string(script.source),
      "engine_status" => "preparing",
      "source_revision" => options.source_revision,
      "target_alias" => options.target_alias,
      "script_sha256" => script.digest,
      "declared_workload" => script.declared,
      "load_override" => load_override(options),
      "k6_version" => version
    }

    case Manifest.create(Path.expand(options.results_dir), attrs) do
      {:ok, run} ->
        {:ok, run}

      {:error, {:preparing, run, reason}} ->
        {:error,
         error(:storage_failure, "could not initialize the run manifest", run, nil, [reason])}

      {:error, reason} ->
        {:error,
         error(:storage_failure, "could not create the run directory", nil, nil, [reason])}
    end
  end

  defp run_script(run, script, executable, version, options, cancel) do
    started_at = now()

    with {:ok, path, artifacts} <- stage_script(run, script),
         {:ok, run} <-
           persist_run(run, %{
             "engine_status" => "running",
             "started_at" => started_at,
             "artifacts" => artifacts
           }) do
      execute(run, script, path, executable, version, options, cancel)
    end
  end

  defp stage_script(run, script) do
    case save_script(run, script) do
      {:ok, path} ->
        artifacts = if script.retain, do: %{"scenario" => "scenario.js"}, else: %{}
        {:ok, path, artifacts}

      {:error, reason} ->
        {:error,
         error(:storage_failure, "could not stage the JavaScript file", run, nil, [reason])}
    end
  end

  defp save_script(run, %{source: :generated, js: js}) do
    path = Path.join(run.path, "scenario.js")
    with :ok <- File.write(path, js, [:exclusive]), do: {:ok, path}
  end

  defp save_script(run, %{source: :external, path: path, retain: true}) do
    with :ok <- File.cp(path, Path.join(run.path, "scenario.js")), do: {:ok, path}
  end

  defp save_script(_run, %{source: :external, path: path}), do: {:ok, path}

  defp execute(run, script, path, executable, version, options, cancel) do
    raw_path = Path.join(run.path, "raw.ndjson")

    argv =
      [
        executable,
        "run",
        "--quiet",
        "--no-color",
        "--no-usage-report",
        "--address",
        "",
        "--log-output",
        "stderr",
        "--no-thresholds=false",
        "--summary-export",
        Path.join(run.path, "summary.json"),
        "--out",
        "json=" <> raw_path
      ] ++ load_flags(options) ++ ["--", path]

    exec_options = Map.merge(options, %{cwd: Path.dirname(path), env: child_env(options)})
    progress = Progress.start(raw_path, options.on_progress)
    collector = Telemetry.start(options.telemetry, options.query_events)
    result = Execution.run(argv, cancel, exec_options)
    application = Telemetry.stop(collector)
    Progress.stop(progress)
    finished_at = now()
    {engine_status, verdict, process_error} = outcome(result, version)
    summary = Manifest.engine_summary(run)
    verdict = verdict(verdict, summary)
    artifacts = run.manifest["artifacts"]

    {artifacts, errors} =
      retain_artifacts(artifacts, run, script, path, raw_path, options, result)

    {artifacts, errors} = save_application(artifacts, errors, run, application)

    data_state =
      cond do
        not raw_artifact?(raw_path) -> "absent"
        result.failure == :cleanup_failure -> "partial"
        true -> "pending"
      end

    attrs = %{
      "artifacts" => artifacts,
      "engine_status" => engine_status,
      "threshold_verdict" => verdict,
      "failed_thresholds" => failed_thresholds(verdict, summary, version),
      "requests_per_second" => get_in(summary, ["http_reqs", "rate"]),
      "exit_status" => result.exit_status,
      "termination_signal" => result.signal && to_string(result.signal),
      "data_state" => data_state,
      "finished_at" => finished_at,
      "duration_ms" => result.duration_ms,
      "engine_error" => process_error && Atom.to_string(process_error.kind),
      "cleanup_confirmed" => result.failure != :cleanup_failure,
      "log_truncated" => options.retain_logs and result.truncated
    }

    errors =
      if result.failure == :cleanup_failure and result.interruption do
        [error(:spawn_failure, "could not confirm subprocess cleanup") | errors]
      else
        errors
      end

    with {:ok, run} <- persist_run(run, attrs) do
      finalize(run, raw_path, data_state, engine_status, process_error, errors, options.storage)
    else
      {:error, error} -> combine(error.run, process_error, errors, error)
    end
  end

  defp load_override(%{vus: nil}), do: nil
  defp load_override(%{vus: vus, duration: duration}), do: %{"vus" => vus, "duration" => duration}

  defp load_flags(%{vus: nil}), do: []

  defp load_flags(%{vus: vus, duration: duration}),
    do: ["--vus", Integer.to_string(vus), "--duration", duration]

  defp save_application(artifacts, errors, _run, nil), do: {artifacts, errors}

  defp save_application(artifacts, errors, run, application) do
    name = Telemetry.artifact()

    case Manifest.write_json(Path.join(run.path, name), application) do
      :ok ->
        {Map.put(artifacts, "application", name), errors}

      {:error, reason} ->
        message = "could not save the application measurements"
        {artifacts, [error(:storage_failure, message, run, nil, [reason]) | errors]}
    end
  end

  defp child_env(options) do
    env = Map.merge(options.env, %{"K6_OUT" => false, "K6_SUMMARY_EXPORT" => false})
    env = if options.base_url, do: Map.put(env, "BASE_URL", options.base_url), else: env
    Map.to_list(env)
  end

  defp retain_artifacts(artifacts, run, script, path, raw_path, options, result) do
    artifacts =
      if raw_artifact?(raw_path), do: Map.put(artifacts, "raw", "raw.ndjson"), else: artifacts

    {artifacts, summary_errors} = retain_summary(artifacts, Path.join(run.path, "summary.json"))

    errors =
      if script.source == :generated and not script.retain do
        summary_errors ++
          artifact_error(File.rm(path), "could not remove the generated JavaScript file")
      else
        summary_errors
      end

    if options.retain_logs do
      case File.write(Path.join(run.path, "execution.log"), result.tail, [:exclusive]) do
        :ok ->
          {Map.put(artifacts, "log", "execution.log"), errors}

        failure ->
          {artifacts, errors ++ artifact_error(failure, "could not write the execution log")}
      end
    else
      {artifacts, errors}
    end
  end

  # k6 adds what `setup` returned, and that can be a token.
  defp retain_summary(artifacts, path) do
    if raw_artifact?(path) do
      written =
        with {:ok, summary} <- Manifest.public_summary(path),
             do: Manifest.write_file(path, summary)

      case written do
        {:error, reason} when reason not in [:invalid_json, :metadata_too_large] ->
          message = "could not remove the setup data from the k6 summary"
          {artifacts, artifact_error({:error, reason}, message)}

        # An unreadable summary is kept as evidence. Publishing refuses it.
        _ ->
          {Map.put(artifacts, "summary", "summary.json"), []}
      end
    else
      {artifacts, []}
    end
  end

  defp artifact_error(:ok, _message), do: []

  defp artifact_error({:error, reason}, message),
    do: [error(:storage_failure, message, nil, nil, [reason])]

  defp raw_artifact?(path), do: match?({:ok, %{type: :regular}}, File.lstat(path))

  defp finalize(run, raw_path, data_state, engine_status, process_error, errors, storage) do
    validation =
      case data_state do
        "pending" ->
          state =
            if engine_status in ["succeeded", "threshold_failed"], do: "complete", else: "partial"

          Results.finalize(run, raw_path, data_state: state, storage: storage)

        "absent" when engine_status == "succeeded" ->
          {:error, error(:invalid_output, "k6 did not produce granular JSON output", run)}

        state when state in ["absent", "partial"] ->
          {:ok, run}
      end

    case validation do
      {:ok, run} -> combine(run, process_error, errors, nil)
      {:error, error} -> combine(error.run || run, process_error, errors, error)
    end
  end

  defp outcome(%{interruption: :timeout}, _version),
    do: {"timed_out", "unknown", error(:timeout, "the k6 run exceeded its wall-clock timeout")}

  defp outcome(%{interruption: :cancelled} = result, version) do
    # k6 exits with 105 when a signal ends it, also with crossed thresholds. With
    # 99 it had finished just before the signal arrived.
    if result.exit_status == 99 and supported?(version),
      do: outcome(%{result | interruption: nil}, version),
      else:
        {"cancelled", "unknown", error(:cancelled, "the k6 run was stopped before it finished")}
  end

  defp outcome(%{failure: :spawn_failure}, _version),
    do: {"failed", "unknown", error(:spawn_failure, "could not launch k6")}

  defp outcome(%{failure: :cleanup_failure}, _version),
    do: {"failed", "unknown", error(:spawn_failure, "could not confirm subprocess cleanup")}

  defp outcome(%{exit_status: 0}, _version), do: {"succeeded", "passed", nil}

  # Do not give a meaning to exit codes of unsupported versions.
  defp outcome(%{exit_status: 99}, version) do
    if supported?(version),
      do:
        {"threshold_failed", "failed",
         error(:threshold_failed, "k6 reported a threshold failure")},
      else: {"failed", "unknown", error(:nonzero_exit, "k6 terminated unsuccessfully")}
  end

  defp outcome(_result, _version),
    do: {"failed", "unknown", error(:nonzero_exit, "k6 terminated unsuccessfully")}

  # Exit 0 also covers a script without thresholds, so a pass needs evidence of one.
  defp verdict("passed", nil), do: "unknown"

  defp verdict("passed", summary) do
    if Enum.any?(summary, fn {_, metric} -> thresholds(metric) != %{} end),
      do: "passed",
      else: "none"
  end

  defp verdict(verdict, _), do: verdict

  # k6 exports `true` for a threshold that was crossed.
  defp failed_thresholds("failed", summary, _version) when is_map(summary) do
    for {metric, value} <- Enum.sort(summary),
        {expression, true} <- Enum.sort(thresholds(value)),
        do: %{"metric" => metric, "expression" => expression}
  end

  defp failed_thresholds(verdict, _, _) when verdict in ["passed", "none"], do: []
  defp failed_thresholds(_, _, _), do: nil

  defp thresholds(%{"thresholds" => thresholds}) when is_map(thresholds), do: thresholds
  defp thresholds(_), do: %{}

  defp persist_run(run, attrs) do
    case Manifest.update(run, attrs) do
      {:ok, updated_run} ->
        {:ok, updated_run}

      {:error, reason} ->
        {:error,
         error(:storage_failure, "could not update the run manifest", run, attrs["exit_status"], [
           reason
         ])}
    end
  end

  defp combine(run, primary, errors, validation_error) do
    case Enum.reject([primary, validation_error | errors], &is_nil/1) do
      [] ->
        {:ok, run}

      [error | causes] ->
        {:error,
         %{
           error
           | run: run,
             exit_status: run.manifest["exit_status"] || error.exit_status,
             causes: error.causes ++ causes
         }}
    end
  end

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()

  defp error(kind, message, run \\ nil, exit_status \\ nil, causes \\ []) do
    %Error{kind: kind, message: message, run: run, exit_status: exit_status, causes: causes}
  end
end
