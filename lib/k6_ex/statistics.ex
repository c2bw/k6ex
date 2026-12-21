defmodule K6Ex.Statistics do
  @moduledoc """
  Derives statistics from a run's stored samples and metric declarations.

  Counters sum values and report a per-second rate over an explicit, positive
  interval. Rates report the fraction of nonzero samples. Gauges select the
  last value by timestamp and source sequence. Trend quantiles interpolate
  linearly between adjacent values at zero-based rank `(count - 1) * quantile`.

  Time filters use UTC epoch nanoseconds with an inclusive start and
  exclusive end. Empty selections have a count of zero and unavailable
  statistical values. For grouped selections, only observed groups appear.

  By default, exact quantiles retain at most 100,000 samples across all groups.
  Pass `quantiles: []` to calculate trend bounds and mean without retaining
  values. Grouping by a tag allows up to 100 groups by default. Change these
  limits with `:max_exact_samples` and `:max_groups`.
  """

  alias K6Ex.{Error, Query, Results, Run}

  @query_keys [:tags, :from_ns, :until_ns]
  @options @query_keys ++ [:group_by, :max_groups, :max_exact_samples, :quantiles]
  @metric_types ~w(counter rate trend gauge)

  @doc """
  Calculates one metric with optional tag filters, time bounds, and grouping.

      K6Ex.Statistics.calculate(run, "http_req_duration",
        tags: %{"method" => "GET"},
        group_by: "name",
        quantiles: [0.5, 0.95]
      )

  The result uses JSON-compatible keys and values. With grouping, each group
  includes `"tag_present"`, `"tag_value"` and `"statistics"`. Without grouping,
  the report has a single `"statistics"` object. Trend quantile keys are strings
  such as `"0.95"`. Rate values are fractions in [0, 1].
  """
  @spec calculate(Run.t(), String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def calculate(run, metric, opts \\ [])

  def calculate(%Run{} = run, metric, opts) when is_binary(metric) do
    with {:ok, config} <- config(metric, opts, run),
         {:ok, definitions} <- Results.metrics(run),
         {:ok, type, contains} <- metric_type(definitions[metric], run),
         {:ok, groups} <- collect(run, config, type) do
      {:ok, report(groups, type, contains, config)}
    end
  rescue
    ArithmeticError -> fail(run, :analysis_overflow, "Metric statistics exceed the numeric range")
  end

  def calculate(_, _, _), do: fail(nil, :invalid_options, "Expected a run and a metric name")

  defp config(metric, opts, run) do
    with true <- Keyword.keyword?(opts) and Keyword.keys(opts) -- @options == [],
         {:ok, query} <- Query.new([metric: metric] ++ Keyword.take(opts, @query_keys)),
         group <- opts[:group_by],
         true <- is_nil(group) or (is_binary(group) and String.valid?(group)),
         max_groups when is_integer(max_groups) and max_groups > 0 <-
           Keyword.get(opts, :max_groups, 100),
         max_exact when is_integer(max_exact) and max_exact > 0 <-
           Keyword.get(opts, :max_exact_samples, 100_000),
         quantiles when is_list(quantiles) <- Keyword.get(opts, :quantiles, [0.5, 0.95, 0.99]),
         true <- Enum.all?(quantiles, &(is_number(&1) and &1 >= 0 and &1 <= 1)) do
      duration = duration_seconds(query)

      {:ok,
       %{
         query: query,
         group: group,
         max_groups: max_groups,
         max_exact: max_exact,
         quantiles: quantiles,
         duration: duration
       }}
    else
      _ -> fail(run, :invalid_options, "Invalid statistics options")
    end
  end

  defp duration_seconds(%Query{from_ns: from, until_ns: until})
       when is_integer(from) and is_integer(until) and until > from,
       do: (until - from) / 1_000_000_000

  defp duration_seconds(_), do: nil

  defp metric_type(%{"type" => type} = definition, _run) when type in @metric_types do
    {:ok, type, definition["contains"]}
  end

  defp metric_type(nil, run), do: fail(run, :unknown_metric, "Metric has no stored declaration")

  defp metric_type(_, run),
    do: fail(run, :unsupported_metric, "Stored metric has an unsupported type")

  defp collect(run, config, type) do
    retain? = type == "trend" and config.quantiles != []

    fields = if type == "gauge", do: [:value, :timestamp_ns, :seq], else: [:value]
    fields = if config.group, do: [:tags | fields], else: fields
    query = %{config.query | fields: fields}

    case Results.reduce_samples(run, query, {%{}, 0}, fn sample, acc ->
           accumulate(acc, sample, type, config, retain?)
         end) do
      {:ok, {groups, _retained}} when is_map(groups) ->
        {:ok, groups}

      {:ok, {:limit, :groups}} ->
        fail(run, :analysis_limit, "Tag group limit exceeded", :max_groups)

      {:ok, {:limit, :samples}} ->
        fail(run, :analysis_limit, "Exact quantile sample limit exceeded", :max_exact_samples)

      {:error, error} ->
        fail(run, :invalid_output, "Could not read metric samples", error)
    end
  end

  defp accumulate({_groups, retained}, _sample, _type, config, true)
       when retained >= config.max_exact,
       do: {:halt, {:limit, :samples}}

  defp accumulate({groups, retained}, sample, type, config, retain?) do
    key = group_key(config.group, Map.get(sample, :tags))
    retained = if retain?, do: retained + 1, else: retained

    case Map.fetch(groups, key) do
      {:ok, current} ->
        {:cont, {Map.put(groups, key, add(type, current, sample, retain?)), retained}}

      :error when map_size(groups) >= config.max_groups ->
        {:halt, {:limit, :groups}}

      :error ->
        {:cont, {Map.put(groups, key, initial(type, sample, retain?)), retained}}
    end
  end

  defp group_key(nil, _tags), do: :ungrouped
  defp group_key(key, tags) when is_map(tags), do: Map.fetch(tags, key)
  defp group_key(_key, _tags), do: :error

  defp initial("counter", sample, _), do: {1, sample.value}
  defp initial("rate", sample, _), do: {1, nonzero(sample.value)}

  defp initial("trend", sample, retain?) do
    value = sample.value
    {1, value, value, value, retain([], value, retain?)}
  end

  defp initial("gauge", sample, _) do
    {1, sample.value, sample.value, {{sample.timestamp_ns, sample.seq}, sample.value}}
  end

  defp add("counter", {count, sum}, sample, _), do: {count + 1, sum + sample.value}
  defp add("rate", {count, sum}, sample, _), do: {count + 1, sum + nonzero(sample.value)}

  defp add("trend", {count, smallest, largest, mean, values}, sample, retain?) do
    value = sample.value
    count = count + 1

    {count, min(smallest, value), max(largest, value), running_mean(mean, value, count),
     retain(values, value, retain?)}
  end

  defp add("gauge", {count, smallest, largest, {key, _} = latest}, sample, _) do
    value = sample.value
    sample_key = {sample.timestamp_ns, sample.seq}
    latest = if sample_key > key, do: {sample_key, value}, else: latest
    {count + 1, min(smallest, value), max(largest, value), latest}
  end

  defp nonzero(value) when value == 0, do: 0
  defp nonzero(_value), do: 1

  defp retain(values, value, true), do: [value | values]
  defp retain(values, _value, false), do: values

  defp running_mean(mean, value, count)
       when (mean >= 0 and value >= 0) or (mean <= 0 and value <= 0),
       do: mean + (value - mean) / count

  defp running_mean(mean, value, count), do: mean * ((count - 1) / count) + value / count

  defp report(groups, type, contains, config) do
    {statistics, group_rows} = render_groups(groups, type, config)

    %{
      "kind" => "statistics",
      "schema_version" => 1,
      "metric" => config.query.metric,
      "type" => type,
      "contains" => contains,
      "unit" => unit(type, contains),
      "tags" => config.query.tags,
      "from_ns" => config.query.from_ns,
      "until_ns" => config.query.until_ns,
      "group_by" => config.group,
      "statistics" => statistics,
      "groups" => group_rows,
      "warnings" =>
        if(config.group == "url",
          do: ["Grouping by url can produce many distinct groups"],
          else: []
        )
    }
  end

  defp render_groups(groups, type, %{group: nil} = config),
    do: {render(type, groups[:ungrouped], config), []}

  defp render_groups(groups, type, config) do
    rows =
      groups
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {key, accumulator} ->
        {present?, value} = if key == :error, do: {false, nil}, else: {true, elem(key, 1)}

        %{
          "tag_present" => present?,
          "tag_value" => value,
          "statistics" => render(type, accumulator, config)
        }
      end)

    {nil, rows}
  end

  defp unit("rate", _), do: "ratio"
  defp unit(_, "time"), do: "ms"
  defp unit(_, "data"), do: "bytes"
  defp unit(_, _), do: nil

  defp render("counter", nil, _), do: %{"count" => 0, "sum" => nil, "per_second" => nil}

  defp render("counter", {count, sum}, config) do
    %{
      "count" => count,
      "sum" => sum,
      "per_second" => if(config.duration, do: sum / config.duration)
    }
  end

  defp render("rate", nil, _), do: %{"count" => 0, "nonzero" => 0, "rate" => nil}

  defp render("rate", {count, nonzero}, _),
    do: %{"count" => count, "nonzero" => nonzero, "rate" => nonzero / count}

  defp render("gauge", nil, _), do: %{"count" => 0, "min" => nil, "max" => nil, "last" => nil}

  defp render("gauge", {count, smallest, largest, {_key, last}}, _),
    do: %{"count" => count, "min" => smallest, "max" => largest, "last" => last}

  defp render("trend", nil, config) do
    quantiles = Map.new(config.quantiles, &{quantile_key(&1), nil})
    %{"count" => 0, "min" => nil, "max" => nil, "mean" => nil, "quantiles" => quantiles}
  end

  defp render("trend", {count, smallest, largest, mean, values}, config) do
    sorted = values |> Enum.sort() |> List.to_tuple()
    quantiles = Map.new(config.quantiles, &{quantile_key(&1), quantile(sorted, count, &1)})

    %{
      "count" => count,
      "min" => smallest,
      "max" => largest,
      "mean" => mean,
      "quantiles" => quantiles
    }
  end

  defp quantile_key(value) when value == 0, do: "0"
  defp quantile_key(value) when value == 1, do: "1"
  defp quantile_key(value), do: Float.to_string(value)

  @doc false
  def quantile(sorted, count, fraction) do
    rank = (count - 1) * fraction
    lower_rank = floor(rank)
    upper_rank = ceil(rank)
    interpolate(elem(sorted, lower_rank), elem(sorted, upper_rank), rank - lower_rank)
  end

  defp interpolate(lower, upper, _) when lower == upper, do: lower

  defp interpolate(lower, upper, fraction) when lower < 0 and upper > 0,
    do: lower * (1 - fraction) + upper * fraction

  defp interpolate(lower, upper, fraction), do: lower + (upper - lower) * fraction

  defp fail(run, kind, message, cause \\ nil) do
    {:error,
     %Error{kind: kind, message: message, run: run, causes: if(cause, do: [cause], else: [])}}
  end
end
