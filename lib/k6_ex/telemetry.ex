defmodule K6Ex.Telemetry do
  @moduledoc """
  Records what the application did during a load test in the same VM.

  `K6Ex.ExUnit.assert_load/2` does this by itself when it serves the
  application. Elsewhere, pass `telemetry: true` to `K6Ex.run/2`. It listens to
  the `:telemetry` events that Phoenix, LiveView and Ecto already emit, so the
  application needs no changes. For each route and LiveView callback it records

    * the time spent in the application, apart from what k6 measures
    * the Ecto queries, their time, the time spent waiting for a database
      connection, and the tables they read

  and for the VM, the memory, scheduler use and run queue.

  Queries count for the request or callback whose process ran them, including
  tasks started with `Task`. All others are listed as other work. SQL text and
  parameters are never recorded. Everything the VM does during the run is
  measured, so two runs at the same time mix their numbers.

  Recording costs a few microseconds for each request and query. At 500 requests
  per second with 41 queries each, it added about 0.1 ms to the median. Only an
  application near its limit, with many very fast queries, slows down noticeably.
  Pass `telemetry: false` to measure the highest throughput.

  Running Ecto repositories are found automatically. For a repository with a
  dynamic name, pass its event, as in `query_events: [[:my_app, :repo, :query]]`.
  """

  @compile {:no_warn_undefined, [:telemetry, Ecto.Repo]}

  @artifact "application.json"
  @version 1
  @sample_ms 250
  @other "(other work)"
  @max_names 1_000
  # Latency buckets grow by 5%, which bounds the error of a percentile.
  @bucket :math.log(1.05)

  @spans [
    [:phoenix, :router_dispatch],
    [:phoenix, :live_view, :mount],
    [:phoenix, :live_view, :handle_params],
    [:phoenix, :live_view, :handle_event],
    [:phoenix, :live_component, :handle_event]
  ]

  @doc false
  def artifact, do: @artifact

  @doc false
  def start(telemetry, query_events \\ [])
  def start(false, _), do: nil

  def start(true, extra) do
    if Code.ensure_loaded?(:telemetry) and
         match?({:ok, _}, Application.ensure_all_started(:telemetry)) do
      table = :ets.new(__MODULE__, [:public, :set, write_concurrency: true])
      id = {__MODULE__, make_ref()}
      spans = for span <- @spans, step <- [:start, :stop, :exception], do: span ++ [step]
      events = spans ++ [[:phoenix, :channel_handled_in]] ++ Enum.uniq(query_events() ++ extra)
      :ok = :telemetry.attach_many(id, events, &__MODULE__.handle/4, table)
      %{id: id, table: table, sampler: Task.async(fn -> sample(initial_sample()) end)}
    end
  end

  @doc false
  def stop(nil), do: nil

  def stop(collector) do
    :telemetry.detach(collector.id)
    send(collector.sampler.pid, :stop)
    vm = Task.await(collector.sampler)
    report = report(collector.table, vm)
    :ets.delete(collector.table)
    report
  end

  defp query_events do
    if Code.ensure_loaded?(Ecto.Repo) and function_exported?(Ecto.Repo, :all_running, 0) do
      for repo <- Ecto.Repo.all_running(),
          is_atom(repo),
          prefix = repo.config()[:telemetry_prefix],
          uniq: true,
          do: prefix ++ [:query]
    else
      []
    end
  end

  # Handlers run in the application's processes. A handler that raises would be
  # detached, also when the table is gone because the run just ended.
  @doc false
  def handle(event, measurements, metadata, table) do
    record(event, measurements, metadata, table)
  rescue
    _ -> :ok
  end

  defp record([:phoenix, :channel_handled_in], %{duration: duration}, metadata, table) do
    name = "#{inspect(metadata.socket.channel)} #{metadata.event}"
    finish(table, name, duration)
  end

  defp record(event, measurements, metadata, table) do
    case List.last(event) do
      :start -> enter(table, name(event, metadata))
      :query -> query(table, measurements, metadata)
      _ -> leave(table, name(event, metadata), measurements.duration)
    end
  end

  defp name([:phoenix, :router_dispatch, _], %{conn: conn, route: route}),
    do: "#{conn.method} #{route}"

  defp name([:phoenix, :live_component, _, _], metadata),
    do: "#{inspect(metadata.component)} #{metadata.event}"

  defp name([:phoenix, :live_view, :handle_event, _], metadata),
    do: "#{inspect(metadata.socket.view)} #{metadata.event}"

  defp name([:phoenix, :live_view, callback, _], metadata),
    do: "#{inspect(metadata.socket.view)} #{callback}"

  # Mounting a LiveView is part of the request that renders it, so only the
  # outermost operation of a process counts.
  defp enter(table, name), do: :ets.insert_new(table, {{:active, self()}, name})

  defp leave(table, name, duration) do
    case :ets.lookup(table, {:active, self()}) do
      [{key, ^name}] ->
        :ets.delete(table, key)
        finish(table, name, duration)

      _ ->
        :ok
    end
  end

  defp finish(table, name, duration) do
    us = System.convert_time_unit(duration, :native, :microsecond)
    name = bounded(table, name)
    add(table, {:operation, name}, [1, us])
    add(table, {:latency, name, trunc(:math.log(max(us, 1)) / @bucket)}, [1])
  end

  defp query(table, measurements, metadata) do
    callers = [self() | Process.get(:"$callers", [])]

    name =
      Enum.find_value(callers, @other, fn pid ->
        case :ets.lookup(table, {:active, pid}) do
          [{_, name}] -> bounded(table, name)
          [] -> nil
        end
      end)

    us = fn key ->
      System.convert_time_unit(measurements[key] || 0, :native, :microsecond)
    end

    source = if is_binary(metadata[:source]), do: metadata.source, else: "(no table)"
    add(table, {:queries, name}, [1, us.(:total_time), us.(:queue_time)])
    add(table, {:source, name, source}, [1])
  end

  # Event names of a channel come from clients, so their number is limited.
  defp bounded(table, name) do
    known = {:name, :erlang.system_info(:scheduler_id), name}

    cond do
      :ets.member(table, known) ->
        name

      :ets.member(table, {:name, name}) or register(table, name) ->
        :ets.insert(table, {known})
        name

      true ->
        @other
    end
  end

  defp register(table, name) do
    count = :ets.update_counter(table, :names, 0, {:names, 0})

    if count < @max_names do
      if :ets.insert_new(table, {{:name, name}}),
        do: :ets.update_counter(table, :names, 1, {:names, 0})

      true
    else
      false
    end
  end

  # Each scheduler has its own counters. With shared ones, busy schedulers wait
  # for each other and slow down the application that is being measured.
  defp add(table, key, values) do
    key = {:count, :erlang.system_info(:scheduler_id), key}
    updates = Enum.with_index(values, fn value, index -> {index + 2, value} end)
    default = List.to_tuple([key | List.duplicate(0, length(values))])
    :ets.update_counter(table, key, updates, default)
  end

  defp initial_sample do
    :erlang.system_flag(:scheduler_wall_time, true)
    memory = :erlang.memory(:total)

    %{
      schedulers: :erlang.statistics(:scheduler_wall_time),
      memory_start: memory,
      memory_max: memory,
      run_queue_max: 0,
      processes_max: 0
    }
  end

  defp sample(state) do
    state = %{
      state
      | memory_max: max(state.memory_max, :erlang.memory(:total)),
        run_queue_max: max(state.run_queue_max, :erlang.statistics(:run_queue)),
        processes_max: max(state.processes_max, :erlang.system_info(:process_count))
    }

    receive do
      :stop ->
        %{
          "memory_start_bytes" => state.memory_start,
          "memory_max_bytes" => state.memory_max,
          "memory_end_bytes" => :erlang.memory(:total),
          "scheduler_use" =>
            scheduler_use(state.schedulers, :erlang.statistics(:scheduler_wall_time)),
          "run_queue_max" => state.run_queue_max,
          "processes_max" => state.processes_max
        }
    after
      @sample_ms -> sample(state)
    end
  end

  # Only online schedulers can work, the others would lower the average.
  defp scheduler_use(first, last) when is_list(first) and is_list(last) do
    online = :erlang.system_info(:schedulers_online)
    pairs = Enum.zip(Enum.sort(first), Enum.sort(last)) |> Enum.take(online)

    {active, total} =
      Enum.reduce(pairs, {0, 0}, fn {{_, a1, t1}, {_, a2, t2}}, {active, total} ->
        {active + a2 - a1, total + t2 - t1}
      end)

    if total > 0, do: active / total
  end

  defp scheduler_use(_, _), do: nil

  defp totals(table) do
    counts =
      for row <- :ets.tab2list(table),
          [{:count, _scheduler, key} | values] <- [Tuple.to_list(row)],
          do: {key, values}

    counts
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {key, values} -> List.to_tuple([key | Enum.zip_with(values, &Enum.sum/1)]) end)
  end

  defp report(table, vm) do
    rows = totals(table)

    queries =
      for {{:queries, name}, count, us, queue} <- rows, into: %{}, do: {name, {count, us, queue}}

    buckets =
      Enum.group_by(
        for({{:latency, name, bucket}, count} <- rows, do: {name, {bucket, count}}),
        &elem(&1, 0),
        &elem(&1, 1)
      )

    sources =
      Enum.group_by(
        for({{:source, name, source}, count} <- rows, do: {name, {source, count}}),
        &elem(&1, 0),
        &elem(&1, 1)
      )

    finished = for {{:operation, name}, count, us} <- rows, do: {name, count, us}
    seen = MapSet.new(finished, &elem(&1, 0))
    # Work without a measured operation still shows its queries.
    unfinished = for {name, _} <- queries, name not in seen, do: {name, 0, 0}

    operations =
      (finished ++ unfinished)
      |> Enum.map(fn {name, count, us} ->
        {query_count, query_us, queue_us} = Map.get(queries, name, {0, 0, 0})

        %{
          "name" => name,
          "count" => count,
          "mean_ms" => per(us / 1000, count),
          "p95_ms" => percentile(Map.get(buckets, name, []), count, 0.95),
          "queries" => query_count,
          "queries_per_call" => per(query_count, count),
          "query_ms_per_call" => per(query_us / 1000, count),
          "queue_ms_per_call" => per(queue_us / 1000, count),
          "tables" =>
            sources
            |> Map.get(name, [])
            |> Enum.sort_by(fn {source, count} -> {-count, source} end)
            |> Enum.take(10)
            |> Enum.map(fn {source, queries} ->
              %{"name" => source, "queries_per_call" => per(queries, count), "queries" => queries}
            end)
        }
      end)
      |> Enum.sort_by(&{-(&1["mean_ms"] || 0) * &1["count"], &1["name"]})

    %{"version" => @version, "operations" => operations, "vm" => vm}
  end

  defp per(_, 0), do: nil
  defp per(value, count), do: value / count

  defp percentile([], _, _), do: nil

  defp percentile(buckets, count, quantile) do
    wanted = count * quantile

    buckets
    |> Enum.sort()
    |> Enum.reduce_while(0, fn {bucket, items}, seen ->
      if seen + items >= wanted,
        do: {:halt, {:found, :math.exp((bucket + 0.5) * @bucket) / 1000}},
        else: {:cont, seen + items}
    end)
    |> case do
      {:found, ms} -> ms
      _ -> nil
    end
  end
end
