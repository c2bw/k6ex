defmodule K6Ex.Bench.Cases do
  @moduledoc false
  # What is measured. Each case returns a small result that must be equal for all formats.

  alias K6Ex.{Import, Query, Results, Run, Statistics}
  alias K6Ex.Bench.Dataset

  @metric "http_req_duration"
  @endpoint "endpoint-2"

  @doc "Cases as `{name, group}`, in report order."
  def all do
    reads =
      ~w(storage_only full_scan narrow_scan first_100 metric endpoint time_range combined
         matches_most matches_few custom_tag stop_early)

    analytics = ~w(count min_max_mean p50 p95 p99 grouped)
    Enum.map(reads, &{&1, "read"}) ++ Enum.map(analytics, &{&1, "analytics"})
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
