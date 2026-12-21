defmodule K6Ex.TelemetryTest do
  use ExUnit.Case, async: false

  import K6Ex.ExUnit

  alias K6Ex.{Limit, Report, Summary, Telemetry, TestApp}

  # Not async: the numbers cover everything the VM does.

  defp emit(event, metadata, ms \\ 0) do
    duration = System.convert_time_unit(ms, :millisecond, :native)
    :telemetry.execute(event, %{duration: duration}, metadata)
  end

  defp logger?({module, _}), do: module in [Phoenix.Logger, Phoenix.LiveView.Logger]
  defp logger?(_), do: false

  test "keeps the first operation of a process and survives a crash" do
    # The loggers of Phoenix cannot handle the shortened metadata below.
    {:ok, _} = Application.ensure_all_started(:telemetry)
    loggers = for %{id: id} = handler <- :telemetry.list_handlers([]), logger?(id), do: handler
    Enum.each(loggers, &:telemetry.detach(&1.id))

    on_exit(fn ->
      for logger <- loggers,
          do: :telemetry.attach(logger.id, logger.event_name, logger.function, logger.config)
    end)

    collector = Telemetry.start(true)
    conn = %{method: "GET"}
    socket = %{view: My.Live}

    emit([:phoenix, :router_dispatch, :start], %{conn: conn, route: "/a"})
    emit([:phoenix, :live_view, :mount, :start], %{socket: socket})
    emit([:phoenix, :live_view, :mount, :stop], %{socket: socket}, 5)
    emit([:phoenix, :router_dispatch, :stop], %{conn: conn, route: "/a"}, 100)

    emit([:phoenix, :live_view, :handle_event, :start], %{socket: socket, event: "x"})
    emit([:phoenix, :live_view, :handle_event, :exception], %{socket: socket, event: "x"}, 20)

    # Malformed metadata must not detach the handler.
    emit([:phoenix, :router_dispatch, :start], %{})

    assert %{"operations" => [first, second]} = Telemetry.stop(collector)
    assert %{"name" => "GET /a", "count" => 1, "queries_per_call" => +0.0} = first
    assert_in_delta first["mean_ms"], 100, 0.1
    assert_in_delta first["p95_ms"], 100, 5
    assert second["name"] == "My.Live x"
    assert Telemetry.start(false) == nil
  end

  test "counts exactly when many processes report at once" do
    collector = Telemetry.start(true, [[:k6ex, :repo, :query]])
    conn = %{method: "GET"}

    1..50
    |> Enum.map(fn _ ->
      Task.async(fn ->
        for _ <- 1..200 do
          event = [:phoenix, :router_dispatch]
          metadata = %{conn: conn, route: "/busy"}
          Telemetry.handle(event ++ [:start], %{}, metadata, collector.table)
          TestApp.Repo.query("prices")
          Telemetry.handle(event ++ [:stop], %{duration: 1_000}, metadata, collector.table)
        end
      end)
    end)
    |> Task.await_many()

    assert %{"operations" => [operation]} = Telemetry.stop(collector)
    assert %{"name" => "GET /busy", "count" => 10_000, "queries" => 10_000} = operation
    assert [%{"name" => "prices", "queries" => 10_000}] = operation["tables"]
  end

  describe "with k6" do
    @describetag :real_k6
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      unless Process.whereis(TestApp.Endpoint) do
        Application.put_env(:k6ex, TestApp.Endpoint, TestApp.config())
        {:ok, _} = Application.ensure_all_started(:phoenix_live_view)
        start_supervised!({Phoenix.PubSub, name: TestApp.PubSub})
        start_supervised!(TestApp.Endpoint)
      end

      %{options: [server: TestApp.Endpoint, results_dir: dir, timeout: 60_000]}
    end

    test "attributes queries to routes and reports how they changed", %{options: options} do
      runs =
        for n <- [2, 40] do
          K6Ex.new("queries")
          |> K6Ex.iterations(iterations: 5)
          |> K6Ex.get("/api/queries/#{n}", name: "queries")
          |> assert_load([query_events: [[:k6ex, :repo, :query]]] ++ options)
        end

      [{:ok, before}, {:ok, now}] = Enum.map(runs, &Summary.build/1)

      assert [%{"name" => "GET /api/queries/:n", "count" => 5, "queries_per_call" => 3.0}] =
               before["application"]["operations"]

      assert [%{"queries_per_call" => 41.0, "tables" => tables} = operation] =
               now["application"]["operations"]

      assert_in_delta operation["query_ms_per_call"], 82, 0.1
      assert_in_delta operation["queue_ms_per_call"], 20.5, 0.1
      assert [%{"name" => "prices", "queries_per_call" => 40.0}, %{"name" => "products"}] = tables
      assert Summary.text(now) =~ "GET /api/queries/:n reads prices 40.00 times per call"

      [first, second] = runs
      {:ok, report} = Report.build(second, baseline: first)
      assert Report.markdown(report) =~ "GET /api/queries/:n went from 3.00 to 41.00 queries"
    end

    test "finds the highest rate that keeps the thresholds", %{options: options} do
      # Sleeps 60 ms, so two virtual users finish at most 33 iterations each second.
      # A slow machine reaches less, so only the upper bound is certain.
      test = K6Ex.new("limit") |> K6Ex.get("/api/slow", name: "slow")
      parent = self()

      search = [
        start_rate: 8,
        step_duration: "2s",
        max_vus: 2,
        precision: 40,
        on_step: &send(parent, {:rate, &1.rate, &1.passed})
      ]

      {:ok, limit} =
        with_server(TestApp.Endpoint, fn url ->
          Limit.find(test, search ++ [base_url: url] ++ Keyword.delete(options, :server))
        end)

      assert limit.rate in 8..33
      assert limit.failed_rate > limit.rate
      assert limit.failed_rate <= limit.rate * 1.4
      assert limit.reason =~ "could not start on time"
      assert_received {:rate, 8, true}
      assert Limit.text(limit) =~ "Handles about #{limit.rate} iterations/s"
    end
  end

  test "rejects unusable search options" do
    test = K6Ex.new("limit") |> K6Ex.get("/")

    for options <- [[start_rate: 0], [start_rate: 5, max_rate: 1], [vus: 1, duration: "1s"]],
        do: assert({:error, %{kind: :invalid_options}} = Limit.find(test, options))
  end
end
