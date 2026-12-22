defmodule K6Ex.Analytics.Table do
  @moduledoc false
  # Rows of a result while samples are read. A row key is `{window, group}`, where the window is
  # an index or `nil`, and the group a list with `{:ok, value}` or `:error` for each key.

  alias K6Ex.Analytics.Plan
  alias K6Ex.Statistics.{Accumulator, Pool}

  defstruct [:plan, :pool, :extra?, groups: %{}, extras: %{}]

  def new(%Plan{} = plan) do
    moments = Plan.wants?(plan, [:sum, :per_second, :stddev, :stddev_pop])

    %__MODULE__{
      plan: plan,
      pool: Pool.new([mode: plan.mode, moments: moments] ++ plan.pool),
      extra?: plan.boundaries != nil or Plan.wants?(plan, [:last, :rate, :failure_rate])
    }
  end

  @doc "Adds one sample. `position` is `{timestamp, seq}`, which only `:last` needs."
  def add(%__MODULE__{plan: plan} = table, window, group, value, position) do
    with {:ok, table, group} <- admit(table, group),
         key = {window, group},
         :ok <- room(table, key),
         {:ok, pool} <- Pool.add(table.pool, key, value) do
      table = %{table | pool: pool}

      if table.extra?,
        do: {:ok, %{table | extras: extra(table.extras, key, value, position, plan)}},
        else: {:ok, table}
    end
  end

  def window_index(%{window: nil}, _), do: nil
  def window_index(plan, time), do: Integer.floor_div(time - plan.origin, plan.window)

  @doc "Removes finished windows and returns their rows in order."
  def take(table, last) do
    {done, rest} = Map.split_with(table.pool.keys, fn {{window, _}, _} -> window <= last end)
    extras = Map.reject(table.extras, fn {{window, _}, _} -> window <= last end)
    # Exact values that are gone make room for new ones.
    freed = if table.pool.current == :exact, do: Enum.sum_by(done, &elem(&1, 1).count), else: 0
    pool = %{table.pool | keys: rest, retained: table.pool.retained - freed}
    rows = rows(%{table | pool: %{table.pool | keys: done}})
    {rows, %{table | pool: pool, extras: extras}}
  end

  def rows(table) do
    table.pool.keys
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {{window, group} = key, acc} ->
      {window, group, values(table.plan, window, acc, table.extras[key])}
    end)
  end

  def empty(plan, window) do
    acc = Accumulator.new(mode: plan.mode |> mode(), moments: true)
    values(plan, window, acc, nil)
  end

  defp mode(:auto), do: :exact
  defp mode(mode), do: mode

  defp admit(table, group) do
    cond do
      is_map_key(table.groups, group) ->
        {:ok, table, group}

      map_size(table.groups) < table.plan.max_groups ->
        {:ok, put_in(table.groups[group], true), group}

      table.plan.overflow == :other ->
        {:ok, table, :other}

      true ->
        {:limit, :max_groups}
    end
  end

  defp room(table, key) do
    keys = table.pool.keys

    if is_map_key(keys, key) or map_size(keys) < table.plan.max_rows,
      do: :ok,
      else: {:limit, :max_rows}
  end

  defp extra(extras, key, value, position, plan) do
    {nonzero, last, buckets} =
      Map.get_lazy(extras, key, fn -> {0, nil, List.duplicate(0, buckets(plan))} end)

    nonzero = if value == 0, do: nonzero, else: nonzero + 1
    last = if last == nil or position > elem(last, 0), do: {position, value}, else: last
    Map.put(extras, key, {nonzero, last, count_in(buckets, plan.boundaries, value)})
  end

  defp buckets(%{boundaries: nil}), do: 0
  defp buckets(%{boundaries: boundaries}), do: length(boundaries) + 1

  # Buckets are lower <= value < upper, with one below the first and one from the last boundary.
  defp count_in([], nil, _), do: []
  defp count_in([n], [], _), do: [n + 1]
  defp count_in([n | rest], [upper | _], value) when value < upper, do: [n + 1 | rest]
  defp count_in([n | rest], [_ | uppers], value), do: [n | count_in(rest, uppers, value)]

  defp values(plan, window, acc, extra) do
    {nonzero, last, buckets} = extra || {0, nil, List.duplicate(0, buckets(plan))}
    fractions = Plan.quantiles(plan)
    quantiles = fractions |> Enum.zip(Accumulator.quantiles(acc, fractions)) |> Map.new()

    measured = %{
      count: acc.count,
      sum: if(acc.moments? and acc.count > 0, do: Accumulator.sum(acc)),
      min: acc.min,
      max: acc.max,
      mean: acc.mean,
      stddev: if(acc.moments?, do: Accumulator.stddev(acc)),
      stddev_pop: if(acc.moments?, do: Accumulator.stddev_pop(acc)),
      nonzero: nonzero,
      last: last && elem(last, 1),
      quantiles: quantiles,
      buckets: buckets
    }

    render(plan, window, measured)
  end

  @doc "Turns measured numbers into the requested values, the same for every strategy."
  def render(plan, window, m) do
    seconds = Plan.seconds(plan, window)

    values =
      Map.new(plan.aggregates, fn {name, aggregate} ->
        {name,
         case aggregate do
           :count -> m.count
           :samples_per_second -> seconds && m.count / seconds
           :per_second -> seconds && (m.sum || 0.0) / seconds
           :rate -> if(m.count > 0, do: m.nonzero / m.count)
           :failure_rate -> failure_rate(plan, m)
           {:quantile, fraction} -> number(m.quantiles[fraction])
           other -> number(Map.fetch!(m, other))
         end}
      end)

    if plan.boundaries, do: Map.put(values, "buckets", histogram(plan, m)), else: values
  end

  # k6 records failures as 1 in this metric. In other rates, such as checks, 1 is a success.
  defp failure_rate(_, %{count: 0}), do: nil

  defp failure_rate(%{query: %{metric: "http_req_failed"}}, m), do: m.nonzero / m.count
  defp failure_rate(_, m), do: (m.count - m.nonzero) / m.count

  defp number(nil), do: nil
  defp number(value), do: value * 1.0

  defp histogram(plan, m) do
    edges = [nil] ++ plan.boundaries ++ [nil]
    counts = if plan.cumulative, do: Enum.scan(m.buckets, &+/2), else: m.buckets

    [edges, tl(edges), counts]
    |> Enum.zip_with(fn [lower, upper, count] ->
      bucket = %{"lower" => lower, "upper" => upper, "count" => count}

      if plan.normalize,
        do: Map.put(bucket, "share", if(m.count > 0, do: count / m.count)),
        else: bucket
    end)
  end
end
