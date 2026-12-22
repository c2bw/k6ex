defmodule K6Ex.Analytics.Execution do
  @moduledoc false
  # Runs a plan with one of three strategies, which give the same rows:
  #
  #   * native - Vortex computes the aggregates
  #   * columns - Vortex decodes columns, and Elixir aggregates them
  #   * rows - Elixir reads samples, from JSON or Vortex

  alias K6Ex.{Error, Manifest, ReadError, Results, Validator}
  alias K6Ex.Analytics.{Plan, Table}
  alias K6Ex.Statistics.Pool
  alias K6Ex.Storage.Vortex, as: Columnar

  # Memory for native groups, and for each exact value they may keep.
  @native_bytes 268_435_456

  @doc "Returns the rows, the quantile method and the strategy that was used."
  def collect(plan) do
    with {:ok, result} <- run(plan),
         {:ok, rows} <- complete(result.rows, plan),
         do: {:ok, %{result | rows: rows}}
  rescue
    ArithmeticError ->
      fail(plan, :analysis_overflow, "Values exceed the numeric range")

    error in ReadError ->
      fail(plan, :invalid_output, "Could not read samples: " <> Exception.message(error), error)
  end

  defp run(%{strategy: :native} = plan) do
    case native(plan) do
      {:fallback, strategy} -> run(%{plan | strategy: strategy})
      result -> result
    end
  end

  defp run(%{strategy: :columns} = plan) do
    result =
      plan
      |> events()
      |> Enum.reduce_while(Table.new(plan), fn batch, table -> add_batch(batch, table) end)
      |> finish(plan)

    # Null in a tag column can stand for a missing tag, null or another type.
    with {:ok, _} <- result do
      if ambiguous?(plan, result), do: run(%{plan | strategy: :rows}), else: result
    end
  end

  defp run(%{strategy: :rows} = plan) do
    plan
    |> events()
    |> Enum.reduce_while(Table.new(plan), fn batch, table -> add_batch(batch, table) end)
    |> finish(plan)
  end

  defp add_batch(batch, table) do
    Enum.reduce_while(batch, {:cont, table}, fn {window, group, value, position}, {_, table} ->
      case Table.add(table, window, group, value, position) do
        {:ok, table} -> {:cont, {:cont, table}}
        limit -> {:halt, {:halt, limit}}
      end
    end)
  end

  defp finish({:limit, limit}, plan), do: limit(plan, limit)

  defp finish(table, plan) do
    {:ok,
     %{rows: Table.rows(table), quantiles: Pool.describe(table.pool), strategy: plan.strategy}}
  end

  @doc "Streams rows as their windows close. Raises when a sample arrives too late."
  def stream(plan) do
    lateness = if plan.max_lateness == 0, do: 0, else: Validator.duration_ns(plan.max_lateness)

    plan
    |> events()
    |> Stream.transform(
      fn -> {Table.new(plan), nil, nil} end,
      &advance(&1, &2, plan, lateness),
      fn {table, _, _} ->
        {rows, table} = Table.take(table, :infinity)
        {rows(rows, table), {table, nil, nil}}
      end,
      fn _ -> :ok end
    )
  end

  # `latest` is the newest timestamp and `closed` the last window that was given out.
  defp advance(batch, {table, latest, closed}, plan, lateness) do
    {rows, state} =
      Enum.reduce(batch, {[], {table, latest, closed}}, fn {window, group, value, {time, _} = at},
                                                           {out, {table, latest, closed}} ->
        if closed != nil and window <= closed, do: raise(late(plan, latest - time))

        table =
          case Table.add(table, window, group, value, at) do
            {:ok, table} -> table
            {:limit, limit} -> raise elem(limit(plan, limit), 1)
          end

        latest = if latest, do: max(latest, time), else: time
        done = Table.window_index(plan, latest - lateness) - 1

        if closed == nil or done > closed do
          {finished, next} = Table.take(table, done)
          {[rows(finished, table) | out], {next, latest, done}}
        else
          {out, {table, latest, closed}}
        end
      end)

    {rows |> Enum.reverse() |> Enum.concat(), state}
  end

  defp rows(rows, table) do
    method = Pool.describe(table.pool)["method"]
    Enum.map(rows, &Tuple.insert_at(&1, 3, method))
  end

  defp late(plan, by) do
    %Error{
      kind: :late_sample,
      run: plan.run,
      message:
        "A sample arrived #{Float.round(by / 1.0e9, 3)}s after newer ones, and its window was " <>
          "already given out. Raise :max_lateness, or stream without it"
    }
  end

  # Batches of `{window, group, value, {timestamp, seq}}`.
  defp events(%{strategy: :rows} = plan) do
    opts = [
      metric: plan.query.metric,
      tags: plan.query.tags,
      value: plan.query.value,
      from_ns: plan.query.from_ns,
      until_ns: plan.query.until_ns,
      fields: Plan.fields(plan)
    ]

    plan.run
    |> Results.scan(opts, plan.max_lateness == nil)
    |> Stream.map(fn sample ->
      time = sample[:timestamp_ns]

      group =
        Enum.map(plan.group_by, fn
          :metric -> {:ok, sample.metric}
          {:tag, name} -> if sample.tags, do: Map.fetch(sample.tags, name), else: :error
        end)

      [{Table.window_index(plan, time), group, sample[:value] || 0, {time, sample[:seq]}}]
    end)
  end

  defp events(%{strategy: :columns} = plan) do
    if Columnar.empty?(plan.query) do
      []
    else
      names =
        Enum.flat_map(Plan.fields(plan), fn
          :tags -> Plan.tags(plan)
          field -> [Atom.to_string(field)]
        end)

      plan |> path!() |> Columnar.columns(plan.query, names) |> Stream.map(&batch(&1, plan))
    end
  end

  # Without keys there is nothing to zip.
  defp batch({_, %{"value" => values} = columns}, %{window: nil, group_by: []})
       when map_size(columns) == 1,
       do: Enum.map(values, &{nil, [], &1, {nil, nil}})

  defp batch({length, columns}, plan) do
    blank = List.duplicate(nil, length)
    times = columns["timestamp_ns"] || blank

    groups =
      if plan.group_by == [] do
        List.duplicate([], length)
      else
        plan.group_by
        |> Enum.map(fn
          :metric -> columns["metric"]
          {:tag, name} -> columns[name]
        end)
        |> Enum.zip_with(fn keys ->
          Enum.map(keys, &if(is_nil(&1), do: :error, else: {:ok, &1}))
        end)
      end

    values = columns["value"] || List.duplicate(0, length)

    Enum.zip_with([times, groups, values, columns["seq"] || blank], fn [time, group, value, seq] ->
      {Table.window_index(plan, time), group, value, {time, seq}}
    end)
  end

  defp native(plan) do
    if Columnar.empty?(plan.query) do
      {:ok, %{rows: [], quantiles: Pool.describe(Pool.new(mode: plan.mode)), strategy: :native}}
    else
      path = path!(plan)

      # Exact quantiles keep every value, so their number decides.
      with {:ok, count} <- exact_count(plan, path) do
        cond do
          count == nil or count <= plan.max_exact -> native(plan, path)
          plan.mode == :auto -> {:fallback, :columns}
          true -> limit(plan, :max_exact_samples)
        end
      else
        {:error, error} -> native_error(plan, error)
      end
    end
  end

  defp exact_count(%{mode: mode} = plan, path) when mode in [:exact, :auto],
    do: Columnar.count(path, plan.query, plan.timeout)

  defp exact_count(_, _), do: {:ok, nil}

  defp native(plan, path) do
    needed = needed(plan)

    spec = %{
      base: plan.base,
      window: plan.window,
      tags: Plan.tags(plan),
      metric?: Plan.metric?(plan),
      aggregates: needed
    }

    # One more row than allowed tells a full result from one that is too large.
    max_rows = if plan.window, do: plan.max_rows, else: min(plan.max_groups, plan.max_rows)
    limits = %{max_rows: max_rows, max_bytes: @native_bytes + 64 * plan.max_exact}

    case Columnar.aggregate(path, plan.query, spec, limits, plan.timeout) do
      {:ok, rows} ->
        rows = rows |> Enum.map(&native_row(&1, plan, needed)) |> Enum.reject(&is_nil/1)

        cond do
          Enum.any?(rows, &(&1 == :overflow)) -> {:fallback, :columns}
          too_many_groups?(rows, plan) -> limit(plan, :max_groups)
          true -> native_result(rows, plan)
        end

      {:error, %{code: :resource_limit}} ->
        limit(plan, if(max_rows == plan.max_groups, do: :max_groups, else: :max_rows))

      {:error, error} ->
        native_error(plan, error)
    end
  end

  defp native_result(rows, plan) do
    total = Enum.sum_by(rows, &elem(&1, 2).count)

    rendered =
      rows
      |> Enum.sort_by(fn {window, group, _} -> {window, group} end)
      |> Enum.map(fn {window, group, m} -> {window, group, Table.render(plan, window, m)} end)

    method = if plan.mode == :none, do: :none, else: :exact

    result =
      {:ok,
       %{
         rows: rendered,
         quantiles: Pool.describe(method, total, nil, false),
         strategy: :native
       }}

    if ambiguous?(plan, result), do: {:fallback, :rows}, else: result
  end

  defp too_many_groups?(rows, plan),
    do: rows |> Enum.uniq_by(&elem(&1, 1)) |> length() > plan.max_groups

  # The numbers to ask for. Always the count, which also tells whether there are samples.
  defp needed(plan) do
    [:count] ++
      for(
        {from, to} <- [
          {[:sum, :per_second], {:sum, nil}},
          {[:min], {:min, nil}},
          {[:max], {:max, nil}},
          {[:mean], {:mean, nil}},
          {[:stddev, :stddev_pop], {:stddev, nil}},
          {[:rate, :failure_rate], :nonzero}
        ],
        Plan.wants?(plan, from),
        do: to
      ) ++
      Enum.map(Enum.uniq(Plan.quantiles(plan)), &{:quantile, &1}) ++
      if plan.boundaries do
        ([nil] ++ plan.boundaries ++ [nil])
        |> Enum.chunk_every(2, 1, :discard)
        |> Enum.map(fn [low, high] -> {:between, low, high} end)
      else
        []
      end
  end

  defp native_row(row, plan, needed) do
    {window, row} = if plan.window, do: {hd(row), tl(row)}, else: {nil, row}
    {keys, numbers} = Enum.split(row, length(plan.group_by))
    found = Enum.zip(needed, numbers)

    cond do
      # An aggregate over nothing is a row in Vortex, and none here.
      numbers |> hd() == 0 ->
        nil

      Enum.any?(numbers, &(not (is_number(&1) or is_nil(&1)))) ->
        :overflow

      true ->
        # Tags are ordered after the metric in the native result.
        order = if(Plan.metric?(plan), do: [:metric], else: []) ++ (plan.group_by -- [:metric])
        by_key = order |> Enum.zip(keys) |> Map.new()

        group =
          Enum.map(plan.group_by, fn key ->
            if is_nil(by_key[key]), do: :error, else: {:ok, by_key[key]}
          end)

        shift = if plan.window, do: div(plan.base - plan.origin, plan.window)
        {window && window + shift, group, measured(found)}
    end
  end

  defp measured(found) do
    numbers = Map.new(found)
    count = numbers[:count]
    stddev = numbers[{:stddev, nil}]

    %{
      count: count,
      sum: numbers[{:sum, nil}],
      min: numbers[{:min, nil}],
      max: numbers[{:max, nil}],
      mean: numbers[{:mean, nil}],
      stddev: stddev,
      stddev_pop:
        if(count == 1, do: 0.0, else: stddev && stddev * :math.sqrt((count - 1) / count)),
      nonzero: numbers[:nonzero],
      last: nil,
      quantiles: for({{:quantile, fraction}, value} <- found, into: %{}, do: {fraction, value}),
      buckets: for({{:between, _, _}, value} <- found, do: value)
    }
  end

  defp ambiguous?(plan, {:ok, %{rows: rows}}) do
    plan.group_by
    |> Enum.with_index()
    |> Enum.any?(fn
      {:metric, _} ->
        false

      {{:tag, tag}, index} ->
        Enum.any?(rows, fn {_, group, _} -> is_list(group) and Enum.at(group, index) == :error end) and
          hidden?(plan, tag)
    end)
  end

  defp hidden?(plan, tag) do
    case Columnar.hidden_tags(path!(plan), plan.query, tag, plan.timeout) do
      {:ok, 0} -> false
      _ -> true
    end
  end

  # Adds the windows between the first and the last that have no samples.
  defp complete(rows, %{fill: true, window: size} = plan) when size != nil and rows != [] do
    {first, last} = Plan.covered(plan)
    range = Table.window_index(plan, first)..Table.window_index(plan, last)//1
    present = Map.new(rows, fn {window, group, values} -> {{window, group}, values} end)
    groups = rows |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Enum.sort()

    if Range.size(range) * length(groups) > plan.max_rows do
      limit(plan, :max_rows)
    else
      {:ok,
       for window <- range, group <- groups do
         {window, group, present[{window, group}] || Table.empty(plan, window)}
       end}
    end
  end

  # A query for one row always has it.
  defp complete([], %{window: nil, group_by: []} = plan),
    do: {:ok, [{nil, [], Table.empty(plan, nil)}]}

  defp complete(rows, _), do: {:ok, rows}

  defp path!(plan) do
    with name when is_binary(name) <- plan.run.manifest["artifacts"]["samples"],
         {:ok, path} <- Manifest.artifact_path(plan.run.path, name) do
      path
    else
      {:error, reason} -> raise ReadError, source: plan.run.path, reason: reason
      nil -> raise ReadError, source: plan.run.path, reason: :artifact_unavailable
    end
  end

  defp native_error(plan, %{code: :timeout}),
    do: fail(plan, :timeout, "The query took longer than :timeout, #{plan.timeout} ms")

  defp native_error(plan, error),
    do: fail(plan, :invalid_output, "Could not read samples: " <> Exception.message(error), error)

  defp limit(plan, limit) do
    message =
      case limit do
        :max_groups ->
          "More than #{plan.max_groups} groups. Raise :max_groups, filter first, or use overflow: :other"

        :max_rows ->
          "More than #{plan.max_rows} rows. Raise :max_rows, or use longer windows"

        :max_exact_samples ->
          "More than #{plan.max_exact} samples for exact quantiles. Raise :max_exact_samples, or " <>
            "use quantile_mode: :auto"

        :max_sketch_bins ->
          "Approximate quantiles of all rows exceed :max_sketch_bins. Use fewer groups or windows"
      end

    fail(plan, :analysis_limit, message, limit)
  end

  defp fail(plan, kind, message, cause \\ nil) do
    {:error,
     %Error{kind: kind, message: message, run: plan.run, causes: if(cause, do: [cause], else: [])}}
  end
end
