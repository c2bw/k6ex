defmodule K6Ex.Compare do
  @moduledoc """
  Compares one metric from two recorded workloads.

  The default is informational. A policy requires a direction, an allowed
  regression percentage and a minimum number of points. Missing or
  incompatible workload evidence is surfaced in the report. When using an
  elapsed window, imported runs require explicit UTC nanosecond anchors.

  The load profile comes from the `:vus` and `:duration` run options when given,
  otherwise from the builder. k6ex cannot read the profile inside an existing
  JavaScript file, so a policy on those runs needs both options.

  ## Approximate quantiles

  `:quantile_mode`, `:relative_accuracy` and `:max_exact_samples` work as in
  `K6Ex.Statistics`, with `:exact` as the default. When a side is approximate, the policy
  considers every change that the accuracy allows, given as `"regression_range_percent"`:

    * it fails when even the smallest of them is over the limit
    * it passes when even the largest is within it
    * otherwise it is `insufficient`

  Runs measured with different methods are listed as a `quantile_method` difference. Pass
  `require_same_quantiles: true` to make the policy `incompatible` then.
  """

  alias K6Ex.{Error, Run, Statistics}
  alias K6Ex.Statistics.Accuracy

  @keys [
    :metric,
    :tags,
    :statistic,
    :window,
    :baseline_anchor_ns,
    :candidate_anchor_ns,
    :max_exact_samples,
    :quantile_mode,
    :relative_accuracy,
    :require_same_quantiles,
    :policy
  ]

  @doc "Returns a JSON-compatible comparison report without rerunning either workload."
  @spec compare(Run.t(), Run.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def compare(%Run{} = baseline, %Run{} = candidate, opts) do
    with :ok <- validate(opts),
         {:ok, base_opts} <- stats_options(baseline, opts[:baseline_anchor_ns], opts),
         {:ok, next_opts} <- stats_options(candidate, opts[:candidate_anchor_ns], opts),
         {:ok, base} <- Statistics.calculate(baseline, opts[:metric], base_opts),
         {:ok, next} <- Statistics.calculate(candidate, opts[:metric], next_opts),
         {:ok, statistic} <- statistic(opts[:statistic], base["type"]) do
      methods =
        if statistic in ~w(p50 p95 p99),
          do: {base["quantiles"], next["quantiles"]},
          else: {%{"method" => "exact"}, %{"method" => "exact"}}

      differences = differences(baseline, candidate, base, next, methods, opts)

      compatible =
        base["type"] == next["type"] and base["unit"] == next["unit"] and
          base["contains"] == next["contains"]

      values = {value(base, statistic), value(next, statistic)}
      changes = changes(values, compatible, statistic)
      counts = {base["statistics"]["count"], next["statistics"]["count"]}

      {:ok,
       %{
         "kind" => "comparison",
         "schema_version" => 1,
         "metric" => opts[:metric],
         "statistic" => statistic,
         "tags" => Keyword.get(opts, :tags, %{}),
         "window" => window_description(opts[:window]),
         "baseline" =>
           base
           |> Map.put("run_id", baseline.id)
           |> Map.put("engine_verdict", baseline.manifest["threshold_verdict"]),
         "candidate" =>
           next
           |> Map.put("run_id", candidate.id)
           |> Map.put("engine_verdict", candidate.manifest["threshold_verdict"]),
         "changes" => changes,
         "differences" => differences,
         "policy" =>
           gate(opts[:policy], changes, regression_range(changes, methods), counts, differences)
       }}
    end
  rescue
    ArithmeticError ->
      {:error, %Error{kind: :analysis_overflow, message: "Comparison exceeds the numeric range"}}
  end

  def compare(_, _, _), do: invalid("Expected two runs and comparison options")

  defp validate(opts) do
    cond do
      not Keyword.keyword?(opts) or Keyword.keys(opts) -- @keys != [] ->
        invalid("Unknown comparison options")

      not is_binary(opts[:metric]) or opts[:metric] == "" ->
        invalid("Select a metric to compare")

      not valid_window?(opts[:window]) ->
        invalid("Elapsed window must be a nonempty half-open interval of nonnegative nanoseconds")

      is_nil(opts[:window]) and
          (opts[:baseline_anchor_ns] != nil or opts[:candidate_anchor_ns] != nil) ->
        invalid("Anchors require an elapsed window")

      not is_boolean(Keyword.get(opts, :require_same_quantiles, false)) ->
        invalid("Expected a boolean for :require_same_quantiles")

      not valid_policy?(opts[:policy]) ->
        invalid("Policy requires :max_regression_percent, :direction and :min_samples")

      true ->
        :ok
    end
  end

  defp valid_window?(nil), do: true

  defp valid_window?({first, last}),
    do: is_integer(first) and is_integer(last) and first >= 0 and last > first

  defp valid_window?(_), do: false

  defp valid_policy?(nil), do: true

  defp valid_policy?(%{max_regression_percent: max, direction: direction, min_samples: minimum}) do
    is_number(max) and max >= 0 and direction in [:lower, :higher] and
      is_integer(minimum) and minimum > 0
  end

  defp valid_policy?(_), do: false

  defp stats_options(run, anchor, opts) do
    stats_opts =
      Keyword.take(opts, [:tags, :max_exact_samples, :quantile_mode, :relative_accuracy])

    stats_opts =
      case opts[:statistic] do
        "p50" -> Keyword.put(stats_opts, :quantiles, [0.5])
        "p95" -> Keyword.put(stats_opts, :quantiles, [0.95])
        "p99" -> Keyword.put(stats_opts, :quantiles, [0.99])
        nil -> Keyword.put(stats_opts, :quantiles, [0.95])
        _ -> Keyword.put(stats_opts, :quantiles, [])
      end

    case opts[:window] do
      nil ->
        {:ok, stats_opts}

      {first, last} ->
        with {:ok, anchor_ns} <- anchor_ns(run, anchor) do
          {:ok, [from_ns: anchor_ns + first, until_ns: anchor_ns + last] ++ stats_opts}
        end
    end
  end

  defp anchor_ns(_run, anchor) when is_integer(anchor), do: {:ok, anchor}

  defp anchor_ns(%Run{manifest: %{"started_at" => time}}, nil) when is_binary(time) do
    case DateTime.from_iso8601(time) do
      {:ok, date, _} -> {:ok, DateTime.to_unix(date, :nanosecond)}
      _ -> invalid("Recorded run start is invalid. Supply an explicit anchor.")
    end
  end

  defp anchor_ns(_run, _anchor),
    do: invalid("Supply a UTC epoch nanosecond anchor for each run without a known start")

  defp statistic(statistic, type) do
    supported =
      case type do
        "counter" -> ~w(sum per_second)
        "rate" -> ~w(rate)
        "gauge" -> ~w(last min max)
        "trend" -> ~w(p95 p50 p99 mean min max)
      end

    if statistic in supported or is_nil(statistic),
      do: {:ok, statistic || hd(supported)},
      else: invalid("Statistic is incompatible with the baseline metric type")
  end

  defp value(report, "p50"), do: get_in(report, ["statistics", "quantiles", "0.5"])
  defp value(report, "p95"), do: get_in(report, ["statistics", "quantiles", "0.95"])
  defp value(report, "p99"), do: get_in(report, ["statistics", "quantiles", "0.99"])
  defp value(report, statistic), do: get_in(report, ["statistics", statistic])

  defp changes({base, next}, compatible, statistic) do
    delta = if compatible and is_number(base) and is_number(next), do: next - base
    relative = if is_number(delta) and base != 0, do: delta / abs(base) * 100
    points = if is_number(delta) and statistic == "rate", do: delta * 100

    %{
      "baseline" => base,
      "candidate" => next,
      "absolute" => delta,
      "relative_percent" => relative,
      "percentage_points" => points
    }
  end

  @doc false
  # Differences between two runs that do not depend on a metric.
  def run_differences(left, right) do
    [
      dimension(
        "profile",
        profile(left),
        profile(right),
        true
      ),
      dimension("target_alias", left["target_alias"], right["target_alias"], true),
      dimension("k6_version", left["k6_version"], right["k6_version"], true),
      dimension("k6ex_version", left["k6ex_version"], right["k6ex_version"], false),
      dimension("script_sha256", left["script_sha256"], right["script_sha256"], false),
      dimension("source_revision", left["source_revision"], right["source_revision"], false),
      evidence(
        "data_state",
        left["data_state"],
        right["data_state"],
        left["data_state"] == "complete" and right["data_state"] == "complete"
      )
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp differences(baseline, candidate, base, next, {left, right}, opts) do
    [
      Accuracy.difference(left, right, opts[:require_same_quantiles] == true),
      dimension("metric_type", base["type"], next["type"], true),
      if(base["unit"] != next["unit"],
        do: mismatch("metric_unit", base["unit"], next["unit"], "different", true)
      ),
      if(base["contains"] != next["contains"],
        do: mismatch("metric_contents", base["contains"], next["contains"], "different", true)
      ),
      evidence(
        "elapsed_window",
        if(opts[:window], do: "explicit", else: nil),
        if(opts[:window], do: "explicit", else: nil),
        not is_nil(opts[:window])
      ),
      evidence(
        "endpoint_tag",
        opts[:tags] && opts[:tags]["name"],
        opts[:tags] && opts[:tags]["name"],
        not is_nil(opts[:tags] && opts[:tags]["name"]),
        false
      )
    ]
    |> Enum.reject(&is_nil/1)
    |> then(&(run_differences(baseline.manifest, candidate.manifest) ++ &1))
  end

  # A load override replaces the profile in the script, so it takes precedence.
  defp profile(manifest),
    do: manifest["load_override"] || get_in(manifest, ["declared_workload", "profile"])

  defp dimension(name, first, last, blocking) do
    cond do
      is_nil(first) or is_nil(last) -> mismatch(name, first, last, "missing", blocking)
      first != last -> mismatch(name, first, last, "different", blocking)
      true -> nil
    end
  end

  defp evidence(name, first, last, adequate, blocking \\ true) do
    if not adequate, do: mismatch(name, first, last, "insufficient", blocking)
  end

  defp mismatch(name, first, last, status, blocking) do
    %{
      "dimension" => name,
      "baseline" => first,
      "candidate" => last,
      "status" => status,
      "blocks_policy" => blocking
    }
  end

  # All changes in percent that the accuracy of both sides allows.
  defp regression_range(%{"relative_percent" => nil}, _), do: nil

  defp regression_range(changes, {left, right}) do
    case {Accuracy.error(left), Accuracy.error(right)} do
      {first, last} when is_nil(first) or is_nil(last) ->
        nil

      {0, 0} ->
        {changes["relative_percent"], changes["relative_percent"]}

      {first, last} ->
        {_, percent} = Accuracy.changes(changes["baseline"], first, changes["candidate"], last)
        percent
    end
  end

  defp gate(nil, _changes, _range, _counts, _differences), do: %{"status" => "informational"}

  defp gate(policy, changes, range, {first, last}, differences) do
    regression = directed(changes["relative_percent"], policy.direction)
    enough? = min(first, last) >= policy.min_samples

    {least, most} =
      case {range, policy.direction} do
        {nil, _} -> {nil, nil}
        {{low, high}, :lower} -> {low, high}
        {{low, high}, :higher} -> {-high, -low}
      end

    max = policy.max_regression_percent

    {status, _} =
      K6Ex.Verdict.gate(
        Enum.filter(differences, & &1["blocks_policy"]),
        if(is_number(least) and enough? and least > max, do: [:regression], else: []),
        if(is_nil(most) or not enough? or most > max, do: [:measurements], else: [])
      )

    %{
      "status" => status,
      "direction" => Atom.to_string(policy.direction),
      "regression_percent" => regression,
      "regression_range_percent" => if(least != most, do: [least, most]),
      "max_regression_percent" => policy.max_regression_percent,
      "min_samples" => policy.min_samples
    }
  end

  defp directed(nil, _), do: nil
  defp directed(relative, :lower), do: relative
  defp directed(relative, :higher), do: -relative

  defp window_description(nil), do: nil
  defp window_description({first, last}), do: %{"from_ns" => first, "until_ns" => last}

  defp invalid(message), do: {:error, %Error{kind: :invalid_options, message: message}}
end
