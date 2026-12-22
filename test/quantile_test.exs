defmodule K6Ex.QuantileTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias K6Ex.{Compare, Error, Manifest, RecordedRun, Report, Statistics, Summary}
  alias K6Ex.Statistics.{Accumulator, Accuracy, Pool, Sketch}

  @fractions [0, 0.5, 0.9, 0.95, 0.99, 0.999, 1]

  defp accumulate(values, opts), do: Enum.reduce(values, Accumulator.new(opts), &add/2)
  defp add(value, acc), do: Accumulator.add(acc, value)

  defp assert_close(values, accuracy \\ 0.01) do
    exact = accumulate(values, mode: :exact)
    sketch = accumulate(values, mode: :approximate, relative_accuracy: accuracy)
    refute sketch.sketch.collapsed

    for {a, b} <-
          Enum.zip(
            Accumulator.quantiles(exact, @fractions),
            Accumulator.quantiles(sketch, @fractions)
          ) do
      assert abs(a - b) <= accuracy * abs(a) * (1 + 1.0e-9) + 1.0e-300, "#{b} for #{a}"
    end

    sketch
  end

  describe "accuracy against exact quantiles" do
    setup do
      :rand.seed(:exsss, {4, 7, 1})
      :ok
    end

    for {name, fun} <- [
          uniform: quote(do: :rand.uniform() * 1_000),
          normal: quote(do: abs(200 + 30 * :rand.normal())),
          log_normal: quote(do: :math.exp(4 + 0.8 * :rand.normal())),
          heavy_tailed: quote(do: :math.pow(1 - :rand.uniform(), -1 / 1.1)),
          identical: 12.5,
          zero: 0,
          mostly_zero: quote(do: if(:rand.uniform() < 0.9, do: 0, else: :rand.uniform())),
          very_small: quote(do: :rand.uniform() * 1.0e-290),
          rare_spikes: quote(do: if(:rand.uniform() < 0.002, do: 30_000.0, else: 10.0))
        ] do
      test "#{name}" do
        values = for _ <- 1..20_000, do: unquote(fun)
        sketch = assert_close(values)
        assert Sketch.size(sketch.sketch) < 2_000

        # The order of the values does not matter.
        for ordered <- [Enum.sort(values), Enum.sort(values, :desc)] do
          assert accumulate(ordered, mode: :approximate).sketch == sketch.sketch
        end
      end
    end

    test "a finer accuracy is kept too" do
      assert_close(for(_ <- 1..5_000, do: :math.exp(5 * :rand.normal())), 0.001)
    end
  end

  property "sketches keep their accuracy for any values of one sign" do
    check all values <- list_of(float(min: 0.0, max: 1.0e12), min_length: 1, max_length: 200) do
      assert_close(values)
      assert_close(Enum.map(values, &(-&1)))
    end
  end

  property "merging any partition equals adding every value" do
    check all values <- list_of(float(min: -1.0e6, max: 1.0e6), min_length: 1),
              sizes <- list_of(integer(1..20), min_length: 1),
              mode <- member_of([:exact, :approximate]) do
      opts = [mode: mode, moments: true]

      parts =
        Stream.unfold({values, Stream.cycle(sizes) |> Enum.take(length(values))}, fn
          {[], _} -> nil
          {rest, [size | sizes]} -> {Enum.take(rest, size), {Enum.drop(rest, size), sizes}}
        end)

      merged =
        parts
        |> Enum.map(&accumulate(&1, opts))
        |> Enum.reduce(Accumulator.new(opts), &Accumulator.merge(&2, &1))

      whole = accumulate(values, opts)
      assert merged.sketch == whole.sketch
      assert Accumulator.quantiles(merged, @fractions) == Accumulator.quantiles(whole, @fractions)
      assert {merged.count, merged.min, merged.max} == {whole.count, whole.min, whole.max}
      scale = values |> Enum.map(&abs/1) |> Enum.max() |> max(1.0e-6)
      assert_in_delta merged.mean, whole.mean, 1.0e-9 * scale
      assert_in_delta Accumulator.sum(merged), Enum.sum(values), 1.0e-9 * scale * length(values)

      if length(values) > 1,
        do: assert_in_delta(Accumulator.stddev(merged), Accumulator.stddev(whole), 1.0e-6 * scale)
    end
  end

  property "automatic mode counts every value once, whatever its limit" do
    check all values <- list_of(float(min: 0.1, max: 1.0e4), min_length: 1),
              limit <- integer(1..40) do
      pool =
        values
        |> Enum.with_index()
        |> Enum.reduce(Pool.new(mode: :auto, max_exact: limit), fn {value, index}, pool ->
          {:ok, pool} = Pool.add(pool, rem(index, 3), value)
          pool
        end)

      expected = if length(values) > limit, do: "approximate", else: "exact"
      assert %{"method" => ^expected, "samples" => samples} = Pool.describe(pool)
      assert samples == length(values)
      total = Pool.total(pool)
      assert total.count == length(values)
      if total.sketch, do: assert(total.sketch == accumulate(values, mode: :approximate).sketch)
    end
  end

  test "bins are bounded, and a sketch that lost its guarantee says so" do
    values = for n <- -300..300, do: :math.pow(10, n)
    sketch = Enum.reduce(values, Sketch.new(max_bins: 100), &Sketch.add(&2, &1))
    assert Sketch.size(sketch) <= 100
    assert sketch.collapsed
    assert sketch.count == 601

    for order <- [Enum.reverse(values), Enum.shuffle(values)] do
      assert Enum.reduce(order, Sketch.new(max_bins: 100), &Sketch.add(&2, &1)) == sketch
    end

    [top] = Sketch.quantiles(sketch, [1])
    assert_in_delta top / 1.0e300, 1.0, 0.011

    pool = Pool.new(mode: :approximate)
    {:ok, pool} = Pool.add(pool, :a, 1)
    pool = put_in(pool.keys[:a].sketch, sketch)
    assert Pool.describe(pool)["accuracy"]["guaranteed"] == false
    assert Accuracy.error(Pool.describe(pool)) == nil
  end

  test "edge values" do
    empty = Accumulator.new(mode: :approximate, moments: true)
    assert Accumulator.quantiles(empty, [0.5]) == [nil]
    assert {Accumulator.min(empty), Accumulator.stddev(empty)} == {nil, nil}
    assert Accumulator.merge(empty, empty).count == 0

    one = Accumulator.add(empty, 5)
    assert Accumulator.quantiles(one, [0, 0.5, 1]) == [5, 5, 5]
    assert {Accumulator.stddev(one), Accumulator.stddev_pop(one)} == {nil, 0.0}

    # The largest and the smallest numbers that samples can hold.
    huge = trunc(1.7976931348623157e308)
    extremes = accumulate([huge, -huge, 5.0e-324], mode: :approximate)
    assert Accumulator.quantiles(extremes, [0, 0.5, 1]) == [-huge, 0.0, huge]

    for bad <- [nil, "1", :nan], do: assert_raise(ArgumentError, fn -> add(bad, one) end)

    assert_raise ArgumentError, fn ->
      Sketch.merge(Sketch.new(), Sketch.new(relative_accuracy: 0.05))
    end
  end

  test "the budget of all sketches together is enforced" do
    result =
      Enum.reduce_while(1..200_000, Pool.new(mode: :approximate, max_bins: 5_000), fn n, pool ->
        case Pool.add(pool, rem(n, 20_000), n) do
          {:ok, pool} -> {:cont, pool}
          limit -> {:halt, limit}
        end
      end)

    assert result == {:limit, :max_sketch_bins}
  end

  describe "public reports" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      durations = for n <- 1..400, do: n / 1
      %{run: RecordedRun.create(dir, [{"home", durations, 0}])}
    end

    test "statistics say how quantiles were calculated", %{run: run} do
      stats = &Statistics.calculate(run, "http_req_duration", &1)
      assert {:ok, %{"quantiles" => %{"method" => "exact", "samples" => 400}}} = stats.([])

      # Exact mode never estimates.
      assert {:error, %Error{kind: :analysis_limit, message: message}} =
               stats.(max_exact_samples: 399)

      assert message =~ "quantile_mode: :auto"

      for opts <- [[quantile_mode: :approximate], [quantile_mode: :auto, max_exact_samples: 100]] do
        assert {:ok, report} = stats.(opts)

        assert %{"method" => "approximate", "accuracy" => %{"relative_error" => 0.01}} =
                 report["quantiles"]

        assert_in_delta report["statistics"]["quantiles"]["0.95"], 380.05, 3.9
        assert report["statistics"]["count"] == 400
        assert_in_delta report["statistics"]["mean"], 200.5, 1.0e-9
      end

      assert {:ok, %{"quantiles" => %{"method" => "exact"}}} = stats.(quantile_mode: :auto)

      assert {:ok, %{"quantiles" => %{"method" => "none"}, "statistics" => %{"quantiles" => q}}} =
               stats.(quantile_mode: :none, max_exact_samples: 1)

      assert q == %{}

      for bad <- [
            [quantile_mode: :fast],
            [relative_accuracy: 0],
            [relative_accuracy: 0.9],
            [max_sketch_bins: 0]
          ],
          do: assert({:error, %Error{kind: :invalid_options}} = stats.(bad))
    end

    test "a policy accounts for the accuracy of both sides", %{run: run, tmp_dir: dir} do
      # The p95 of the candidate is 10% higher.
      next = RecordedRun.create(dir, [{"home", for(n <- 1..400, do: n * 1.1), 0}])

      policy = fn max, opts ->
        anchor = 1_767_225_600_000_000_000

        {:ok, report} =
          Compare.compare(
            run,
            next,
            [
              metric: "http_req_duration",
              window: {0, 1_000},
              baseline_anchor_ns: anchor,
              candidate_anchor_ns: anchor,
              policy: %{max_regression_percent: max, direction: :lower, min_samples: 10}
            ] ++ opts
          )

        report["policy"]
      end

      assert %{"status" => "failed", "regression_range_percent" => nil} = policy.(9.5, [])
      assert %{"status" => "passed"} = policy.(10.5, [])

      approximate = [quantile_mode: :approximate]
      assert %{"status" => "failed"} = policy.(5, approximate)
      assert %{"status" => "passed"} = policy.(15, approximate)

      for max <- [9.5, 10.5] do
        assert %{"status" => "insufficient", "regression_range_percent" => [low, high]} =
                 policy.(max, approximate)

        assert low < 10 and high > 10
      end

      # A finer accuracy decides it.
      assert %{"status" => "failed"} = policy.(9.5, [relative_accuracy: 0.0005] ++ approximate)

      # The mean does not depend on the method.
      assert %{"status" => "failed"} = policy.(9.9, [statistic: "mean"] ++ approximate)
    end

    test "reports treat different methods explicitly", %{run: run, tmp_dir: dir} do
      saved = fn factor, method ->
        run = RecordedRun.create(dir, [{"home", for(n <- 1..400, do: n * factor), 0}])
        path = Path.join(run.path, "analysis.json")
        {:ok, analysis} = Manifest.read_json(path, 1_000_000)
        :ok = Manifest.write_json(path, put_in(analysis, ["quantiles", "http"], method))
        run
      end

      method = Pool.describe(:approximate, 400, 0.01, false)

      gate = fn run, base, max, opts ->
        opts = [baseline: base, max_regression_percent: max] ++ opts
        {:ok, report} = Report.build(run, opts)
        report
      end

      slower = saved.(1.1, method)
      assert gate.(slower, run, 5, [])["gate"]["status"] == "failed"
      assert gate.(slower, run, 15, [])["gate"]["status"] == "passed"

      assert %{"gate" => %{"status" => "insufficient", "reasons" => [reason | _]}} =
               report = gate.(slower, run, 10.2, [])

      assert reason =~ "too close to the limit"
      assert Report.markdown(report) =~ "HTTP quantiles are approximate, within 1.00%"

      assert %{"status" => "different", "blocks_policy" => false} =
               Enum.find(
                 report["comparison"]["differences"],
                 &(&1["dimension"] == "quantile_method")
               )

      strict = [require_same_quantiles: true]
      assert gate.(slower, run, 15, strict)["gate"]["status"] == "incompatible"
      assert gate.(slower, slower, 15, strict)["gate"]["status"] == "passed"

      # Without a known accuracy nothing can be concluded.
      unknown = saved.(1.0, Pool.describe(:approximate, 400, 0.01, true))
      assert gate.(unknown, run, 50, [])["gate"]["status"] == "incompatible"
    end

    test "summaries saved without approximate quantiles are completed", %{run: run} do
      path = Path.join(run.path, "analysis.json")
      {:ok, analysis} = Manifest.read_json(path, 1_000_000)

      old =
        analysis
        |> Map.delete("quantiles")
        |> put_in(["limits", "http_exact"], false)
        |> Map.put("latency_ms", nil)

      :ok = Manifest.write_json(path, old)
      assert {:ok, %{"latency_ms" => %{"p95" => p95}}} = Summary.build(run)
      assert p95 > 0

      # Without samples the saved summary is all there is.
      File.rm!(Path.join(run.path, "samples.ndjson.gz"))
      assert {:ok, %{"latency_ms" => nil} = summary} = Summary.build(run)
      assert summary["quantiles"]["http"] == %{"method" => "none", "samples" => 400}
      assert Summary.text(summary) =~ "HTTP quantile limit exceeded"
    end
  end
end
