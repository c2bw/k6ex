defmodule Dashboard.Queries do
  @moduledoc """
  The questions that the pages ask. All numbers come from `K6Ex.Analytics`, and every result is
  small enough to send to a browser.
  """

  alias K6Ex.Analytics

  @points 150
  @windows [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1_800, 3_600, 7_200, 21_600, 86_400]
  @boundaries [1, 2, 5, 10, 20, 50, 100, 200, 500, 1_000, 2_000, 5_000, 10_000, 30_000]

  @doc "Windows to offer for these runs, shortest first. None makes a chart of too many points."
  def windows(runs) do
    seconds = runs |> Enum.map(&seconds/1) |> Enum.max()
    fitting = Enum.filter(@windows, &(seconds / &1 <= 4 * @points))
    default = Enum.find(@windows, List.last(@windows), &(seconds / &1 <= @points))
    choices = fitting |> Enum.take(5) |> Kernel.++([default]) |> Enum.uniq() |> Enum.sort()
    {default, choices}
  end

  defp seconds(%{manifest: %{"min_timestamp_ns" => first, "max_timestamp_ns" => last}})
       when is_integer(first) and is_integer(last),
       do: max((last - first) / 1.0e9, 1)

  defp seconds(_), do: 1

  @doc "One chart of a run over time. `nil` when the run does not have the metric."
  def series(run, chart, endpoint, window) do
    {metric, aggregates, by_endpoint?} = chart(chart)

    with {:ok, metrics} <- K6Ex.Results.metrics(run) do
      if is_map_key(metrics, metric) do
        query =
          run
          |> Analytics.metric(metric)
          |> Analytics.window("#{window}s", fill: true)
          |> Analytics.aggregate(aggregates)

        query =
          if endpoint && by_endpoint?, do: Analytics.where(query, name: endpoint), else: query

        with {:ok, result} <- Analytics.collect(query), do: {:ok, lines(result, chart)}
      else
        {:ok, nil}
      end
    end
  end

  defp chart(:latency), do: {"http_req_duration", [:p50, :p95, :p99], true}
  defp chart(:throughput), do: {"http_reqs", [:per_second], true}
  defp chart(:failures), do: {"http_req_failed", [:failure_rate], true}
  defp chart(:users), do: {"vus", [:max], false}
  defp chart(:dropped), do: {"dropped_iterations", [:sum], false}

  defp lines(result, chart) do
    # A window that the run covers only in part has a rate that is too low.
    {partial, rows} =
      if chart == :throughput,
        do: Enum.split_with(result["rows"], & &1["window"]["partial"]),
        else: {[], result["rows"]}

    scale = if chart == :failures, do: 100, else: 1

    %{
      series:
        for name <- result["aggregates"] do
          %{
            name: name,
            points:
              for row <- rows do
                value = row["values"][name]
                # k6 records nothing when it drops nothing.
                value = if chart == :dropped, do: value || 0, else: value
                {row["window"]["elapsed_s"], value && value * scale}
              end
          }
        end,
      quantiles: result["quantiles"],
      omitted: length(partial)
    }
  end

  @doc "The same latency percentile of two runs over time."
  def compare(baseline, run, endpoint, window) do
    with {:ok, result} <-
           Analytics.compare([baseline, run],
             metric: "http_req_duration",
             window: "#{window}s",
             aggregate: :p95,
             where: if(endpoint, do: [name: endpoint], else: [])
           ) do
      series =
        for {name, index} <- [{"baseline", 0}, {"this run", 1}] do
          points =
            for row <- result["rows"],
                do: {row["elapsed_s"], Enum.at(row["runs"], index)["value"]}

          %{name: name, points: points}
        end

      methods = Enum.map(result["runs"], & &1["quantiles"])
      # The less certain method counts for the chart.
      quantiles = Enum.find(methods, hd(methods), &(&1["method"] == "approximate"))
      quantiles = Map.put(quantiles, "samples", Enum.sum_by(methods, & &1["samples"]))
      {:ok, %{series: series, quantiles: quantiles, omitted: 0}}
    end
  end

  @doc "Shares of requests by latency for one or more named runs."
  def distribution(runs, endpoint) do
    Enum.reduce_while(runs, {:ok, []}, fn {name, run}, {:ok, found} ->
      query = Analytics.metric(run, "http_req_duration")
      query = if endpoint, do: Analytics.where(query, name: endpoint), else: query

      case Analytics.histogram(query, boundaries: @boundaries, normalize: true) do
        {:ok, %{"rows" => [%{"values" => %{"buckets" => buckets}}]}} ->
          {:cont, {:ok, found ++ [{name, buckets}]}}

        error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, found} -> {:ok, trim(found)}
      # A run without HTTP requests has no distribution.
      {:error, %{kind: :unknown_metric}} -> {:ok, nil}
      error -> error
    end
  end

  # Without the empty buckets at both ends.
  defp trim(found) do
    counts =
      Enum.zip_with(Enum.map(found, &elem(&1, 1)), fn b -> Enum.sum_by(b, & &1["count"]) end)

    case Enum.with_index(counts) |> Enum.filter(&(elem(&1, 0) > 0)) |> Enum.map(&elem(&1, 1)) do
      [] ->
        nil

      used ->
        {first, last} = Enum.min_max(used)

        for {name, buckets} <- found do
          %{
            name: name,
            bars:
              for bucket <- Enum.slice(buckets, first..last) do
                {label(bucket), (bucket["share"] || 0) * 100, bucket["count"]}
              end
          }
        end
    end
  end

  defp label(%{"lower" => nil, "upper" => upper}), do: "<#{upper}"
  defp label(%{"lower" => lower, "upper" => nil}), do: "≥#{lower}"
  defp label(%{"lower" => lower, "upper" => upper}), do: "#{lower}–#{upper}"
end
