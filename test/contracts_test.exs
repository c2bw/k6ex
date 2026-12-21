defmodule K6Ex.ContractsTest do
  use ExUnit.Case, async: true
  alias K6Ex.{Results, Summary, Report, Compare, Limit, Error}
  @fixture Path.expand("fixtures/pre-release", __DIR__)

  test "5dd4e6b run reopens and refreshes the old analysis from samples" do
    assert {:ok, run} = Results.open(@fixture)
    assert Enum.count(Results.samples(run)) == 15
    assert {:ok, summary} = Summary.build(run)
    assert summary["requests"]["failure_samples"] == 1
    assert summary["latency_ms"]["p95"] == 1.346217
    assert {:ok, report} = Report.build(run)
    assert {:ok, compare} = Compare.compare(run, run, metric: "http_req_duration")

    for {kind, value, keys} <- [
          {"summary", summary, ~w(requests latency_ms checks endpoints limits)},
          {"report", report, ~w(summary baseline gate comparison run_id)},
          {"comparison", compare, ~w(changes differences policy metric statistic)}
        ] do
      assert %{"kind" => ^kind, "schema_version" => 1} = JSON.decode!(JSON.encode!(value))
      assert keys -- Map.keys(value) == []
    end
  end

  @tag :tmp_dir
  test "damaged cache is recoverable, damaged samples produce a structured error", %{
    tmp_dir: root
  } do
    dir = Path.join(root, "run")
    File.cp_r!(@fixture, dir)
    {:ok, run} = Results.open(dir)
    File.write!(Path.join(dir, "analysis.json"), ~s({"version":2}))
    assert {:ok, _} = Summary.build(run)
    File.write!(Path.join(dir, "samples.ndjson.gz"), "broken")
    assert {:error, %Error{kind: :invalid_output}} = Summary.build(run)
  end

  test "malformed and duplicate options are rejected before launch" do
    assert {:error, %Error{kind: :invalid_options}} = Limit.find(nil, %{})
    assert {:error, %Error{field: :timeout}} = K6Ex.run("missing.js", timeout: -1)
    {:ok, run} = Results.open(@fixture)

    assert {:error, %Error{kind: :invalid_options}} =
             Compare.compare(run, run, metric: "a", metric: "b")
  end
end
