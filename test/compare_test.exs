defmodule K6Ex.CompareTest do
  use ExUnit.Case, async: true

  alias K6Ex.{Compare, Error, Manifest, Results}

  @epoch 1_767_225_600_000_000_000
  @policy %{direction: :lower, max_regression_percent: 10, min_samples: 2}

  @tag :tmp_dir
  test "uses relative intervals and reports a measured regression without changing verdicts", %{
    tmp_dir: root
  } do
    baseline = measured(root, "first", "trend", [10, 20, 200], @epoch)
    candidate = measured(root, "second", "trend", [15, 25, 1], @epoch + 10_000_000_000)

    assert {:ok, report} =
             Compare.compare(baseline, candidate,
               metric: "metric",
               statistic: "mean",
               window: {0, 2_000_000_000},
               tags: %{"name" => "products"},
               policy: @policy
             )

    assert %{
             "baseline" => 15.0,
             "candidate" => 20.0,
             "absolute" => 5.0,
             "relative_percent" => relative
           } = report["changes"]

    assert_in_delta relative, 33.3333, 0.0001
    assert report["baseline"]["engine_verdict"] == "passed"
    assert report["candidate"]["engine_verdict"] == "failed"
    assert report["policy"]["status"] == "failed"
    refute Enum.any?(report["differences"], & &1["blocks_policy"])
  end

  @tag :tmp_dir
  test "reports a zero rate baseline and an incompatible policy explicitly", %{tmp_dir: root} do
    baseline = measured(root, "first", "rate", [0, 0], @epoch)
    candidate = measured(root, "second", "rate", [1, 0], @epoch)

    assert {:ok, altered} =
             Manifest.update(candidate, %{"declared_workload" => %{"profile" => %{"vus" => 3}}})

    assert {:ok, result} =
             Compare.compare(baseline, altered,
               metric: "metric",
               window: {0, 2_000_000_000},
               policy: @policy
             )

    assert result["changes"]["relative_percent"] == nil
    assert result["changes"]["percentage_points"] == 50.0
    assert result["policy"]["status"] == "incompatible"

    assert Enum.any?(
             result["differences"],
             &(&1["dimension"] == "profile" and &1["status"] == "different")
           )
  end

  @tag :tmp_dir
  test "a load override supplies the profile and takes precedence over the declared one", %{
    tmp_dir: root
  } do
    override = %{"vus" => 3, "duration" => "2s"}
    external = %{"declared_workload" => nil, "load_override" => override}

    compare = fn first, second ->
      {:ok, base} = Manifest.update(measured(root, "first", "trend", [10, 20], @epoch), first)
      {:ok, next} = Manifest.update(measured(root, "second", "trend", [10, 20], @epoch), second)

      {:ok, report} =
        Compare.compare(base, next,
          metric: "metric",
          window: {0, 2_000_000_000},
          policy: @policy
        )

      profile = Enum.find(report["differences"], &(&1["dimension"] == "profile"))
      {report["policy"]["status"], profile["status"]}
    end

    assert {"passed", nil} = compare.(external, external)

    assert {"incompatible", "different"} =
             compare.(external, put_in(external, ["load_override", "vus"], 4))

    # Both declare one VU, but the second actually ran with three.
    assert {"incompatible", "different"} = compare.(%{}, %{"load_override" => override})

    assert {"incompatible", "missing"} =
             compare.(external, %{external | "load_override" => nil})
  end

  @tag :tmp_dir
  test "requires anchors when windowing independent imports", %{tmp_dir: root} do
    base = imported(root, "first", "counter", [1, 3], @epoch)
    candidate = imported(root, "second", "counter", [2, 4], @epoch + 5_000_000_000)

    assert {:error, %Error{kind: :invalid_options}} =
             Compare.compare(base, candidate, metric: "metric", window: {0, 2_000_000_000})

    assert {:ok, result} =
             Compare.compare(base, candidate,
               metric: "metric",
               statistic: "per_second",
               window: {0, 2_000_000_000},
               baseline_anchor_ns: @epoch,
               candidate_anchor_ns: @epoch + 5_000_000_000
             )

    assert result["changes"]["baseline"] == 2.0
    assert result["changes"]["candidate"] == 3.0
    assert result["policy"]["status"] == "informational"

    assert {:error, %Error{kind: :invalid_options}} =
             Compare.compare(:bad, candidate, metric: "m")
  end

  defp measured(root, name, type, values, start) do
    run = imported(root, name, type, values, start)

    {:ok, measured} =
      Manifest.update(run, %{
        "started_at" => start |> DateTime.from_unix!(:nanosecond) |> DateTime.to_iso8601(),
        "threshold_verdict" => if(name == "first", do: "passed", else: "failed"),
        "target_alias" => "local",
        "k6_version" => "1.6.1",
        "declared_workload" => %{"profile" => %{"vus" => 1}}
      })

    measured
  end

  defp imported(root, name, type, values, start) do
    declaration = %{
      "type" => "Metric",
      "metric" => "metric",
      "data" => %{"type" => type, "contains" => "default"}
    }

    points =
      values
      |> Enum.with_index()
      |> Enum.map(fn {value, i} ->
        time = DateTime.from_unix!(start + i * 1_000_000_000, :nanosecond)

        data = %{
          "value" => value,
          "time" => DateTime.to_iso8601(time),
          "tags" => %{"name" => "products"}
        }

        %{"type" => "Point", "metric" => "metric", "data" => data}
      end)

    source = Path.join(root, name <> ".ndjson")
    File.write!(source, Enum.map([declaration | points], &[JSON.encode!(&1), ?\n]))
    {:ok, run} = Results.import(source, results_dir: root)
    run
  end
end
