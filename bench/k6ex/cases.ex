defmodule K6Ex.Bench.Cases do
  @moduledoc false
  @compile {:no_warn_undefined, Vortex}
  # What is measured. Each case returns a small result that must be equal for all formats.

  alias K6Ex.{Analytics, Import, Query, Results, Run, Statistics}
  alias K6Ex.Bench.Dataset

  @metric "http_req_duration"
  @endpoint "endpoint-2"

  @doc "Cases as `{name, group}`, in report order."
  def all do
    reads =
      ~w(storage_only full_scan narrow_scan first_100 metric endpoint time_range combined
         matches_most matches_few custom_tag stop_early)

    # Through `K6Ex.Statistics`, which reads samples as maps from every format.
    statistics = ~w(count min_max_mean p50 p95 p99 grouped)

    # Through `K6Ex.Analytics`, which chooses the fastest strategy of the format.
    analytics = ~w(query_mean query_p95 query_p95_approximate query_endpoints query_windows
                   query_windows_endpoints query_histogram query_custom_tag)

    # The same query with each strategy, to see what native execution is worth.
    strategies = ~w(strategy_native strategy_columns strategy_rows)

    Enum.map(reads, &{&1, "read"}) ++
      Enum.map(statistics, &{&1, "statistics"}) ++
      Enum.map(analytics, &{&1, "analytics"}) ++ Enum.map(strategies, &{&1, "strategy"})
  end

  @doc "Filter and columns of a read, in the terms of `K6Ex.Results.samples/2`."
  def query(name, config) do
    span = config.duration_s * 1_000_000_000
    middle = Dataset.epoch() + div(span, 2)
    fields = [fields: [:seq, :value]]

    case name do
      "full_scan" ->
        []

      "narrow_scan" ->
        fields

      "metric" ->
        [metric: @metric] ++ fields

      "endpoint" ->
        [tags: %{"name" => @endpoint}] ++ fields

      "time_range" ->
        [from_ns: middle, until_ns: middle + div(span, 100)] ++ fields

      "combined" ->
        [
          metric: @metric,
          tags: %{"name" => @endpoint},
          from_ns: middle,
          until_ns: middle + div(span, 10)
        ] ++ fields

      "matches_most" ->
        [tags: %{"method" => "GET"}] ++ fields

      "matches_few" ->
        [metric: @metric, tags: %{"status" => "503"}] ++ fields

      "custom_tag" ->
        [tags: custom_tag(config.profile)] ++ fields
    end
  end

  defp custom_tag(:metrics), do: %{"region" => "region-2"}
  defp custom_tag(:phoenix), do: %{"event" => "search"}
  defp custom_tag(_), do: %{"check" => "status is 200"}

  # A metric that has this tag.
  defp custom_metric(:metrics), do: "cart_value"
  defp custom_metric(:phoenix), do: "liveview_event_duration"
  defp custom_metric(_), do: "checks"

  @doc "Runs a case on a source: a path to NDJSON, or a run."
  def run("storage_only", source, _config), do: storage_only(source)

  def run("first_100", source, _config), do: source |> samples([]) |> Enum.take(100) |> digest()

  def run("stop_early", source, _config) do
    # Repeated so that a leaked file or cursor shows up as an error or as memory.
    for _ <- 1..20, do: source |> samples(metric: @metric) |> Enum.take(1)
    source |> samples(metric: @metric) |> Enum.take(1) |> digest()
  end

  def run("count", source, _),
    do: Enum.reduce(samples(source, metric: @metric, fields: [:seq]), 0, fn _, n -> n + 1 end)

  def run("min_max_mean", source, _), do: statistics(source, quantiles: [])
  def run("p50", source, _), do: statistics(source, quantiles: [0.5])
  def run("p95", source, _), do: statistics(source, quantiles: [0.95])
  def run("p99", source, _), do: statistics(source, quantiles: [0.99])
  def run("grouped", source, _), do: statistics(source, quantiles: [], group_by: "scenario")

  def run("query_" <> _, path, _) when is_binary(path), do: :unsupported
  def run("strategy_" <> _, path, _) when is_binary(path), do: :unsupported

  def run("query_mean", run, _), do: query(run, & &1, [:count, :mean])
  def run("query_p95", run, _), do: query(run, & &1, [:count, :p95])

  def run("query_p95_approximate", run, _),
    do: query(run, &Analytics.options(&1, quantile_mode: :approximate), [:count, :p95])

  def run("query_endpoints", run, _),
    do: query(run, &Analytics.group_by(&1, "name"), [:count, :mean, :p95])

  def run("query_windows", run, _),
    do: query(run, &Analytics.window(&1, "10s"), [:count, :mean, :p95])

  def run("query_windows_endpoints", run, _) do
    by = &(&1 |> Analytics.window("30s") |> Analytics.group_by("scenario"))
    query(run, by, [:count, :p95])
  end

  def run("query_histogram", run, _) do
    {:ok, result} =
      run
      |> Analytics.metric(@metric)
      |> Analytics.histogram(boundaries: [10, 25, 50, 100, 250, 500, 1_000])

    result["rows"]
  end

  def run("query_custom_tag", run, config) do
    build =
      &(&1
        |> Analytics.metric(custom_metric(config.profile))
        |> Analytics.where(custom_tag(config.profile)))

    query(run, build, [:count])
  end

  def run("strategy_" <> strategy, run, _) do
    if run.manifest["storage"]["id"] == "vortex" do
      build = fn query ->
        query
        |> Analytics.window("30s")
        |> Analytics.group_by("scenario")
        |> Analytics.options(strategy: String.to_existing_atom(strategy))
      end

      query(run, build, [:count, :sum, :min, :max, :p95])
    else
      :unsupported
    end
  end

  def run(name, source, config), do: source |> samples(query(name, config)) |> digest()

  # Reads the stored bytes without making samples of them.
  defp storage_only(%Run{manifest: %{"storage" => %{"id" => "vortex"}}} = run) do
    file = Path.join(run.path, run.manifest["artifacts"]["samples"])
    vortex = Vortex

    vortex.with_file!(file, fn file ->
      Enum.each(vortex.stream!(file), & &1)
      :read
    end)
  end

  defp storage_only(%Run{} = run) do
    run.path
    |> Path.join(run.manifest["artifacts"]["samples"])
    |> File.stream!(262_144, [:compressed])
    |> Stream.run()

    :read
  end

  defp storage_only(path) do
    path |> File.stream!(262_144) |> Stream.run()
    :read
  end

  # High limits, so that every size is exact and all strategies can be compared.
  defp query(run, build, aggregates) do
    {:ok, result} =
      run
      |> Analytics.metric(@metric)
      |> Analytics.options(max_exact_samples: 20_000_000, max_groups: 100_000)
      |> build.()
      |> Analytics.aggregate(aggregates)
      |> Analytics.collect()

    result["rows"]
  end

  defp samples(%Run{} = run, opts), do: Results.samples(run, opts)

  defp samples(path, opts) do
    {:ok, query} = Query.new(opts)
    path |> Import.samples() |> Stream.filter(&Query.matches?(query, &1))
  end

  defp digest(samples) do
    {count, sum, seq} =
      Enum.reduce(samples, {0, 0.0, 0}, fn s, {count, sum, seq} ->
        {count + 1, sum + s.value, seq + s.seq}
      end)

    %{"count" => count, "sum" => sum, "seq_sum" => seq}
  end

  defp statistics(%Run{} = run, opts) do
    opts = [max_exact_samples: 1_000_000_000] ++ opts
    {:ok, report} = Statistics.calculate(run, @metric, opts)
    Map.take(report, ["statistics", "groups"])
  end

  # Plain NDJSON has no run to ask.
  defp statistics(_path, _opts), do: :unsupported

  @doc "Order-sensitive digest of every field of every sample."
  def content(source) do
    source
    |> samples([])
    |> Enum.reduce(0, fn sample, hash -> :erlang.phash2({hash, sample}, 4_294_967_296) end)
  end
end
