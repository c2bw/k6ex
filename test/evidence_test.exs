defmodule K6Ex.EvidenceTest do
  use ExUnit.Case, async: true
  alias K6Ex.{Summary, Report, RecordedRun}
  @moduletag :tmp_dir

  test "incomplete observations never imply zero failures" do
    for n <- 1..40, observed <- [0, n - 1, n, n + 1] do
      totals =
        for metric <-
              List.duplicate("http_req_duration", n) ++
                List.duplicate("http_req_failed", observed),
            reduce: Summary.initial() do
          t -> Summary.add(%{metric: metric, tags: %{}, value: 0}, t)
        end

      summary = Summary.analyze(totals)

      for row <- [summary["requests"] | summary["endpoints"]] do
        assert row["failure_samples"] == observed
        assert row["failed_rate"] == if(n == observed, do: 0.0, else: nil)
      end
    end
  end

  test "HTTP and socket budgets turn into sketches after the cap, independently" do
    initial = Summary.initial()
    small = %{initial | sockets: %{initial.sockets | max_exact: 100}}

    totals =
      for n <- 1..1_000,
          metric <- ["channel_push_duration", "http_req_duration"],
          reduce: small do
        t -> Summary.add(%{metric: metric, tags: %{"name" => "a"}, value: n}, t)
      end

    assert totals.sockets.retained == 0
    assert %{values: [], count: 1_000} = totals.sockets.keys["a (unnamed)"]
    summary = Summary.analyze(totals)
    assert %{"http_exact" => true, "socket_exact" => false} = summary["limits"]
    assert [%{"count" => 1_000, "latency_ms" => socket}] = summary["live_view"]
    assert_in_delta socket["p95"], 950.05, 9.6
    assert socket["max"] == 1_000
    assert_in_delta summary["latency_ms"]["p95"], 950.05, 1.0e-9

    assert %{
             "http" => %{"method" => "exact", "samples" => 1_000},
             "socket" => %{
               "method" => "approximate",
               "algorithm" => "ddsketch",
               "samples" => 1_000,
               "accuracy" => %{"relative_error" => 0.01, "guaranteed" => true}
             }
           } = summary["quantiles"]
  end

  test "policy detects disappearing endpoints and absent hashes", %{tmp_dir: root} do
    home = {"home", List.duplicate(10, 40), 0}
    base = RecordedRun.create(root, [home, {"cart", List.duplicate(10, 40), 0}])
    run = RecordedRun.create(root, [home])

    for {b, opts} <- [{base, []}, {run, [require_same_workload: true]}] do
      assert {:ok, %{"gate" => %{"status" => "incompatible"}}} =
               Report.build(run, [baseline: b, max_regression_percent: 5] ++ opts)
    end
  end

  test "permutations preserve summaries and quantiles are monotonic" do
    :rand.seed(:exsss, {47, 21, 15})

    for n <- 1..120 do
      points =
        for i <- 1..n,
            {metric, value} <- [
              {"http_req_duration", :rand.uniform(1000)},
              {"http_req_failed", rem(i, 2)}
            ] do
          %{metric: metric, tags: %{"name" => to_string(rem(i, 5))}, value: value}
        end

      build = fn samples ->
        Enum.reduce(samples, Summary.initial(), &Summary.add/2) |> Summary.analyze()
      end

      summary = build.(points)
      assert build.(Enum.shuffle(points)) == summary
      assert summary["requests"]["failed_rate"] == div(n + 1, 2) / n
      quantiles = Enum.map(~w(p50 p95 p99 max), &summary["latency_ms"][&1])
      assert quantiles == Enum.sort(quantiles)
    end
  end

  test "insufficient observations and zero baselines cannot pass a policy", %{tmp_dir: root} do
    home = {"home", List.duplicate(10, 40), 0}
    cart = {"cart", List.duplicate(15, 40), 0}
    base = RecordedRun.create(root, [home, cart])
    sparse = RecordedRun.create(root, [home, {"cart", [15], 0}])
    zero = RecordedRun.create(root, [{"home", List.duplicate(0, 40), 0}])

    for {first, last} <- [{base, sparse}, {zero, zero}] do
      assert {:ok, %{"gate" => %{"status" => "insufficient"}}} =
               Report.build(last, baseline: first, max_regression_percent: 5)
    end

    assert {:error, %K6Ex.Error{kind: :invalid_options}} =
             Report.build(base, max_regression_percent: 5)
  end

  test "duration-only input stays unknown through import and gating", %{tmp_dir: root} do
    base = RecordedRun.create(root, [{"home", List.duplicate(10, 40), 0}])
    [file] = Path.wildcard(Path.join(root, "source*.ndjson"))
    rows = File.stream!(file) |> Enum.reject(&String.contains?(&1, "http_req_failed"))
    File.write!(file, rows)
    {:ok, run} = K6Ex.Results.import(file, results_dir: root)

    attrs =
      Map.take(
        base.manifest,
        ~w(engine_status threshold_verdict target_alias k6_version declared_workload)
      )

    {:ok, run} = K6Ex.Manifest.update(run, attrs)
    assert {:ok, summary} = Summary.build(run)
    assert Summary.text(summary) =~ "failure rate unknown"

    assert {:ok, %{"gate" => %{"status" => "insufficient"}}} =
             Report.build(run, baseline: base, max_regression_percent: 5)
  end
end
