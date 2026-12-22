defmodule K6Ex.Analytics.Plan do
  @moduledoc false
  # Checks a query against a run and chooses how to execute it. Reads the manifest and the
  # metric definitions, and never the samples.

  alias K6Ex.{Error, Query, Results, Statistics, Validator}
  alias K6Ex.Storage.Vortex, as: Columnar

  @strategies [:auto, :native, :columns, :rows]
  @i64 9_223_372_036_854_775_807

  # What each metric type allows. A sum of gauge values or a mean of increments has no meaning.
  @distribution ~w(min max mean stddev stddev_pop)a
  @allowed %{
    "counter" => ~w(count sum per_second samples_per_second)a,
    "gauge" => ~w(count samples_per_second last)a ++ @distribution,
    "rate" => ~w(count rate failure_rate samples_per_second)a,
    "trend" => ~w(count sum samples_per_second)a ++ @distribution
  }
  @quantiles %{p50: 0.5, p90: 0.9, p95: 0.95, p99: 0.99, median: 0.5}
  @simple ~w(count sum per_second samples_per_second rate failure_rate last)a ++ @distribution

  @options [
    :strategy,
    :quantile_mode,
    :max_exact_samples,
    :relative_accuracy,
    :max_sketch_bins,
    :max_groups,
    :max_rows,
    :overflow,
    :max_lateness,
    :timeout
  ]

  defstruct [
    :run,
    :query,
    :type,
    :contains,
    :window,
    :origin,
    :base,
    :fill,
    :limit,
    :strategy,
    :reason,
    :span,
    :max_groups,
    :max_rows,
    :overflow,
    :max_lateness,
    :max_exact,
    :timeout,
    :mode,
    pool: [],
    group_by: [],
    aggregates: [],
    boundaries: nil,
    cumulative: false,
    normalize: false
  ]

  def build(%K6Ex.Analytics{} = q, streaming \\ []) do
    options = q.options ++ streaming

    with :ok <- known_options(options),
         {:ok, query} <- sample_query(q),
         {:ok, groups} <- groups(q.group_by),
         {:ok, type, contains} <- metric_type(q),
         {:ok, aggregates} <- aggregates(q, type),
         {:ok, window, origin} <- window(q),
         {:ok, settings} <- settings(options),
         :ok <- limit(q.limit) do
      plan =
        struct!(
          %__MODULE__{
            run: q.run,
            query: query,
            type: type,
            contains: contains,
            window: window,
            origin: origin,
            fill: q.fill,
            limit: q.limit,
            span: span(q.run),
            group_by: groups,
            aggregates: aggregates,
            boundaries: q.histogram[:boundaries],
            cumulative: q.histogram[:cumulative] || false,
            normalize: q.histogram[:normalize] || false
          },
          settings
        )

      # Without a requested quantile there is no distribution to keep.
      plan = if quantiles(plan) == [], do: %{plan | mode: :none}, else: plan
      plan = %{plan | base: base(plan)}

      with :ok <- lateness(plan), do: strategy(plan, options[:strategy] || :auto)
    end
  end

  def quantiles(plan), do: for({_, {:quantile, fraction}} <- plan.aggregates, do: fraction)

  def wants?(plan, names), do: Enum.any?(plan.aggregates, fn {_, a} -> a in names end)

  @doc "Tags to group by, without the metric."
  def tags(plan), do: for({:tag, name} <- plan.group_by, do: name)
  def metric?(plan), do: :metric in plan.group_by

  @doc "Columns or fields that execution reads, for filters, keys and aggregates."
  def fields(plan) do
    residual = plan.strategy == :rows

    Enum.uniq(
      if(plan.window || wants?(plan, [:last]), do: [:timestamp_ns], else: []) ++
        if(wants?(plan, [:last]), do: [:seq], else: []) ++
        if(tags(plan) != [], do: [:tags], else: []) ++
        if(metric?(plan), do: [:metric], else: []) ++
        if(value?(plan) or residual, do: [:value], else: [])
    )
    |> case do
      [] -> [:value]
      fields -> fields
    end
  end

  @doc "Whether aggregates read the value of a sample."
  def value?(plan) do
    plan.boundaries != nil or
      Enum.any?(plan.aggregates, fn {_, a} -> a not in [:count, :samples_per_second] end)
  end

  @doc "Seconds that a row covers, for rates. Bounds of the query cut windows."
  def seconds(plan, nil) do
    {first, last} = plan.span || {nil, nil}
    from = plan.query.from_ns || first
    until = plan.query.until_ns || (last && last + 1)
    # A run of one instant has no duration.
    explicit? = plan.query.from_ns && plan.query.until_ns
    if from && until && (explicit? || last > first) && until > from, do: (until - from) / 1.0e9
  end

  def seconds(plan, index) do
    {start, stop} = bounds(plan, index)
    from = if plan.query.from_ns, do: max(start, plan.query.from_ns), else: start
    until = if plan.query.until_ns, do: min(stop, plan.query.until_ns), else: stop
    if until > from, do: (until - from) / 1.0e9
  end

  def bounds(plan, index),
    do: {plan.origin + index * plan.window, plan.origin + (index + 1) * plan.window}

  @doc "Whether the query or the recorded run covers only a part of a window."
  def partial?(plan, index) do
    {start, stop} = bounds(plan, index)
    {first, last} = covered(plan)
    start < first or stop > last + 1
  end

  @doc "First and last nanosecond that can have samples."
  def covered(plan) do
    {first, last} = plan.span || {plan.origin, plan.origin}
    first = if plan.query.from_ns, do: max(first, plan.query.from_ns), else: first
    last = if plan.query.until_ns, do: min(last, plan.query.until_ns - 1), else: last
    {first, last}
  end

  defp known_options(options) do
    case Enum.uniq(Keyword.keys(options)) -- @options do
      [] -> :ok
      unknown -> invalid("Unknown options: #{Enum.map_join(unknown, ", ", &inspect/1)}")
    end
  end

  defp sample_query(q) do
    with {:ok, from} <- time(q.from, "from"),
         {:ok, until} <- time(q.until, "until") do
      case Query.new(
             metric: q.metric,
             tags: q.tags,
             value: q.value,
             from_ns: from,
             until_ns: until
           ) do
        {:ok, query} ->
          {:ok, query}

        _ ->
          invalid(
            "Invalid filter. Tags need string names and JSON values, value conditions " <>
              "an operator and a number, and the time range a start before its end"
          )
      end
    end
  end

  def time(nil, _), do: {:ok, nil}
  def time(ns, _) when is_integer(ns), do: {:ok, ns}
  def time(%DateTime{} = time, _), do: {:ok, DateTime.to_unix(time, :nanosecond)}

  def time(_, name),
    do: invalid("#{name} must be a DateTime or an integer of UTC epoch nanoseconds")

  defp groups(names) do
    groups =
      Enum.map(names, fn
        :metric -> :metric
        name when is_binary(name) -> if String.valid?(name), do: {:tag, name}, else: :error
        name when is_atom(name) and name not in [nil, true, false] -> {:tag, Atom.to_string(name)}
        _ -> :error
      end)

    if :error in groups or Enum.uniq(groups) != groups,
      do: invalid("Group by distinct tag names, or :metric"),
      else: {:ok, groups}
  end

  defp metric_type(%{metric: nil} = q) do
    # Different metrics share only the number of samples.
    if q.histogram == nil and
         Enum.all?(q.aggregates, &(&1 in [:count, :samples_per_second])),
       do: {:ok, nil, nil},
       else: invalid("Choose a metric with metric/2. Without one, only :count works")
  end

  defp metric_type(q) do
    with {:ok, definitions} <- Results.metrics(q.run) do
      case definitions[q.metric] do
        %{"type" => type} = metric when is_map_key(@allowed, type) ->
          {:ok, type, metric["contains"]}

        nil ->
          fail(q.run, :unknown_metric, "The run has no metric #{inspect(q.metric)}")

        _ ->
          fail(q.run, :unsupported_metric, "The metric has an unsupported type")
      end
    end
  end

  defp aggregates(%{histogram: nil, aggregates: []}, _),
    do: invalid("Choose what to calculate with aggregate/2 or histogram/2")

  defp aggregates(q, type) do
    named = Enum.map(q.aggregates, &aggregate/1)
    names = Enum.map(named, &elem(&1, 0))
    wrong = for {name, {_, a}} <- Enum.zip(q.aggregates, named), a == :error, do: name

    cond do
      wrong != [] ->
        invalid("Unknown aggregate #{inspect(hd(wrong))}")

      Enum.uniq(names) != names ->
        invalid("Each aggregate can be used once")

      q.histogram != nil and not boundaries?(q.histogram[:boundaries]) ->
        invalid("Histogram boundaries must be increasing numbers")

      q.histogram != nil and type not in ["trend", "gauge"] ->
        invalid("A histogram needs a trend or gauge metric, and this is a #{type}")

      true ->
        check_types(named, type)
    end
  end

  defp check_types(named, nil), do: {:ok, named}

  defp check_types(named, type) do
    case Enum.find(named, fn {_, a} -> not allowed?(a, type) end) do
      nil ->
        {:ok, named}

      {name, _} ->
        quantiles = if type in ["trend", "gauge"], do: ", :p95 and other percentiles", else: ""

        invalid(
          "#{name} has no meaning for a #{type}. Use #{Enum.map_join(@allowed[type], ", ", &inspect/1)}" <>
            quantiles
        )
    end
  end

  defp allowed?({:quantile, _}, type), do: type in ["trend", "gauge"]
  defp allowed?(name, type), do: name in @allowed[type]

  defp aggregate(name) when name in @simple, do: {Atom.to_string(name), name}

  defp aggregate(name) when is_map_key(@quantiles, name),
    do: {Atom.to_string(name), {:quantile, @quantiles[name]}}

  defp aggregate({:percentile, p}) when is_number(p) and p >= 0 and p <= 100,
    do: {"p#{p}", {:quantile, p / 100}}

  defp aggregate(_), do: {nil, :error}

  defp boundaries?([_ | _] = list),
    do: Enum.all?(list, &is_number/1) and list == list |> Enum.sort() |> Enum.dedup()

  defp boundaries?(_), do: false

  defp window(%{window: nil}), do: {:ok, nil, nil}

  defp window(q) do
    size = if is_integer(q.window), do: q.window, else: Validator.duration_ns(q.window)

    with true <- (is_integer(size) and size > 0 and size <= @i64) || :size,
         {:ok, origin} <- time(q.origin, "origin"),
         origin when is_integer(origin) <- origin || q.run.manifest["min_timestamp_ns"] || 0 do
      {:ok, size, origin}
    else
      :size -> invalid(~s(A window is a duration such as "100ms", "5s" or "1m"))
      error -> error
    end
  end

  defp settings(options) do
    max_exact = Keyword.get(options, :max_exact_samples, 100_000)
    max_groups = Keyword.get(options, :max_groups, 1_000)
    max_rows = Keyword.get(options, :max_rows, 100_000)
    timeout = Keyword.get(options, :timeout, 300_000)
    overflow = Keyword.get(options, :overflow, :error)
    lateness = options[:max_lateness]
    options = Keyword.put_new(options, :quantile_mode, :auto)

    cond do
      not Enum.all?([max_exact, max_groups, max_rows, timeout], &(is_integer(&1) and &1 > 0)) ->
        invalid("Limits and the timeout must be positive integers")

      timeout > 3_600_000 ->
        invalid("The timeout is at most one hour")

      overflow not in [:error, :other] ->
        invalid("overflow is :error or :other")

      Statistics.quantile_options(options) == :error ->
        invalid(
          "Invalid quantile options. The mode is :auto, :exact, :approximate or :none, and " <>
            "the accuracy from 0.0001 to 0.5"
        )

      Keyword.get(options, :strategy, :auto) not in @strategies ->
        invalid("strategy is one of #{Enum.map_join(@strategies, ", ", &inspect/1)}")

      true ->
        {:ok,
         %{
           max_exact: max_exact,
           max_groups: max_groups,
           max_rows: max_rows,
           timeout: timeout,
           overflow: overflow,
           max_lateness: lateness,
           mode: options[:quantile_mode],
           pool: [max_exact: max_exact] ++ Statistics.pool_options(options)
         }}
    end
  end

  defp limit(nil), do: :ok
  defp limit(n) when is_integer(n) and n > 0, do: :ok
  defp limit(_), do: invalid("The limit must be a positive integer")

  defp lateness(%{max_lateness: nil}), do: :ok

  defp lateness(plan) do
    cond do
      plan.window == nil -> invalid("max_lateness needs a window")
      plan.fill -> invalid("Empty windows cannot be filled in while streaming")
      Validator.duration_ns(plan.max_lateness) || plan.max_lateness == 0 -> :ok
      true -> invalid(~s(max_lateness is a duration such as "2s", or 0))
    end
  end

  defp span(run) do
    with %{"min_timestamp_ns" => first, "max_timestamp_ns" => last}
         when is_integer(first) and is_integer(last) <- run.manifest,
         do: {first, last},
         else: (_ -> nil)
  end

  # The start of the first window that can have samples, so that native window numbers are
  # never negative, where native division would round the other way.
  defp base(%{window: nil}), do: nil

  defp base(plan) do
    {first, _} = covered(plan)
    plan.origin + Integer.floor_div(first - plan.origin, plan.window) * plan.window
  end

  defp strategy(plan, requested) do
    {best, reason} = best(plan)
    order = [:native, :columns, :rows]

    cond do
      requested == :auto ->
        {:ok, %{plan | strategy: best, reason: reason}}

      Enum.find_index(order, &(&1 == requested)) >= Enum.find_index(order, &(&1 == best)) ->
        {:ok, %{plan | strategy: requested, reason: "requested"}}

      true ->
        invalid("The #{requested} strategy cannot run this query: #{reason}")
    end
  end

  defp best(%{run: %{manifest: %{"storage" => %{"id" => "vortex"}}}} = plan) do
    {_, residual} = Columnar.pushdown(plan.query)
    other = Enum.reject(tags(plan), &(&1 in Columnar.promoted_tags()))

    cond do
      residual.tags != %{} ->
        {:rows, "a tag filter needs decoded samples: #{names(residual.tags)}"}

      residual.value != [] ->
        {:rows, "a value condition is beyond the exact range of doubles"}

      other != [] ->
        {:rows, "a tag to group by has no column: #{Enum.join(other, ", ")}"}

      plan.max_lateness != nil ->
        {:columns, "windows are emitted while reading"}

      wants?(plan, [:last]) ->
        {:columns, "the last value depends on timestamps"}

      plan.overflow == :other and plan.group_by != [] ->
        {:columns, "groups beyond the limit are collected while reading"}

      plan.mode == :approximate ->
        {:columns, "approximate quantiles are calculated in Elixir"}

      plan.window != nil and not window_fits?(plan) ->
        {:columns, "window arithmetic exceeds 64 bits"}

      true ->
        {:native, "all filters, keys and aggregates run in Vortex"}
    end
  end

  defp best(_), do: {:rows, "samples are stored as JSON"}

  defp window_fits?(plan) do
    {_, last} = covered(plan)
    abs(plan.base) <= @i64 and last - plan.base <= @i64
  end

  defp names(tags), do: tags |> Map.keys() |> Enum.join(", ")

  def invalid(message), do: {:error, %Error{kind: :invalid_options, message: message}}

  defp fail(run, kind, message), do: {:error, %Error{kind: kind, message: message, run: run}}
end
