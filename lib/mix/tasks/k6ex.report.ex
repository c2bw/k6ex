defmodule Mix.Tasks.K6ex.Report do
  @shortdoc "Writes a Markdown report and checks for regressions"
  @moduledoc """
  Reports on a run, for example in a CI job summary.

      mix k6ex.report latest
      mix k6ex.report latest --baseline main --max-regression-percent 20
      mix k6ex.report RUN_DIR --baseline tmp/runs/OTHER --output report.md

  Options:

    * `--baseline` - a baseline name, or a run directory containing a slash
    * `--allow-missing-baseline` - report without a comparison when the baseline
      does not exist yet, as in the first CI run
    * `--max-regression-percent` - fail when the run regressed. See `K6Ex.Report`
      for the rules, and for `--min-delta-ms`, `--min-samples` and
      `--max-error-points`
    * `--require-same-endpoints` - require identical endpoint names
    * `--require-same-workload` - require matching script hashes
    * `--require-same-quantiles` - require that both runs have exact quantiles, or both
      approximate ones
    * `--output` - write to a file instead of stdout
    * `--json` - print the report as JSON
    * `--results-dir` - where `latest` looks, `.k6ex/runs` by default

  The report is written before the task exits nonzero.
  """
  use Mix.Task

  alias K6Ex.{CLI, Error, Report}

  @usage "Usage: mix k6ex.report RUN_DIR|latest [--baseline NAME] [--max-regression-percent N] [--output FILE] [--json]"
  @gate [
    :max_regression_percent,
    :min_delta_ms,
    :min_samples,
    :max_error_points,
    :require_same_workload,
    :require_same_endpoints,
    :require_same_quantiles
  ]

  @impl Mix.Task
  def run(args) do
    switches = [
      baseline: :string,
      require_same_endpoints: :boolean,
      require_same_workload: :boolean,
      require_same_quantiles: :boolean,
      allow_missing_baseline: :boolean,
      max_regression_percent: :float,
      min_delta_ms: :float,
      min_samples: :integer,
      max_error_points: :float,
      results_dir: :string,
      output: :string,
      json: :boolean
    ]

    case CLI.parse!(args, switches, @usage) do
      {opts, [path]} -> report(path, opts)
      _ -> Mix.raise(@usage)
    end
  end

  defp report(path, opts) do
    if opts[:max_regression_percent] && !opts[:baseline],
      do: Mix.raise("--max-regression-percent needs a --baseline")

    run = CLI.open_run!(path, opts[:results_dir])
    baseline = baseline(opts[:baseline], opts[:allow_missing_baseline])
    policy = if baseline, do: Keyword.take(opts, @gate), else: []
    report = run |> Report.build([baseline: baseline] ++ policy) |> CLI.ok!()
    text = if opts[:json], do: JSON.encode!(report) <> "\n", else: Report.markdown(report)

    if output = opts[:output] do
      with {:error, reason} <- File.write(output, text),
           do: Mix.raise("Could not write the report: #{:file.format_error(reason)}")
    else
      Mix.shell().info(String.trim_trailing(text))
    end

    %{"status" => status, "reasons" => reasons} = report["gate"]

    if status not in ["passed", "informational"],
      do: Mix.raise(CLI.terminal("Regression gate #{status}: #{Enum.join(reasons, ", ")}"))
  end

  defp baseline(nil, _), do: nil

  defp baseline(name, allow_missing?) do
    case CLI.open_baseline(name) do
      {:error, %Error{kind: :missing_baseline}} when allow_missing? ->
        Mix.shell().error("No baseline named #{name} yet, reporting without a comparison")
        nil

      result ->
        CLI.ok!(result)
    end
  end
end
