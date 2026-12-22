defmodule K6Ex.AnalyticsTest do
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias K6Ex.{Analytics, Error, ReadError, Results}

  @moduletag :tmp_dir
  @epoch 1_767_225_600_000_000_000
  @vortex System.get_env("K6EX_SKIP_VORTEX") != "1"
  @storages if @vortex, do: [:json, :vortex], else: [:json]

  @types %{
    "t" => {"trend", "time"},
    "c" => {"counter", "data"},
    "g" => {"gauge", "default"},
    "r" => {"rate", "default"},
    "http_req_failed" => {"rate", "default"}
  }

  # Points are `{metric, nanoseconds after the epoch, value, tags}`.
  defp record(root, points, storage \\ :json) do
    path = Path.join(root, "in-#{System.unique_integer([:positive])}.ndjson")

    declarations =
      for {name, {type, contains}} <- @types,
          do: %{type: "Metric", metric: name, data: %{type: type, contains: contains}}

    points =
      for {metric, time, value, tags} <- points do
        time = (@epoch + time) |> DateTime.from_unix!(:nanosecond) |> DateTime.to_naive()
        # DateTime has microseconds, so times here are whole microseconds.
        data = %{time: NaiveDateTime.to_iso8601(time) <> "Z", value: value}
        data = if tags == :absent, do: data, else: Map.put(data, :tags, tags)
        %{type: "Point", metric: metric, data: data}
      end

    File.write!(path, Enum.map(declarations ++ points, &[JSON.encode!(&1), ?\n]))
    {:ok, run} = Results.import(path, storage: storage, results_dir: Path.join(root, "runs"))
    run
  end

  defp ms(n), do: n * 1_000_000

  defp rows(query) do
    assert {:ok, result} = Analytics.collect(query)
    result["rows"]
  end

  defp close?(a, b) when is_number(a) and is_number(b),
    do: abs(a - b) <= 1.0e-9 * max(1.0, max(abs(a), abs(b)))

  defp close?(a, b) when is_map(a) and is_map(b),
    do:
      Enum.sort(Map.keys(a)) == Enum.sort(Map.keys(b)) and
        Enum.all?(a, fn {k, v} -> close?(v, b[k]) end)

  defp close?(a, b) when is_list(a) and is_list(b),
    do: length(a) == length(b) and Enum.all?(Enum.zip(a, b), fn {x, y} -> close?(x, y) end)

  defp close?(a, b), do: a === b

  describe "every strategy on every storage" do
    # Straight from the definitions, sharing no code with the library.
    defp oracle(points, filter, window, tag) do
      points
      |> Enum.with_index()
      |> Enum.filter(fn {{metric, time, value, tags}, _} ->
        metric == "t" and filter.(time, value, tags)
      end)
      |> Enum.group_by(fn {{_, time, _, tags}, _} ->
        first = points |> Enum.map(&elem(&1, 1)) |> Enum.min()

        {window && div(time - first, window),
         if(tag, do: if(is_map(tags), do: Map.fetch(tags, tag), else: :error))}
      end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {{index, group}, found} ->
        values = Enum.map(found, fn {{_, _, value, _}, _} -> value end)
        n = length(values)
        mean = Enum.sum(values) / n
        squares = values |> Enum.map(&((&1 - mean) * (&1 - mean))) |> Enum.sum()
        sorted = Enum.sort(values)
        rank = (n - 1) * 0.95
        {low, high} = {Enum.at(sorted, floor(rank)), Enum.at(sorted, ceil(rank))}

        %{
          window: index,
          group: group,
          values: %{
            "count" => n,
            "sum" => Enum.sum(values),
            "min" => Enum.min(values),
            "max" => Enum.max(values),
            "mean" => mean,
            "stddev" => if(n > 1, do: :math.sqrt(squares / (n - 1))),
            "stddev_pop" => :math.sqrt(squares / n),
            "p95" => low + (high - low) * (rank - floor(rank)),
            "buckets" => [
              Enum.count(values, &(&1 < 10)),
              Enum.count(values, &(&1 >= 10 and &1 < 50.5)),
              Enum.count(values, &(&1 >= 50.5))
            ]
          }
        }
      end)
    end

    property "equals the definition", %{tmp_dir: root} do
      point =
        gen all metric <- member_of(["t", "t", "t", "c"]),
                time <- integer(0..5_000),
                value <- one_of([integer(0..100), float(min: 0.0, max: 100.0)]),
                name <- member_of(["a", "b", "λ \"quoted\"", "", nil, 7, :absent]),
                other <- member_of(["x", "y", :absent]) do
          tags =
            for {key, v} <- [{"name", name}, {"custom", other}],
                v != :absent,
                into: %{},
                do: {key, v}

          {metric, ms(time), value, tags}
        end

      check all points <- list_of(point, min_length: 1, max_length: 60),
                window <- member_of([nil, 250, 1_000]),
                tag <- member_of([nil, "name", "custom"]),
                filter <- member_of([:none, :tag, :custom, :value, :time]),
                max_runs: 40 do
        for storage <- @storages do
          run = record(root, points, storage)
          first = points |> Enum.map(&elem(&1, 1)) |> Enum.min()

          query =
            run
            |> Analytics.metric("t")
            |> Analytics.aggregate([:count, :sum, :min, :max, :mean, :stddev, :stddev_pop, :p95])

          query = if window, do: Analytics.window(query, "#{window}ms"), else: query
          query = if tag, do: Analytics.group_by(query, tag), else: query

          {query, keep} =
            case filter do
              :none ->
                {query, fn _, _, _ -> true end}

              :tag ->
                {Analytics.where(query, name: "a"), fn _, _, t -> t["name"] == "a" end}

              :custom ->
                {Analytics.where(query, custom: "x"), fn _, _, t -> t["custom"] == "x" end}

              :value ->
                {query |> Analytics.where_value(:>, 20) |> Analytics.where_value(:<=, 80.5),
                 fn _, v, _ -> v > 20 and v <= 80.5 end}

              :time ->
                {Analytics.between(query, @epoch + ms(1_000), @epoch + ms(3_000)),
                 fn t, _, _ -> t >= ms(1_000) and t < ms(3_000) end}
            end

          expected = oracle(points, keep, window && ms(window), tag)
          {:ok, %{"strategy" => best}} = Analytics.explain(query)
          order = ~w(native columns rows)

          for strategy <- Enum.drop_while(order, &(&1 != best)) do
            {:ok, result} =
              query
              |> Analytics.options(strategy: String.to_existing_atom(strategy))
              |> Analytics.histogram(boundaries: [10, 50.5])

            found =
              for row <- result["rows"], row["values"]["count"] > 0 do
                %{
                  window: window && div(row["window"]["start_ns"] - @epoch - first, ms(window)),
                  group: tag && Map.fetch(row["group"], tag),
                  values:
                    Map.update!(row["values"], "buckets", fn b -> Enum.map(b, & &1["count"]) end)
                }
              end

            assert close?(Enum.map(found, & &1.values), Enum.map(expected, & &1.values)),
                   "#{storage} #{strategy}: #{inspect(found)}\n#{inspect(expected)}"

            assert Enum.map(found, &{&1.window, &1.group}) ==
                     Enum.map(expected, &{&1.window, &1.group})
          end
        end
      end
    end

    test "metric types keep their meaning", %{tmp_dir: root} do
      points = [
        {"c", 0, 3, %{"name" => "a"}},
        {"c", ms(500), 5, %{"name" => "b"}},
        {"g", ms(100), 7, nil},
        {"g", ms(900), 4, nil},
        {"g", ms(900), 9, :absent},
        {"g", ms(200), 1, nil},
        {"r", 0, 1, nil},
        {"r", 0, 1, nil},
        {"r", 0, 0, nil},
        {"r", 0, 0.0, nil},
        {"r", ms(1), 1, nil},
        {"http_req_failed", 0, 1, nil},
        {"http_req_failed", 0, 0, nil},
        {"http_req_failed", 0, 0, nil},
        {"http_req_failed", ms(1_000), 0, nil}
      ]

      for storage <- @storages do
        run = record(root, points, storage)
        one = fn query -> query |> rows() |> hd() |> Map.fetch!("values") end

        # The run lasts one second.
        assert %{
                 "count" => 2,
                 "sum" => 8.0,
                 "per_second" => rate,
                 "samples_per_second" => samples
               } =
                 run
                 |> Analytics.metric("c")
                 |> Analytics.aggregate([:count, :sum, :per_second, :samples_per_second])
                 |> one.()

        assert_in_delta rate, 8.0, 1.0e-6
        assert_in_delta samples, 2.0, 1.0e-6

        assert %{"last" => 9.0, "mean" => 5.25} =
                 run |> Analytics.metric("g") |> Analytics.aggregate([:last, :mean]) |> one.()

        assert %{"rate" => 0.6, "failure_rate" => 0.4} =
                 run
                 |> Analytics.metric("r")
                 |> Analytics.aggregate([:rate, :failure_rate])
                 |> one.()

        assert %{"failure_rate" => 0.25} =
                 run
                 |> Analytics.metric("http_req_failed")
                 |> Analytics.aggregate(:failure_rate)
                 |> one.()

        assert [{"c", 2}, {"g", 4}, {"http_req_failed", 4}, {"r", 5}] =
                 run
                 |> Analytics.group_by(:metric)
                 |> Analytics.aggregate(:count)
                 |> rows()
                 |> Enum.map(&{&1["group"]["metric"], &1["values"]["count"]})

        for {metric, wrong} <- [{"g", :sum}, {"c", :mean}, {"c", :p95}, {"r", :max}, {"t", :rate}] do
          assert {:error, %Error{kind: :invalid_options, message: message}} =
                   run
                   |> Analytics.metric(metric)
                   |> Analytics.aggregate(wrong)
                   |> Analytics.collect()

          assert message =~ "has no meaning for a"
        end
      end
    end
  end

  describe "windows" do
    test "are half-open, aligned, and marked when partial", %{tmp_dir: root} do
      points = for t <- [0, 999, 1_000, 3_500], do: {"t", ms(t), t, nil}

      for storage <- @storages do
        run = record(root, points, storage)
        query = run |> Analytics.metric("t") |> Analytics.aggregate([:count, :samples_per_second])

        assert [
                 %{
                   "window" => %{"elapsed_s" => +0.0, "partial" => false, "start_ns" => @epoch},
                   "values" => %{"count" => 2, "samples_per_second" => 2.0}
                 },
                 %{
                   "window" => %{"elapsed_s" => 1.0, "partial" => false},
                   "values" => %{"count" => 1}
                 },
                 %{
                   "window" => %{"elapsed_s" => 3.0, "partial" => true},
                   "values" => %{"count" => 1}
                 }
               ] = query |> Analytics.window("1s") |> rows()

        counts = fn q ->
          q |> rows() |> Enum.map(&{&1["window"]["elapsed_s"], &1["values"]["count"]})
        end

        assert query |> Analytics.window("1s", fill: true) |> counts.() == [
                 {0.0, 2},
                 {1.0, 1},
                 {2.0, 0},
                 {3.0, 1}
               ]

        # An origin after the first sample gives negative windows.
        origin = DateTime.from_unix!(@epoch + ms(1_000), :nanosecond)

        assert query |> Analytics.window("1s", origin: origin) |> counts.() == [
                 {-1.0, 2},
                 {0.0, 1},
                 {2.0, 1}
               ]

        # Bounds cut windows, and rates use what is left.
        assert [
                 %{
                   "window" => %{"partial" => true},
                   "values" => %{"count" => 1, "samples_per_second" => 2.0}
                 }
                 | _
               ] =
                 query
                 |> Analytics.window("1s")
                 |> Analytics.between(@epoch + ms(500), nil)
                 |> rows()
      end
    end

    test "empty selections are explicit", %{tmp_dir: root} do
      for storage <- @storages do
        run = record(root, [{"t", 0, 1, nil}], storage)
        query = run |> Analytics.metric("t") |> Analytics.aggregate([:count, :mean, :p95])

        for none <- [
              Analytics.metric(query, "c") |> Map.put(:aggregates, [:count]),
              Analytics.where(query, name: "none"),
              Analytics.between(query, @epoch + ms(10), @epoch + ms(20)),
              Analytics.between(query, 99_999_999_999_999_999_999, nil)
            ] do
          assert [%{"values" => %{"count" => 0}}] = rows(none)
          assert [] = none |> Analytics.window("1s") |> rows()
          assert [] = none |> Analytics.group_by("name") |> rows()
        end

        assert [%{"values" => %{"count" => 0, "mean" => nil, "p95" => nil}}] =
                 query |> Analytics.where(name: "none") |> rows()
      end
    end
  end

  describe "groups" do
    test "limits, overflow and flat tables", %{tmp_dir: root} do
      points =
        for {name, i} <- Enum.with_index(~w(b a c d a)),
            do: {"t", ms(i), i, %{"name" => name, "count" => "x"}}

      for storage <- @storages do
        run = record(root, points, storage)

        query =
          run |> Analytics.metric("t") |> Analytics.group_by(:name) |> Analytics.aggregate(:count)

        assert query |> rows() |> Enum.map(& &1["group"]["name"]) == ~w(a b c d)

        assert {:error, %Error{kind: :analysis_limit, causes: [:max_groups], message: message}} =
                 query |> Analytics.options(max_groups: 3) |> Analytics.collect()

        assert message =~ "overflow: :other"

        # The first groups in the file are kept, and nothing is lost.
        assert {:ok, other} =
                 query
                 |> Analytics.options(max_groups: 2, overflow: :other)
                 |> Analytics.collect()

        assert [
                 %{"group" => %{"name" => "a"}, "values" => %{"count" => 2}},
                 %{"group" => %{"name" => "b"}},
                 %{"group" => %{}, "overflow" => true, "values" => %{"count" => 2}}
               ] = Enum.sort_by(other["rows"], &{&1["overflow"] == true, &1["group"]["name"]})

        assert %{"name" => "(other)", "count" => 2} in Analytics.table(other)

        assert {:ok, %{"rows" => [_], "total_rows" => 4}} =
                 query |> Analytics.limit(1) |> Analytics.collect()

        {:ok, both} = query |> Analytics.group_by(["name", "count"]) |> Analytics.collect()
        assert %{"count" => 2, "name" => "a", "tag:count" => "x"} in Analytics.table(both)

        assert {:error, %Error{kind: :analysis_limit, causes: [:max_rows]}} =
                 query
                 |> Analytics.window("1ms")
                 |> Analytics.options(max_rows: 2)
                 |> Analytics.collect()
      end
    end
  end

  describe "quantile modes" do
    test "share one budget and report their method", %{tmp_dir: root} do
      points = for n <- 1..400, do: {"t", ms(n), n, %{"name" => "#{rem(n, 2)}"}}

      for storage <- @storages do
        run = record(root, points, storage)

        query =
          run
          |> Analytics.metric("t")
          |> Analytics.group_by("name")
          |> Analytics.aggregate([:p95, {:percentile, 99.9}])

        assert {:ok, %{"quantiles" => %{"method" => "exact", "samples" => 400}} = exact} =
                 Analytics.collect(query)

        assert %{"p95" => p95, "p99.9" => _} = hd(exact["rows"])["values"]
        assert_in_delta p95, 380.1, 1.0e-9

        for opts <- [[max_exact_samples: 399], [quantile_mode: :approximate]] do
          assert {:ok, result} = query |> Analytics.options(opts) |> Analytics.collect()

          assert %{
                   "method" => "approximate",
                   "samples" => 400,
                   "accuracy" => %{"guaranteed" => true}
                 } =
                   result["quantiles"]

          assert_in_delta hd(result["rows"])["values"]["p95"], 380.1, 3.9
          if storage == :vortex, do: assert(result["execution"]["strategy"] == "columns")
        end

        assert {:error, %Error{kind: :analysis_limit, causes: [:max_exact_samples]}} =
                 query
                 |> Analytics.options(quantile_mode: :exact, max_exact_samples: 399)
                 |> Analytics.collect()

        assert {:ok, %{"quantiles" => nil}} =
                 run |> Analytics.metric("t") |> Analytics.aggregate(:mean) |> Analytics.collect()
      end
    end
  end

  test "histogram bounds, cumulative counts and shares", %{tmp_dir: root} do
    run = record(root, for(v <- [0, 10, 10, 24.9, 25, 1_000], do: {"t", 0, v, nil}))
    query = Analytics.metric(run, "t")

    assert {:ok, %{"rows" => [%{"values" => %{"buckets" => buckets}}]}} =
             Analytics.histogram(query, boundaries: [10, 25], normalize: true)

    assert buckets == [
             %{"lower" => nil, "upper" => 10, "count" => 1, "share" => 1 / 6},
             %{"lower" => 10, "upper" => 25, "count" => 3, "share" => 0.5},
             %{"lower" => 25, "upper" => nil, "count" => 2, "share" => 1 / 3}
           ]

    assert {:ok, %{"rows" => [%{"values" => %{"buckets" => cumulative}}]}} =
             Analytics.histogram(query, boundaries: [10, 25], cumulative: true)

    assert Enum.map(cumulative, & &1["count"]) == [1, 4, 6]

    for bad <- [
          [],
          [boundaries: []],
          [boundaries: [2, 1]],
          [boundaries: [1, 1]],
          [boundaries: [1], x: 1]
        ],
        do: assert({:error, %Error{kind: :invalid_options}} = Analytics.histogram(query, bad))

    assert {:error, %Error{}} =
             run |> Analytics.metric("c") |> Analytics.histogram(boundaries: [1])
  end

  describe "streams" do
    test "give the rows of collect, early only when that is safe", %{tmp_dir: root} do
      # Every tenth sample is 300 ms late.
      points =
        for n <- 0..999,
            do:
              {"t", ms(max(n * 10 - if(rem(n, 10) == 9, do: 300, else: 0), 0)), n,
               %{"name" => "#{rem(n, 3)}"}}

      for storage <- @storages do
        run = record(root, points, storage)

        query =
          run
          |> Analytics.metric("t")
          |> Analytics.window("500ms")
          |> Analytics.group_by("name")
          |> Analytics.aggregate([:count, :max, :p95])

        expected = rows(query)
        assert Enum.to_list(Analytics.stream(query)) == expected

        early = Analytics.stream(query, max_lateness: "300ms")
        assert early |> Enum.map(&Map.delete(&1, "quantile_method")) |> close?(expected)
        assert Enum.take(early, 2) |> Enum.map(& &1["quantile_method"]) == ["exact", "exact"]
        assert length(Enum.take(Analytics.stream(Analytics.limit(query, 5)), 9)) == 5

        error =
          assert_raise Error, fn ->
            Enum.to_list(Analytics.stream(query, max_lateness: "100ms"))
          end

        assert error.kind == :late_sample
        assert error.message =~ "max_lateness"
      end
    end

    test "are lazy and report invalid queries on enumeration", %{tmp_dir: root} do
      run = record(root, [{"t", 0, 1, nil}, {"t", 1_000, 2, nil}])

      query =
        run |> Analytics.metric("t") |> Analytics.window("1s") |> Analytics.aggregate(:count)

      stream = Analytics.stream(query)
      invalid = Analytics.stream(Analytics.metric(query, "missing"))
      assert %Error{kind: :unknown_metric} = catch_error(Enum.to_list(invalid))

      assert_raise Error, fn ->
        query |> Map.put(:window, nil) |> Analytics.stream(max_lateness: "1s") |> Enum.to_list()
      end

      File.write!(Path.join(run.path, "samples.ndjson.gz"), "broken")
      assert {:ok, _} = Analytics.explain(query)

      assert {:error, %Error{kind: :invalid_output, causes: [%ReadError{}]}} =
               Analytics.collect(query)

      assert_raise Error, fn -> Enum.to_list(stream) end

      assert_raise ReadError, fn ->
        query |> Analytics.stream(max_lateness: 0) |> Enum.to_list()
      end
    end
  end

  test "comparison tells empty, outside and zero apart", %{tmp_dir: root} do
    base = record(root, for(t <- [0, 100, 2_100, 3_900], do: {"t", ms(t), 0, nil}))
    # Starts an hour later and ends sooner.
    next = record(root, for(t <- [0, 1_100], do: {"t", ms(3_600_000 + t), 5, nil}))
    opts = [metric: "t", window: "1s", aggregate: :mean]

    assert {:ok, %{"kind" => "series_comparison", "rows" => rows, "unit" => "ms"} = result} =
             Analytics.compare([base, next], opts)

    states = for row <- rows, do: Enum.map(row["runs"], &{&1["state"], &1["value"]})

    assert states == [
             [{"observed", 0.0}, {"observed", 5.0}],
             [{"empty", nil}, {"observed", 5.0}],
             [{"observed", 0.0}, {"outside", nil}],
             [{"observed", 0.0}, {"outside", nil}]
           ]

    assert [%{"differences" => [_ | _]}] = result["differences"]
    assert Enum.map(rows, & &1["elapsed_s"]) == [0.0, 1.0, 2.0, 3.0]
    assert JSON.decode!(JSON.encode!(result)) == result

    assert {:ok, %{"rows" => clock}} =
             Analytics.compare([base, next], [align: :absolute, options: [max_rows: 10]] ++ opts)

    assert length(clock) == 6

    definitions = Path.join(next.path, "metrics.json")
    changed = definitions |> File.read!() |> String.replace("\"trend\"", "\"gauge\"")
    File.write!(definitions, changed)
    assert {:error, %Error{kind: :unsupported_metric}} = Analytics.compare([base, next], opts)

    for bad <- [[], opts ++ [align: :x], Keyword.delete(opts, :window), opts ++ [nope: 1]],
        do: assert({:error, %Error{kind: :invalid_options}} = Analytics.compare([base], bad))

    assert {:error, %Error{}} = Analytics.compare([], opts)
  end

  test "invalid queries say what to change", %{tmp_dir: root} do
    run = record(root, [{"t", 0, 1, nil}])
    query = run |> Analytics.metric("t") |> Analytics.aggregate(:count)

    for {bad, text} <- [
          {Analytics.metric(run, "t"), "aggregate/2"},
          {Analytics.aggregate(run, :mean), "metric/2"},
          {Analytics.aggregate(query, :p42), "p42"},
          {Analytics.aggregate(query, {:percentile, 101}), "percentile"},
          {Analytics.aggregate(query, :count), "once"},
          {Analytics.window(query, "5 seconds"), "5s"},
          {Analytics.window(query, 0), "5s"},
          {Analytics.window(query, "1s", origin: "now"), "origin"},
          {Analytics.between(query, 2, 1), "start before its end"},
          {Analytics.between(query, "a", nil), "from"},
          {Analytics.where(query, 1), "filter"},
          {Analytics.where_value(query, :like, 1), "operator"},
          {Analytics.group_by(query, ["a", :a]), "distinct"},
          {Analytics.group_by(query, [1]), "tag names"},
          {Analytics.limit(query, 0), "limit"},
          {Analytics.options(query, max_groups: 0), "Limits"},
          {Analytics.options(query, nope: 1), ":nope"},
          {Analytics.options(query, overflow: :drop), "overflow"},
          {Analytics.options(query, quantile_mode: :x), "quantile"},
          {Analytics.options(query, strategy: :fast), "strategy"},
          {Analytics.options(query, strategy: :native), "JSON"},
          {Analytics.options(query, timeout: 9_999_999), "hour"}
        ] do
      assert {:error, %Error{kind: :invalid_options, message: message}} = Analytics.collect(bad)
      assert message =~ text, "#{message} for #{text}"
      assert Analytics.explain(bad) == Analytics.collect(bad)
    end

    # Names from users never become atoms.
    name = "tag-#{System.unique_integer([:positive])}-unseen"
    assert [%{"group" => group}] = query |> Analytics.group_by(name) |> rows()
    assert group == %{}
    assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
  end

  test "numbers beyond the range of doubles are an error or exact", %{tmp_dir: root} do
    huge = trunc(1.0e308)
    big = 9_007_199_254_740_993

    for storage <- @storages do
      run = record(root, [{"t", 0, huge, nil}, {"t", 0, huge, nil}, {"t", 0, big, nil}], storage)
      query = Analytics.metric(run, "t")

      assert {:error, %Error{kind: :analysis_overflow}} =
               query |> Analytics.aggregate(:sum) |> Analytics.collect()

      # Without a sum, the mean still fits.
      assert [%{"values" => %{"count" => 3}}] =
               query |> Analytics.aggregate([:count, :mean]) |> rows()

      # The stored double cannot tell this integer from the one below it.
      assert [%{"values" => %{"count" => 3}}] =
               query
               |> Analytics.where_value(:>, big - 1)
               |> Analytics.aggregate(:count)
               |> rows()

      assert [%{value: ^big}] =
               Enum.to_list(Results.samples(run, value: [<: big + 1], fields: [:value]))

      assert_raise ArgumentError, fn -> Results.samples(run, value: [like: 1]) end
    end
  end

  if @vortex do
    test "explain separates pushed from residual conditions", %{tmp_dir: root} do
      points = [{"t", 0, 1, %{"name" => "a", "region" => "eu"}}]
      [json, vortex] = for s <- [:json, :vortex], do: record(root, points, s)

      explain = fn run, tags ->
        {:ok, plan} =
          run
          |> Analytics.metric("t")
          |> Analytics.where(tags)
          |> Analytics.window("1s")
          |> Analytics.group_by("name")
          |> Analytics.aggregate([:p95])
          |> Analytics.explain()

        plan
      end

      assert %{
               "planned" => true,
               "strategy" => "native",
               "aggregation" => "vortex",
               "pushdown" => [~s(metric == "t"), ~s(tag name == "a")],
               "residual" => [],
               "quantile_plan" => "exact_until_limit",
               "read_columns" => columns,
               "fallback" => [_, _, _]
             } = explain.(vortex, name: "a")

      assert Enum.sort(columns) == ["metric", "tag name", "timestamp_ns", "value"]

      assert %{"strategy" => "rows", "residual" => [~s(tag region == "eu")], "reason" => reason} =
               explain.(vortex, name: "a", region: "eu")

      assert reason =~ "region"

      assert %{"strategy" => "rows", "pushdown" => [], "residual" => [_, _], "fallback" => []} =
               explain.(json, name: "a")
    end

    test "stopping, failing and dying readers release files and native work", %{tmp_dir: root} do
      points = for n <- 0..40_000, do: {"t", ms(n), n, %{"name" => "#{rem(n, 5)}"}}
      run = record(root, points, :vortex)
      file = Path.join(run.path, "samples.vortex")

      query =
        run
        |> Analytics.metric("t")
        |> Analytics.window("1s")
        |> Analytics.aggregate([:p95, :count])

      stream = Analytics.stream(query, max_lateness: 0)

      for _ <- 1..5 do
        assert [%{"values" => %{"count" => 1_000}}] = Enum.take(stream, 1)
        assert_raise RuntimeError, fn -> Enum.each(stream, fn _ -> raise "stop" end) end

        assert {:error, %Error{}} =
                 query
                 |> Analytics.options(strategy: :columns, max_rows: 1)
                 |> Analytics.collect()

        assert {:error, %Error{}} = query |> Analytics.options(max_rows: 1) |> Analytics.collect()
      end

      {pid, ref} =
        spawn_monitor(fn ->
          Enum.each(stream, fn _ -> Process.sleep(:infinity) end)
        end)

      Process.sleep(50)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, _, _, :killed}
      assert released?(file, 200)
    end

    test "repeated queries do not accumulate memory", %{tmp_dir: root} do
      points = for n <- 0..20_000, do: {"t", ms(n), n, %{"name" => "#{rem(n, 5)}"}}
      run = record(root, points, :vortex)
      query = run |> Analytics.metric("t") |> Analytics.group_by("name") |> Analytics.window("1s")
      native = Analytics.aggregate(query, [:count, :p95])
      columns = Analytics.options(native, strategy: :columns)

      repeat = fn times ->
        for _ <- 1..times, q <- [native, columns], do: {:ok, _} = Analytics.collect(q)
        :erlang.garbage_collect()
        [_, pages | _] = "/proc/self/statm" |> File.read!() |> String.split()
        String.to_integer(pages) * 4096
      end

      # The first queries fill caches and allocators. A leak of one result set, about
      # 400 kB, would add 80 MB in the rest.
      before = repeat.(60)
      assert repeat.(200) - before < 60_000_000
    end

    defp released?(file, n) do
      :erlang.garbage_collect()
      stats = Vortex.Runtime.stats()

      if Enum.all?(~w(active_jobs pending_cleanup cursors files)a, &(stats[&1] == 0)) and
           not Enum.any?(Path.wildcard("/proc/self/fd/*"), &(File.read_link(&1) == {:ok, file})) do
        true
      else
        if n == 0, do: flunk(inspect(stats))
        Process.sleep(10)
        released?(file, n - 1)
      end
    end
  end
end
