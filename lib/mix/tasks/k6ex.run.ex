defmodule Mix.Tasks.K6ex.Run do
  @shortdoc "Runs a k6 JavaScript workload and records its results"
  @moduledoc """
  Use `--storage vortex` for optional columnar storage. JSON is the default.

  Runs a trusted JavaScript file or Elixir workload using installed k6.

      mix k6ex.run load/checkout.exs --base-url http://127.0.0.1:4000
      mix k6ex.run load/existing.js --results-dir tmp/runs
      mix k6ex.run load/existing.js --base-url http://127.0.0.1:4000 --timeout 15000 --json
      mix k6ex.run load/existing.js --vus 100 --duration 30s

  A local .exs workload file executes arbitrary Elixir code and must evaluate
  to a `K6Ex.Test` struct or a module implementing `K6Ex.Scenario`. The timeout
  is in milliseconds. JSON mode emits a manifest with the run path
  on stdout whenever a directory is available. Diagnostics go to stderr, as does
  progress during the run. Pass `--no-progress` to hide it.

  `--profile NAME` selects a configured load. `--retention minimal|standard|debug` controls stored artifacts.

  `--vus` and `--duration` go together and replace the workload's load profile,
  including any stages, iterations or scenarios.

  `--env NAME` passes a variable of the current environment to k6, and can be
  repeated. It is needed with the project default `inherit_env: false`. Otherwise
  k6 inherits all variables. It takes no value, because other users can see the
  command line. It fails if the variable is not set.
  """
  use Mix.Task

  alias K6Ex.CLI

  @usage "Usage: mix k6ex.run FILE [--base-url URL] [--env NAME] [--results-dir DIR] [--k6-path FILE] [--vus N --duration TIME] [--timeout MS] [--storage json|vortex] [--json]"

  @impl Mix.Task
  def run(args) do
    switches = [
      storage: :string,
      retention: :string,
      profile: :string,
      base_url: :string,
      env: [:string, :keep],
      results_dir: :string,
      k6_path: :string,
      vus: :integer,
      duration: :string,
      timeout: :integer,
      grace_period: :integer,
      label: :string,
      target_alias: :string,
      source_revision: :string,
      retain_logs: :boolean,
      retain_script: :boolean,
      max_log_bytes: :integer,
      progress: :boolean,
      json: :boolean
    ]

    case CLI.parse!(args, switches, @usage) do
      {opts, [path]} ->
        opts = opts |> CLI.storage!() |> CLI.env!()
        input = if Path.extname(path) == ".exs", do: CLI.load_test!(path), else: path
        {show?, run_opts} = opts |> Keyword.delete(:json) |> Keyword.pop(:progress, true)
        run_opts = if show?, do: [on_progress: CLI.progress()] ++ run_opts, else: run_opts
        result = K6Ex.run(input, run_opts)
        if show?, do: CLI.clear_progress()
        CLI.report(result, opts[:json])

      _ ->
        Mix.raise(@usage)
    end
  end
end
