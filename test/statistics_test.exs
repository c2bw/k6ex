defmodule K6Ex.StatisticsTest do
  use ExUnit.Case, async: true

  alias K6Ex.{Error, Results, Statistics}

  @tag :tmp_dir
  test "counter sums increments and uses only an explicit positive interval for rate", %{
    tmp_dir: dir
  } do
    run =
      run(dir, [
        metric("http_reqs", "counter"),
        point("http_reqs", 0, 3, %{"name" => "products"}),
        point("http_reqs", 1, 5, %{"name" => "products"}),
        point("http_reqs", 2, 20, %{"name" => "products"}),
        point("http_reqs", 1, 40, %{"name" => "orders"})
      ])

    assert {:ok, %{"statistics" => %{"count" => 2, "sum" => 8, "per_second" => 4.0}}} =
             Statistics.calculate(run, "http_reqs",
               tags: %{"name" => "products"},
               from_ns: 0,
               until_ns: 2_000_000_000
             )

    assert {:ok, %{"statistics" => %{"count" => 4, "sum" => 68, "per_second" => nil}}} =
             Statistics.calculate(run, "http_reqs")

    assert {:ok, %{"statistics" => %{"count" => 0, "sum" => nil, "per_second" => nil}}} =
             Statistics.calculate(run, "http_reqs", from_ns: 0, until_ns: 0)
  end

  @tag :tmp_dir
  test "rate counts nonzero values and gauge orders ties by source sequence", %{tmp_dir: dir} do
    run =
      run(dir, [
        metric("checks", "rate"),
        metric("g", "gauge"),
        point("checks", 0, -2),
        point("checks", 0, 0.0),
        point("checks", 0, 100),
        point("g", 2, 15),
        point("g", 2, 9),
        point("g", 1, 4)
      ])

    assert {:ok,
            %{"unit" => "ratio", "statistics" => %{"count" => 3, "nonzero" => 2, "rate" => rate}}} =
             Statistics.calculate(run, "checks")

    assert_in_delta rate, 2 / 3, 1.0e-12

    assert {:ok, %{"statistics" => %{"count" => 3, "last" => 9, "min" => 4, "max" => 15}}} =
             Statistics.calculate(run, "g")
  end

  @tag :tmp_dir
  test "groups retain null and missing tags and enforce a global exact sample limit", %{
    tmp_dir: dir
  } do
    run =
      run(dir, [
        metric("t", "trend", "time"),
        point("t", 0, 3, %{"url" => nil}),
        point("t", 0, 5, %{}),
        point("t", 0, 11, %{"url" => "products"}),
        point("t", 0, 1, %{"url" => "products"})
      ])

    assert {:ok, report} =
             Statistics.calculate(run, "t", group_by: "url", quantiles: [0, 0.25, 0.5, 1])

    assert %{
             "unit" => "ms",
             "group_by" => "url",
             "statistics" => nil,
             "warnings" => [_],
             "groups" => [%{"tag_present" => false, "tag_value" => nil} | _]
           } = report

    assert Enum.find(report["groups"], &(&1["tag_value"] == "products")) == %{
             "tag_present" => true,
             "tag_value" => "products",
             "statistics" => %{
               "count" => 2,
               "min" => 1,
               "max" => 11,
               "mean" => 6.0,
               "quantiles" => %{"0" => 1, "0.25" => 3.5, "0.5" => 6.0, "1" => 11}
             }
           }

    assert Enum.any?(report["groups"], &(&1["tag_present"] and is_nil(&1["tag_value"])))

    assert {:error, %Error{kind: :analysis_limit, causes: [:max_groups]}} =
             Statistics.calculate(run, "t", group_by: "url", max_groups: 2)

    assert {:error, %Error{kind: :analysis_limit, causes: [:max_exact_samples]}} =
             Statistics.calculate(run, "t", group_by: "url", max_exact_samples: 3)

    assert {:ok, %{"statistics" => %{"count" => 4, "mean" => mean, "quantiles" => %{}}}} =
             Statistics.calculate(run, "t", max_exact_samples: 1, quantiles: [])

    assert_in_delta mean, 5.0, 1.0e-12
  end

  @tag :tmp_dir
  test "rejects unresolved metric types and returns unavailable empty quantiles", %{tmp_dir: dir} do
    run = run(dir, [metric("t", "trend"), metric("future", "other"), point("unresolved", 0, 1)])

    assert {:error, %Error{kind: :unknown_metric}} = Statistics.calculate(run, "unresolved")

    assert {:error, %Error{kind: :unsupported_metric}} =
             Statistics.calculate(run, "future")

    assert {:error, %Error{kind: :invalid_options}} =
             Statistics.calculate(run, "t", quantiles: [-0.1])

    assert {:ok,
            %{
              "statistics" => %{
                "count" => 0,
                "min" => nil,
                "mean" => nil,
                "quantiles" => %{"0.95" => nil}
              }
            }} = Statistics.calculate(run, "t")
  end

  @tag :tmp_dir
  test "handles extreme trend ranges without overflowing intermediate differences", %{
    tmp_dir: dir
  } do
    run =
      run(dir, [
        metric("t", "trend"),
        point("t", 0, -1.7e308),
        point("t", 0, 1.7e308)
      ])

    assert {:ok, %{"statistics" => %{"mean" => mean, "quantiles" => %{"0.5" => median}}}} =
             Statistics.calculate(run, "t", quantiles: [0.5])

    assert mean == 0.0
    assert median == 0.0
  end

  @tag :tmp_dir
  @tag :real_k6
  test "matches the real k6 trend summary for deterministic samples", %{tmp_dir: dir} do
    k6 = System.find_executable("k6") || flunk("k6 must be installed for real k6 tests")
    script = Path.join(dir, "metrics.js")
    samples = Path.join(dir, "metrics.ndjson")

    File.write!(script, """
    import { Trend } from 'k6/metrics';
    const trend = new Trend('analysis_trend', true);
    export const options = {
      vus: 1,
      iterations: 1,
      summaryTrendStats: ['min', 'max', 'avg', 'p(25)', 'p(50)', 'p(95)'],
    };
    export default function () {
      for (const value of [13, 1, 8, 2, 3, 3]) trend.add(value);
    }
    export function handleSummary(data) {
      return { 'engine-summary.json': JSON.stringify(data.metrics.analysis_trend.values) };
    }
    """)

    assert {_, 0} =
             System.cmd(k6, ["run", "--quiet", "--out", "json=#{samples}", script],
               cd: dir,
               stderr_to_stdout: true
             )

    engine = dir |> Path.join("engine-summary.json") |> File.read!() |> JSON.decode!()
    assert {:ok, run} = Results.import(samples, results_dir: Path.join(dir, "runs"))

    assert {:ok, %{"statistics" => stats}} =
             Statistics.calculate(run, "analysis_trend", quantiles: [0.25, 0.5, 0.95])

    assert_in_delta stats["mean"], engine["avg"], 1.0e-12
    assert stats["min"] == engine["min"]
    assert stats["max"] == engine["max"]

    for {fraction, k6_key} <- [{"0.25", "p(25)"}, {"0.5", "p(50)"}, {"0.95", "p(95)"}] do
      assert_in_delta stats["quantiles"][fraction], engine[k6_key], 1.0e-12
    end
  end

  defp run(dir, records) do
    path = Path.join(dir, "stats.ndjson")
    File.write!(path, Enum.map_join(records, "\n", &JSON.encode!/1))
    {:ok, run} = Results.import(path, results_dir: Path.join(dir, "runs"))
    run
  end

  defp metric(name, type, contains \\ "default") do
    %{"type" => "Metric", "metric" => name, "data" => %{"type" => type, "contains" => contains}}
  end

  defp point(name, second, value, tags \\ nil) do
    time = "1970-01-01T00:00:0#{second}Z"

    %{
      "type" => "Point",
      "metric" => name,
      "data" => %{"time" => time, "value" => value, "tags" => tags}
    }
  end
end
