defmodule Mix.Tasks.K6ex.Compare do
  @shortdoc "Compares one metric from two recorded runs"
  @moduledoc """
  Compares recorded workloads without executing them.

      mix k6ex.compare BASE CANDIDATE --metric http_req_duration --endpoint products --json

  BASE is a run directory or the name of a saved baseline, and CANDIDATE a run
  directory or `latest`. For an overview of a whole run, see `mix k6ex.report`.

  An optional policy requires `--max-regression-percent`, `--direction lower|higher`
  and `--min-samples`. A policy requires compatible evidence and an explicit
  elapsed window (`--from-ns` and `--until-ns`). For imports, use
  `--baseline-anchor-ns` and `--candidate-anchor-ns` with that window.

  Quantiles are exact, for at most `--max-exact-samples` samples (100,000). Pass
  `--quantile-mode auto` for approximate quantiles beyond that, or `approximate` for both runs.
  See `K6Ex.Compare` for what they mean for a policy, and for `--relative-accuracy` and
  `--require-same-quantiles`.
  """
  use Mix.Task

  alias K6Ex.{CLI, Compare}

  @usage "Usage: mix k6ex.compare BASE CANDIDATE --metric METRIC [--endpoint NAME] [--statistic STAT] [--json]"

  @impl Mix.Task
  def run(args) do
    switches = [
      metric: :string,
      endpoint: :string,
      statistic: :string,
      from_ns: :integer,
      until_ns: :integer,
      baseline_anchor_ns: :integer,
      candidate_anchor_ns: :integer,
      max_regression_percent: :float,
      direction: :string,
      min_samples: :integer,
      max_exact_samples: :integer,
      quantile_mode: :string,
      relative_accuracy: :float,
      require_same_quantiles: :boolean,
      results_dir: :string,
      json: :boolean
    ]

    case CLI.parse!(args, switches, @usage) do
      {opts, [baseline, candidate]} ->
        with {:ok, base} <- CLI.open_baseline(baseline),
             next = CLI.open_run!(candidate, opts[:results_dir]),
             {:ok, report} <- Compare.compare(base, next, comparison_options(opts)) do
          print(report, opts[:json])
        else
          {:error, error} -> Mix.raise(CLI.terminal(error.message))
        end

      _ ->
        Mix.raise(@usage)
    end
  end

  defp comparison_options(opts) do
    selected =
      Keyword.take(opts, [
        :metric,
        :statistic,
        :baseline_anchor_ns,
        :candidate_anchor_ns,
        :max_exact_samples,
        :relative_accuracy,
        :require_same_quantiles
      ]) ++ quantile_mode(opts[:quantile_mode])

    if opts[:endpoint],
      do:
        [tags: %{"name" => opts[:endpoint]}, window: window(opts), policy: policy(opts)] ++
          selected,
      else: [window: window(opts), policy: policy(opts)] ++ selected
  end

  defp quantile_mode(nil), do: []
  defp quantile_mode("exact"), do: [quantile_mode: :exact]
  defp quantile_mode("approximate"), do: [quantile_mode: :approximate]
  defp quantile_mode("auto"), do: [quantile_mode: :auto]
  defp quantile_mode(_), do: Mix.raise("--quantile-mode is exact, approximate or auto")

  defp window(opts) do
    if Keyword.has_key?(opts, :from_ns) or Keyword.has_key?(opts, :until_ns),
      do: {opts[:from_ns], opts[:until_ns]}
  end

  defp policy(opts) do
    if Enum.any?([:direction, :max_regression_percent, :min_samples], &Keyword.has_key?(opts, &1)) do
      direction = %{"lower" => :lower, "higher" => :higher}[opts[:direction]]

      %{
        direction: direction,
        max_regression_percent: opts[:max_regression_percent],
        min_samples: opts[:min_samples]
      }
    end
  end

  defp print(report, true) do
    Mix.shell().info(JSON.encode!(report))
    enforce(report)
  end

  defp print(report, _other) do
    changes = report["changes"]
    Mix.shell().info("#{CLI.terminal(report["metric"])} #{report["statistic"]}")

    Mix.shell().info(
      "Baseline #{inspect(changes["baseline"])}, candidate #{inspect(changes["candidate"])}"
    )

    Mix.shell().info(
      "Delta #{inspect(changes["absolute"])}, relative percent #{inspect(changes["relative_percent"])}"
    )

    if is_number(changes["percentage_points"]) do
      Mix.shell().info("Percentage points #{inspect(changes["percentage_points"])}")
    end

    Mix.shell().info(
      "Samples #{report["baseline"]["statistics"]["count"]} and #{report["candidate"]["statistics"]["count"]}"
    )

    for side <- ["baseline", "candidate"],
        %{"method" => "approximate"} = method <- [report[side]["quantiles"]] do
      error = K6Ex.Summary.number(method["accuracy"]["relative_error"] * 100)
      Mix.shell().info("The #{side} quantile is approximate, within #{error}%")
    end

    Mix.shell().info("Policy #{report["policy"]["status"]}")

    Enum.each(report["differences"], fn item ->
      Mix.shell().info("#{item["dimension"]} #{item["status"]}")
    end)

    enforce(report)
  end

  defp enforce(%{"policy" => %{"status" => status}}) do
    if status not in ["passed", "informational"], do: Mix.raise("Comparison policy #{status}")
  end
end
