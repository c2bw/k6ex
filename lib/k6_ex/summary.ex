defmodule K6Ex.Summary do
  @moduledoc """
  A readable overview of a saved run: requests, latency, errors, checks and endpoints.

  `build/1` returns a JSON-compatible map. It is prepared when a run finishes. Latency
  values are milliseconds from `http_req_duration`, with the same exact
  quantiles as `K6Ex.Statistics`. The request rate and failed thresholds come
  from k6's own end-of-test summary, so they are `nil` for imported samples.
  HTTP and socket quantiles are exact up to 1,000,000 durations each. Beyond that they
  are approximate, within 1% of the exact value. `"quantiles"` tells which, and
  `"limits"` has `"http_exact"` and `"socket_exact"`. A summary saved before this was possible
  is calculated again from the samples, and has `nil` quantiles when they are gone.
  Failure rates require equal counts of duration and failure samples per endpoint.
  The verdict preserves the engine decision. ExUnit and regression policies can
  impose additional requirements.
  """

  alias K6Ex.{CLI, Error, Manifest, Results, Run}
  alias K6Ex.Statistics.{Accumulator, Pool}

  @max_exact 1_000_000
  @max_names 200
  @shown_endpoints 20
  @shown_checks 10
  @other "(other)"
  @endpoint %{count: 0, failed: 0, observed: 0}

  @version 2

  @doc "Summarizes a run. Fails when the run has no readable samples."
  @spec build(Run.t()) :: {:ok, map()} | {:error, Error.t()}
  def build(%Run{} = run) do
    with {:ok, analysis} <- analysis(run) do
      summary = run.manifest |> report(analysis) |> Map.put("application", application(run))
      {:ok, Map.put(summary, "verdict", K6Ex.Verdict.describe(summary))}
    end
  end

  defp application(run) do
    with path when is_binary(path) <- run.manifest["artifacts"]["application"],
         {:ok, path} <- Manifest.artifact_path(run.path, path),
         {:ok, %{"version" => 1} = application} <- Manifest.read_json(path, 16_777_216) do
      application
      |> Map.delete("version")
      |> Map.merge(%{"schema_version" => 1, "kind" => "application"})
    else
      _ -> nil
    end
  end

  # Finished runs keep their analysis, so the samples are read only for older runs.
  defp analysis(run) do
    case saved_analysis(run) do
      {:ok, analysis, true} -> {:ok, analysis}
      {:ok, analysis, false} -> with {:error, _} <- read_analysis(run), do: {:ok, analysis}
      :error -> read_analysis(run)
    end
  end

  defp read_analysis(run) do
    case Results.reduce_samples(run, [], initial(), &{:cont, add(&1, &2)}) do
      {:ok, totals} ->
        {:ok, analyze(totals)}

      {:error, _} ->
        {:error, %Error{kind: :invalid_output, message: "No readable samples", run: run}}
    end
  end

  defp saved_analysis(run) do
    with path when is_binary(path) <- run.manifest["artifacts"]["analysis"],
         {:ok, path} <- Manifest.artifact_path(run.path, path),
         {:ok,
          %{
            "version" => @version,
            "requests" => %{"count" => _, "failure_samples" => _},
            "limits" => %{} = limits,
            "endpoints" => endpoints,
            "checks" => %{"failed" => _}
          } = analysis}
         when is_list(endpoints) <- Manifest.read_json(path, 16_777_216) do
      # Earlier versions had no quantiles beyond the exact limit.
      complete? =
        is_map(analysis["quantiles"]) or (limits["http_exact"] and limits["socket_exact"])

      {:ok, Map.put_new(analysis, "quantiles", saved_methods(analysis)), complete?}
    else
      _ -> :error
    end
  end

  defp saved_methods(%{"limits" => limits} = analysis) do
    sockets = Enum.sum_by(analysis["live_view"] || [], & &1["count"])

    %{
      "http" => saved_method(limits["http_exact"], analysis["requests"]["count"]),
      "socket" => saved_method(limits["socket_exact"], sockets)
    }
  end

  defp saved_method(false, count), do: Pool.describe(:none, count, nil, false)
  defp saved_method(_, count), do: Pool.describe(:exact, count, nil, false)

  @doc false
  def initial do
    %{
      requests: 0,
      http: pool(),
      sockets: pool(),
      grouped: [],
      endpoints: %{},
      checks: %{},
      live: %{},
      iterations: 0,
      dropped: 0,
      vus: nil
    }
  end

  # Names are limited, so the size of all sketches together is too.
  defp pool, do: Pool.new(mode: :auto, max_exact: @max_exact, max_bins: :infinity)

  @doc false
  def add(sample, totals)

  def add(%{metric: "http_req_duration"} = sample, totals) do
    totals = %{totals | requests: totals.requests + 1}

    {name, totals} =
      update_name(totals, :endpoints, sample, @endpoint, &%{&1 | count: &1.count + 1})

    {:ok, http} = Pool.add(totals.http, name, sample.value)
    %{totals | http: http}
  end

  def add(%{metric: "http_req_failed"} = sample, totals) do
    failed = if sample.value != 0, do: 1, else: 0

    {_, totals} =
      update_name(totals, :endpoints, sample, @endpoint, fn endpoint ->
        %{endpoint | failed: endpoint.failed + failed, observed: endpoint.observed + 1}
      end)

    totals
  end

  def add(%{metric: "checks"} = sample, totals) do
    {passed, failed} = if sample.value != 0, do: {1, 0}, else: {0, 1}
    name = tag(sample, "check")

    {_, totals} =
      update_bounded(totals, :checks, name, {0, 0}, fn {p, f} -> {p + passed, f + failed} end)

    totals
  end

  def add(%{metric: metric} = sample, totals)
      when metric in [
             "liveview_join_duration",
             "liveview_event_duration",
             "channel_join_duration",
             "channel_push_duration"
           ] do
    page = tag(sample, "name")

    name =
      if metric in ["liveview_join_duration", "channel_join_duration"],
        do: page <> " join",
        else: page <> " " <> tag(sample, "event")

    {name, totals} = update_bounded(totals, :live, name, 0, &(&1 + 1))
    {:ok, sockets} = Pool.add(totals.sockets, name, sample.value)
    %{totals | sockets: sockets}
  end

  def add(%{metric: "iterations", value: value}, totals),
    do: %{totals | iterations: totals.iterations + value}

  def add(%{metric: "dropped_iterations", value: value}, totals),
    do: %{totals | dropped: totals.dropped + value}

  def add(%{metric: "vus_max", value: value}, totals),
    do: %{totals | vus: if(totals.vus, do: max(totals.vus, value), else: value)}

  def add(_, totals), do: totals

  defp update_name(totals, field, sample, initial, fun),
    do: update_bounded(totals, field, tag(sample, "name"), initial, fun)

  defp update_bounded(totals, field, name, initial, fun) do
    map = Map.fetch!(totals, field)

    {name, totals} =
      if is_map_key(map, name) or map_size(map) < @max_names do
        {name, totals}
      else
        {@other, %{totals | grouped: Enum.uniq([Atom.to_string(field) | totals.grouped])}}
      end

    {name, %{totals | field => Map.put(map, name, fun.(Map.get(map, name, initial)))}}
  end

  defp tag(%{tags: tags}, key) when is_map(tags) do
    case tags[key] do
      value when is_binary(value) and value != "" -> value
      _ -> "(unnamed)"
    end
  end

  defp tag(_, _), do: "(unnamed)"

  @doc false
  # Everything derived from samples alone, ready to store as JSON.
  def analyze(totals) do
    failed = totals.endpoints |> Map.values() |> Enum.sum_by(& &1.failed)
    observed = Enum.sum_by(Map.values(totals.endpoints), & &1.observed)
    covered = Enum.all?(totals.endpoints, fn {_, e} -> e.observed == e.count end)

    checks =
      Enum.map(totals.checks, fn {name, {passed, failed}} ->
        %{"name" => name, "passed" => passed, "failed" => failed}
      end)

    endpoints =
      totals.endpoints
      |> Enum.map(fn {name, endpoint} ->
        %{
          "name" => name,
          "count" => endpoint.count,
          "failure_samples" => endpoint.observed,
          "failures" => endpoint.failed,
          "failed_rate" =>
            if(endpoint.observed == endpoint.count, do: ratio(endpoint.failed, endpoint.count)),
          "latency_ms" => latency(Pool.fetch(totals.http, name))
        }
      end)
      |> Enum.sort_by(&{-&1["count"], &1["name"]})

    %{
      "version" => @version,
      "limits" => %{
        "grouped" => Enum.sort(totals.grouped),
        "http_exact" => totals.http.current == :exact,
        "socket_exact" => totals.sockets.current == :exact
      },
      "quantiles" => %{
        "http" => Pool.describe(totals.http),
        "socket" => Pool.describe(totals.sockets)
      },
      "iterations" => totals.iterations,
      "dropped_iterations" => totals.dropped,
      "max_vus" => totals.vus,
      "requests" => %{
        "count" => totals.requests,
        "failure_samples" => observed,
        "failures" => failed,
        "failed_rate" => if(covered, do: ratio(failed, totals.requests))
      },
      "latency_ms" => latency({:ok, Pool.total(totals.http)}),
      "checks" => %{
        "passed" => Enum.sum_by(checks, & &1["passed"]),
        "failed" => Enum.sum_by(checks, & &1["failed"]),
        "failing" =>
          checks |> Enum.filter(&(&1["failed"] > 0)) |> Enum.sort_by(&{-&1["failed"], &1["name"]})
      },
      "endpoints" => endpoints,
      "live_view" =>
        totals.live
        |> Enum.sort()
        |> Enum.map(fn {name, count} ->
          %{
            "name" => name,
            "count" => count,
            "latency_ms" => latency(Pool.fetch(totals.sockets, name))
          }
        end)
    }
  end

  defp report(manifest, analysis) do
    analysis
    |> Map.delete("version")
    |> Map.merge(%{"schema_version" => 1, "kind" => "summary"})
    |> Map.merge(
      Map.take(manifest, [
        "engine_status",
        "threshold_verdict",
        "failed_thresholds",
        "data_state",
        "duration_ms"
      ])
    )
    |> Map.put_new("failed_thresholds", nil)
    |> put_in(["requests", "per_second"], manifest["requests_per_second"])
  end

  defp ratio(_, 0), do: nil
  defp ratio(part, whole), do: part / whole

  defp latency({:ok, %{count: count} = acc}) when count > 0 do
    [p50, p95, p99] = Accumulator.quantiles(acc, [0.5, 0.95, 0.99])
    %{"p50" => p50, "p95" => p95, "p99" => p99, "max" => acc.max}
  end

  defp latency(_), do: nil

  @doc "Formats a summary for a terminal."
  @spec text(map()) :: String.t()
  def text(summary) do
    [
      line("Result", result(summary)),
      if(summary["limits"]["grouped"] != [],
        do: "Grouped into (other): " <> Enum.join(summary["limits"]["grouped"], ", ")
      ),
      method_text("HTTP", summary["quantiles"]["http"]),
      method_text("Socket", summary["quantiles"]["socket"]),
      line("Requests", requests(summary)),
      line("Latency", latency_text(summary["latency_ms"])),
      line("Checks", checks_text(summary["checks"])),
      load(summary),
      failed_thresholds(summary["failed_thresholds"]),
      failing_checks(summary["checks"]["failing"]),
      table("Endpoints", summary["endpoints"], true),
      table("LiveView and channels", summary["live_view"], false),
      application_text(summary["application"])
    ]
    |> List.flatten()
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  @doc false
  # Exact quantiles need no remark.
  def method_text(name, %{"method" => "approximate", "accuracy" => accuracy}) do
    if accuracy["guaranteed"],
      do:
        "#{name} quantiles are approximate, within #{number(accuracy["relative_error"] * 100)}%",
      else: "#{name} quantiles are approximate, of unknown accuracy"
  end

  def method_text(name, %{"method" => "none"}), do: "#{name} quantile limit exceeded"
  def method_text(_, _), do: nil

  @doc false
  def result(summary) do
    status = String.replace(summary["engine_status"], "_", " ")

    verdict =
      case summary["threshold_verdict"] do
        "passed" -> "thresholds passed"
        "failed" -> "thresholds failed"
        "none" -> "no thresholds set"
        _ -> "thresholds unknown"
      end

    data =
      if summary["data_state"] in ["complete", "summary_only"],
        do: "",
        else: ", #{summary["data_state"]} data"

    if status == "threshold failed",
      do: "thresholds failed" <> data,
      else: "#{status}, #{verdict}#{data}"
  end

  defp requests(%{"requests" => %{"count" => 0}}), do: "none"

  defp requests(%{"requests" => requests}) do
    rate = if requests["per_second"], do: " (#{number(requests["per_second"])}/s)", else: ""

    failures =
      if is_nil(requests["failed_rate"]),
        do: "failure rate unknown",
        else: "#{percent(requests["failed_rate"])} failed"

    "#{requests["count"]}#{rate}, #{failures}"
  end

  defp latency_text(nil), do: nil

  defp latency_text(latency) do
    Enum.map_join(~w(p50 p95 p99 max), "  ", &"#{&1} #{ms(latency[&1])}")
  end

  defp checks_text(%{"passed" => 0, "failed" => 0}), do: nil
  defp checks_text(checks), do: "#{checks["passed"]} passed, #{checks["failed"]} failed"

  defp load(summary) do
    [
      line(
        "Load",
        "#{number(summary["iterations"])} iterations" <>
          if(summary["max_vus"], do: ", up to #{number(summary["max_vus"])} VUs", else: "")
      ),
      if(summary["dropped_iterations"] > 0,
        do: line("Dropped", "#{number(summary["dropped_iterations"])} iterations, raise max_vus")
      )
    ]
  end

  defp failed_thresholds(failed) when failed in [nil, []], do: nil

  defp failed_thresholds(failed) do
    [
      "",
      "Failed thresholds"
      | Enum.map(failed, &"  #{CLI.terminal(&1["metric"])}: #{CLI.terminal(&1["expression"])}")
    ]
  end

  defp failing_checks([]), do: nil

  defp failing_checks(checks) do
    shown =
      checks
      |> Enum.take(@shown_checks)
      |> Enum.map(fn check ->
        "  #{CLI.terminal(check["name"])}: #{check["failed"]} of #{check["failed"] + check["passed"]}"
      end)

    ["", "Failed checks" | shown] ++ more(checks, @shown_checks)
  end

  defp application_text(nil), do: nil

  defp application_text(%{"operations" => operations, "vm" => vm}) do
    rows =
      operations
      |> Enum.take(@shown_endpoints)
      |> Enum.map(fn operation ->
        [
          CLI.terminal(operation["name"]),
          "#{operation["count"]}",
          ms(operation["mean_ms"]),
          ms(operation["p95_ms"]),
          number(operation["queries_per_call"]),
          ms(operation["query_ms_per_call"]),
          ms(operation["queue_ms_per_call"])
        ]
      end)

    header = ["In the application", "calls", "mean", "p95", "queries", "in queries", "db wait"]

    [
      if(rows != [], do: ["" | align([header | rows])]),
      "",
      "Application VM: " <> vm_text(vm),
      hints(operations)
    ]
  end

  @doc false
  def vm_text(vm) do
    "memory #{megabytes(vm["memory_start_bytes"])} to #{megabytes(vm["memory_end_bytes"])}" <>
      ", at most #{megabytes(vm["memory_max_bytes"])}, " <>
      "schedulers #{percent(vm["scheduler_use"])} busy, run queue up to #{vm["run_queue_max"]}"
  end

  defp megabytes(bytes), do: "#{round(bytes / 1_048_576)} MB"

  # Repeated reads of one table are the usual sign of a missing preload.
  @doc false
  def repeated_queries(application) do
    for operation <- (application && application["operations"]) || [],
        table <- operation["tables"],
        is_number(table["queries_per_call"]) and table["queries_per_call"] >= 5,
        do:
          "#{operation["name"]} reads #{table["name"]} " <>
            "#{number(table["queries_per_call"])} times per call"
  end

  defp hints(operations) do
    case repeated_queries(%{"operations" => operations}) do
      [] -> nil
      hints -> ["", "Repeated queries" | Enum.map(hints, &("  " <> CLI.terminal(&1)))]
    end
  end

  defp table(_, [], _), do: nil

  defp table(title, rows, failures?) do
    header = [title, "count", "p50", "p95", "p99"] ++ if(failures?, do: ["failed"], else: [])

    cells =
      rows
      |> Enum.take(@shown_endpoints)
      |> Enum.map(fn row ->
        latency = row["latency_ms"] || %{}

        [
          CLI.terminal(row["name"]),
          "#{row["count"]}" | Enum.map(~w(p50 p95 p99), &ms(latency[&1]))
        ] ++
          if(failures?, do: [percent(row["failed_rate"])], else: [])
      end)

    ["" | align([header | cells])] ++ more(rows, @shown_endpoints)
  end

  defp align(table) do
    widths =
      Enum.zip_with(table, fn column ->
        column |> Enum.map(&String.length/1) |> Enum.max()
      end)

    Enum.map(table, fn [name | values] ->
      [width | rest] = widths
      values = Enum.zip_with(values, rest, &String.pad_leading/2)
      Enum.join([String.pad_trailing(name, width) | values], "  ")
    end)
  end

  defp more(rows, shown) when length(rows) > shown, do: ["  and #{length(rows) - shown} more"]
  defp more(_, _), do: []

  defp line(_, nil), do: nil
  defp line(label, value), do: String.pad_trailing(label, 10) <> value

  @doc false
  def ms(nil), do: "-"
  def ms(value) when value >= 10_000, do: "#{number(value / 1000)}s"
  def ms(value), do: "#{number(value)}ms"

  @doc false
  def percent(nil), do: "-"
  def percent(value), do: "#{:erlang.float_to_binary(value * 100.0, decimals: 2)}%"

  @doc false
  def number(nil), do: "-"
  def number(value) when is_integer(value), do: Integer.to_string(value)

  def number(value) do
    decimals = if abs(value) >= 100, do: 0, else: 2
    :erlang.float_to_binary(value * 1.0, decimals: decimals)
  end
end
