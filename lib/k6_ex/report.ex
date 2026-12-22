defmodule K6Ex.Report do
  @moduledoc """
  A performance report of one run, optionally against a baseline.

  Unlike `K6Ex.Compare`, which examines one metric in detail, a report covers
  the whole run: p95 latency overall and for each endpoint, and the error rate.

  ## Regression gate

  Give `:max_regression_percent` to turn the comparison into a gate. It fails when

    * the p95 latency of the run or an endpoint grows by more than that
      percentage and by more than `:min_delta_ms` (default 5). Only endpoints
      with `:min_samples` requests (default 30) in both runs count
    * the error rate grows by more than `:max_error_points` percentage points
      (default 1)
    * the run itself did not succeed

  Runs with a different or unknown load profile, target alias or k6 version are
  `incompatible`, and too few requests overall are `insufficient`. Neither passes.
  Missing endpoints with at least the minimum baseline count block a gate.
  Use `:require_same_endpoints` for exact sets and `:require_same_workload` for
  identical recorded script hashes. Both are off by default.

  Runs with more than 1,000,000 requests have approximate quantiles, see `K6Ex.Summary`. A p95
  then counts as a regression only when even the smallest change that the accuracy allows is too
  large. When only the largest is, the gate is `insufficient`. Use `:require_same_quantiles` to
  make runs with different methods `incompatible`.
  """

  alias K6Ex.{Compare, Error, Run, Summary}
  alias K6Ex.Statistics.Accuracy

  @options [
    :baseline,
    :max_regression_percent,
    :min_delta_ms,
    :min_samples,
    :max_error_points,
    :require_same_workload,
    :require_same_endpoints,
    :require_same_quantiles
  ]

  @doc """
  Builds a JSON-compatible report of a run.

  Pass the run to compare with as `:baseline`, and the options of the regression
  gate described above.
  """
  @spec build(Run.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def build(%Run{} = run, options \\ []) do
    with :ok <- validate(options),
         baseline = options[:baseline],
         {:ok, summary} <- Summary.build(run),
         {:ok, base} <- baseline_summary(baseline) do
      report = %{
        "kind" => "report",
        "schema_version" => 1,
        "run_id" => run.id,
        "label" => run.manifest["label"],
        "summary" => summary,
        "baseline" => base && %{"run_id" => baseline.id, "label" => baseline.manifest["label"]}
      }

      {:ok, Map.merge(report, compare(run, summary, baseline, base, options))}
    end
  rescue
    ArithmeticError ->
      {:error, %Error{kind: :analysis_overflow, message: "Report exceeds the numeric range"}}
  end

  defp validate(options) do
    valid? =
      Keyword.keyword?(options) and Keyword.keys(options) -- @options == [] and
        Enum.all?(options, fn
          {:baseline, value} ->
            is_nil(value) or is_struct(value, Run)

          {key, value}
          when key in [
                 :require_same_workload,
                 :require_same_endpoints,
                 :require_same_quantiles
               ] ->
            is_boolean(value)

          {:min_samples, value} ->
            is_integer(value) and value > 0

          {_, value} ->
            is_nil(value) or (is_number(value) and value >= 0)
        end)

    if valid? and (is_nil(options[:max_regression_percent]) or is_struct(options[:baseline], Run)) do
      :ok
    else
      {:error, %Error{kind: :invalid_options, message: "Invalid report options"}}
    end
  end

  defp baseline_summary(nil), do: {:ok, nil}
  defp baseline_summary(%Run{} = baseline), do: Summary.build(baseline)

  defp compare(_, _, nil, nil, _),
    do: %{"comparison" => nil, "gate" => %{"status" => "informational", "reasons" => []}}

  defp compare(run, summary, baseline, base, options) do
    methods = {base["quantiles"]["http"], summary["quantiles"]["http"]}

    method =
      Accuracy.difference(
        elem(methods, 0),
        elem(methods, 1),
        options[:require_same_quantiles] == true
      )

    differences =
      Compare.run_differences(baseline.manifest, run.manifest) ++ List.wrap(method)

    base_endpoints = Map.new(base["endpoints"], &{&1["name"], &1})
    names = MapSet.new(summary["endpoints"], & &1["name"])

    endpoints =
      for endpoint <- summary["endpoints"], previous = base_endpoints[endpoint["name"]] do
        change(endpoint["name"], previous, endpoint, methods)
      end

    overall =
      change(
        "All requests",
        %{"count" => base["requests"]["count"], "latency_ms" => base["latency_ms"]},
        %{"count" => summary["requests"]["count"], "latency_ms" => summary["latency_ms"]},
        methods
      )

    error_rates = {base["requests"]["failed_rate"], summary["requests"]["failed_rate"]}

    comparison = %{
      "overall" => overall,
      "endpoints" => endpoints,
      "error_rate" => %{
        "baseline" => elem(error_rates, 0),
        "candidate" => elem(error_rates, 1),
        "points" => points(error_rates)
      },
      "new_endpoints" =>
        for(
          %{"name" => name} <- summary["endpoints"],
          not is_map_key(base_endpoints, name),
          do: name
        ),
      "missing_endpoints" =>
        for(%{"name" => name} <- base["endpoints"], name not in names, do: name),
      "queries" => queries(base["application"], summary["application"]),
      "differences" => differences
    }

    %{"comparison" => comparison, "gate" => gate(summary, base, comparison, options)}
  end

  # Queries per call where they changed. This says why latency moved.
  defp queries(%{"operations" => base}, %{"operations" => operations}) do
    previous = Map.new(base, &{&1["name"], &1["queries_per_call"]})

    for %{"name" => name, "queries_per_call" => now} <- operations,
        before = previous[name],
        is_number(now) and abs(now - before) >= max(0.5, before * 0.1) do
      %{"name" => name, "baseline" => before, "candidate" => now}
    end
  end

  defp queries(_, _), do: []

  defp change(name, base, next, methods) do
    {first, last} = {base["latency_ms"]["p95"], next["latency_ms"]["p95"]}
    delta = if first && last, do: last - first

    %{
      "name" => name,
      "baseline_count" => base["count"],
      "candidate_count" => next["count"],
      "baseline_p95_ms" => first,
      "candidate_p95_ms" => last,
      "delta_ms" => delta,
      "percent" => if(delta && first > 0, do: delta / first * 100)
    }
    |> Map.merge(ranges(first, last, methods))
  end

  # Only approximate quantiles have ranges.
  defp ranges(first, last, {left, right}) when is_number(first) and is_number(last) do
    case {Accuracy.error(left), Accuracy.error(right)} do
      errors when errors == {0, 0} or elem(errors, 0) == nil or elem(errors, 1) == nil ->
        %{}

      {a, b} ->
        {delta, percent} = Accuracy.changes(first, a, last, b)

        %{
          "delta_range_ms" => Tuple.to_list(delta),
          "percent_range" => percent && Tuple.to_list(percent)
        }
    end
  end

  defp ranges(_, _, _), do: %{}

  defp points({first, last}) when is_number(first) and is_number(last), do: (last - first) * 100
  defp points(_), do: nil

  defp gate(summary, base, comparison, options) do
    case options[:max_regression_percent] do
      nil -> %{"status" => "informational", "reasons" => []}
      max_percent -> gate(summary, base, comparison, max_percent, options)
    end
  end

  defp gate(summary, base, comparison, max_percent, options) do
    min_samples = Keyword.get(options, :min_samples, 30)
    min_delta = options[:min_delta_ms] || 5
    max_points = options[:max_error_points] || 1
    overall = comparison["overall"]
    blocking = for item <- comparison["differences"], item["blocks_policy"], do: item["dimension"]

    enough? = fn item -> min(item["baseline_count"], item["candidate_count"]) >= min_samples end

    grouped? = Enum.any?([base, summary], &("endpoints" in &1["limits"]["grouped"]))
    comparable = if grouped?, do: [overall], else: [overall | comparison["endpoints"]]

    slower =
      for item <- comparable,
          enough?.(item) and is_number(item["percent"]),
          slower?(item, 0, max_percent, min_delta),
          do: "p95 of #{item["name"]} grew by #{Summary.number(item["percent"])}%"

    uncertain =
      for item <- comparable,
          enough?.(item) and is_number(item["percent"]),
          slower?(item, 1, max_percent, min_delta) and
            not slower?(item, 0, max_percent, min_delta),
          do: "p95 of #{item["name"]} is too close to the limit for approximate quantiles"

    points = comparison["error_rate"]["points"]

    failures =
      if(K6Ex.Verdict.successful?(summary),
        do: [],
        else: ["the run did not succeed"]
      ) ++
        if(is_number(points) and points > max_points,
          do: ["the error rate grew by #{Summary.number(points)} points"],
          else: []
        ) ++ slower

    names = MapSet.new(summary["endpoints"], & &1["name"])

    missing =
      for endpoint <- base["endpoints"],
          endpoint["name"] not in names,
          endpoint["count"] >= min_samples,
          do: endpoint["name"]

    incompatible =
      Enum.map(blocking, &"#{&1} is missing or differs") ++
        if(!K6Ex.Verdict.successful?(base), do: ["baseline did not succeed"], else: []) ++
        if(
          missing != [] or
            (options[:require_same_endpoints] == true and
               (comparison["missing_endpoints"] != [] or comparison["new_endpoints"] != [])),
          do: ["endpoint coverage differs"],
          else: []
        ) ++
        if options[:require_same_workload] == true and
             Enum.any?(comparison["differences"], &(&1["dimension"] == "script_sha256")),
           do: ["script hash missing or changed"],
           else: []

    insufficient =
      cond do
        not enough?.(overall) ->
          ["each run needs at least #{min_samples} measured requests"]

        Enum.any?(
          comparison["endpoints"],
          &(&1["baseline_count"] >= min_samples and &1["candidate_count"] < min_samples)
        ) ->
          ["an established endpoint has too few candidate requests"]

        is_nil(points) ->
          ["missing or mismatched HTTP failure measurements"]

        grouped? ->
          ["endpoint names were grouped"]

        Enum.any?([overall | comparison["endpoints"]], &(enough?.(&1) and is_nil(&1["percent"]))) ->
          ["p95 unavailable or zero baseline"]

        uncertain != [] ->
          uncertain

        true ->
          []
      end

    {status, reasons} = K6Ex.Verdict.gate(incompatible, failures, insufficient)

    %{
      "status" => status,
      "reasons" => reasons,
      "max_regression_percent" => max_percent,
      "min_delta_ms" => min_delta,
      "min_samples" => min_samples,
      "max_error_points" => max_points
    }
  end

  # Index 0 is the smallest change that the quantiles allow, and 1 the largest.
  defp slower?(item, index, max_percent, min_delta) do
    percent = Enum.at(item["percent_range"] || [item["percent"], item["percent"]], index)
    delta = Enum.at(item["delta_range_ms"] || [item["delta_ms"], item["delta_ms"]], index)
    percent > max_percent and delta > min_delta
  end

  @doc "Renders a report as GitHub flavored Markdown."
  @spec markdown(map()) :: String.t()
  def markdown(report) do
    summary = report["summary"]
    requests = summary["requests"]
    latency = summary["latency_ms"] || %{}

    rate =
      if requests["per_second"], do: " (#{Summary.number(requests["per_second"])}/s)", else: ""

    [
      "## Load test#{if report["label"], do: ": " <> cell(report["label"]), else: ""}",
      "",
      "**#{Summary.result(summary) |> String.capitalize()}**" <> gate_text(report["gate"]),
      "",
      "| Requests | Errors | p50 | p95 | p99 | Checks failed |",
      "| ---: | ---: | ---: | ---: | ---: | ---: |",
      row([
        "#{requests["count"]}#{rate}",
        Summary.percent(requests["failed_rate"]),
        Summary.ms(latency["p50"]),
        Summary.ms(latency["p95"]),
        Summary.ms(latency["p99"]),
        "#{summary["checks"]["failed"]} of #{summary["checks"]["failed"] + summary["checks"]["passed"]}"
      ]),
      note(Summary.method_text("HTTP", summary["quantiles"]["http"])),
      list("Regression gate", report["gate"]["reasons"]),
      list(
        "Failed thresholds",
        Enum.map(summary["failed_thresholds"] || [], &"#{&1["metric"]}: #{&1["expression"]}")
      ),
      list(
        "Failed checks",
        summary["checks"]["failing"]
        |> Enum.take(10)
        |> Enum.map(&"#{&1["name"]}: #{&1["failed"]} of #{&1["failed"] + &1["passed"]}")
      ),
      comparison_table(report["comparison"]) || endpoint_table(summary["endpoints"]),
      application(summary["application"])
    ]
    |> List.flatten()
    |> Enum.join("\n")
    |> Kernel.<>("\n")
  end

  defp gate_text(%{"status" => "informational"}), do: ""
  defp gate_text(%{"status" => status}), do: ", regression gate **#{status}**"

  defp note(nil), do: []
  defp note(text), do: ["", text <> "."]

  defp list(_, []), do: []
  defp list(title, items), do: ["", "**#{title}**", "" | Enum.map(items, &("- " <> cell(&1)))]

  defp comparison_table(nil), do: nil

  defp comparison_table(comparison) do
    [
      "",
      "| p95 latency | Baseline | This run | Change |",
      "| :--- | ---: | ---: | ---: |",
      [comparison["overall"] | Enum.take(comparison["endpoints"], 20)]
      |> Enum.map(fn item ->
        row([
          cell(item["name"]),
          Summary.ms(item["baseline_p95_ms"]),
          Summary.ms(item["candidate_p95_ms"]),
          signed(item["percent"])
        ])
      end),
      list(
        "Database queries per call",
        Enum.map(comparison["queries"], fn item ->
          "#{item["name"]} went from #{Summary.number(item["baseline"])} " <>
            "to #{Summary.number(item["candidate"])} queries"
        end)
      ),
      list("New endpoints", comparison["new_endpoints"]),
      list("Endpoints missing from this run", comparison["missing_endpoints"])
    ]
  end

  defp endpoint_table([]), do: []

  defp endpoint_table(endpoints) do
    [
      "",
      "| Endpoint | Requests | p50 | p95 | Errors |",
      "| :--- | ---: | ---: | ---: | ---: |",
      endpoints
      |> Enum.take(20)
      |> Enum.map(fn endpoint ->
        latency = endpoint["latency_ms"] || %{}

        row([
          cell(endpoint["name"]),
          "#{endpoint["count"]}",
          Summary.ms(latency["p50"]),
          Summary.ms(latency["p95"]),
          Summary.percent(endpoint["failed_rate"])
        ])
      end)
    ]
  end

  defp application(nil), do: []

  defp application(%{"operations" => operations, "vm" => vm} = application) do
    rows =
      operations
      |> Enum.take(20)
      |> Enum.map(fn operation ->
        row([
          cell(operation["name"]),
          "#{operation["count"]}",
          Summary.ms(operation["mean_ms"]),
          Summary.number(operation["queries_per_call"]),
          Summary.ms(operation["query_ms_per_call"]),
          Summary.ms(operation["queue_ms_per_call"])
        ])
      end)

    table =
      if rows == [],
        do: [],
        else: [
          "",
          "| In the application | Calls | Mean | Queries | In queries | Waiting for the database |",
          "| :--- | ---: | ---: | ---: | ---: | ---: |" | rows
        ]

    table ++
      list("Repeated queries", Summary.repeated_queries(application)) ++
      ["", "Application VM: " <> Summary.vm_text(vm)]
  end

  defp row(cells), do: "| " <> Enum.join(cells, " | ") <> " |"

  defp signed(nil), do: "-"
  defp signed(value) when value > 0, do: "+#{Summary.number(value)}%"
  defp signed(value), do: "#{Summary.number(value)}%"

  # Names come from recorded data, so they must not become markup or mentions.
  defp cell(text) do
    text = text |> String.replace(~r/[\p{Cc}\p{Cf}]/u, " ") |> String.replace("`", "'")
    "`" <> String.replace(text, "|", "\\|") <> "`"
  end
end
