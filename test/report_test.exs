defmodule K6Ex.ReportTest do
  use ExUnit.Case, async: true

  import K6Ex.RecordedRun, only: [create: 2, create: 3]

  alias K6Ex.{Baseline, Error, Report, Results, Summary}

  @moduletag :tmp_dir

  defp steady(value, count \\ 40), do: List.duplicate(value, count)

  defp gate(run, baseline, options \\ []) do
    {:ok, report} = Report.build(run, [baseline: baseline, max_regression_percent: 20] ++ options)
    {report["gate"]["status"], report["gate"]["reasons"]}
  end

  test "summarizes requests, errors, checks and endpoints", %{tmp_dir: root} do
    run =
      create(root, [{"home", Enum.to_list(1..100), 0}, {"cart\e[31m", [10, 30], 1}], %{
        "failed_thresholds" => [%{"metric" => "checks", "expression" => "rate==1"}],
        "requests_per_second" => 12.5
      })

    {:ok, summary} = Summary.build(run)
    assert summary["requests"]["count"] == 102
    assert_in_delta summary["requests"]["failed_rate"], 1 / 102, 1.0e-9

    assert [%{"name" => "home", "latency_ms" => home}, %{"failed_rate" => 0.5}] =
             summary["endpoints"]

    assert_in_delta home["p95"], 95.05, 1.0e-9
    assert home["max"] == 100

    assert summary["checks"]["failing"] == [
             %{"name" => "cart\e[31m ok", "passed" => 1, "failed" => 1}
           ]

    text = Summary.text(summary)
    assert text =~ "102 (12.50/s), 0.98% failed"
    assert text =~ "checks: rate==1"
    refute text =~ "\e"
    assert JSON.encode!(summary)
  end

  test "bounds the number of endpoint names", %{tmp_dir: root} do
    run = create(root, for(index <- 1..205, do: {"/users/#{index}", [1], 0}))
    {:ok, summary} = Summary.build(run)
    assert length(summary["endpoints"]) == 201

    assert hd(summary["endpoints"]) |> Map.take(["name", "count"]) == %{
             "name" => "(other)",
             "count" => 5
           }

    assert Summary.text(summary) =~ "and 181 more"
  end

  test "the gate passes, fails and explains why", %{tmp_dir: root} do
    base = create(root, [{"home", steady(100), 0}, {"rare", [10], 0}, {"old", [1], 0}])

    assert {"passed", []} =
             gate(create(root, [{"home", steady(110), 0}, {"rare", [90], 0}]), base)

    # The run as a whole hides a slower endpoint behind a faster one.
    mixed = create(root, [{"home", steady(100, 400), 0}, {"cart", steady(10), 0}])
    slow = create(root, [{"home", steady(100, 400), 0}, {"cart", steady(40), 0}])
    assert {"failed", ["p95 of cart grew by 300%"]} = gate(slow, mixed)

    # Large relative changes of tiny latencies are noise.
    tiny = create(root, [{"home", steady(1), 0}])
    doubled = create(root, [{"home", steady(2), 0}])
    assert {"passed", []} = gate(doubled, tiny)
    assert {"failed", [_, _]} = gate(doubled, tiny, min_delta_ms: 0)

    errors = create(root, [{"home", steady(100), 2}])
    assert {"failed", ["the error rate grew by 5.00 points"]} = gate(errors, mixed_free(root))
    assert {"passed", []} = gate(errors, mixed_free(root), max_error_points: 5)

    few = create(root, [{"home", steady(100, 3), 0}])
    assert {"insufficient", [_]} = gate(few, few)
  end

  defp mixed_free(root), do: create(root, [{"home", steady(100), 0}])

  test "the gate rejects unlike runs and failed runs", %{tmp_dir: root} do
    base = create(root, [{"home", steady(100), 0}])

    for attrs <- [
          %{"declared_workload" => %{"profile" => %{"vus" => 9}}},
          %{"target_alias" => nil},
          %{"k6_version" => "2.0.0"},
          %{"data_state" => "partial"}
        ] do
      assert {"incompatible", [_]} = gate(create(root, [{"home", steady(100), 0}], attrs), base)
    end

    failed = create(root, [{"home", steady(100), 0}], %{"engine_status" => "threshold_failed"})
    assert {"failed", ["the run did not succeed"]} = gate(failed, base)

    assert {:error, %Error{kind: :invalid_options}} =
             Report.build(base, baseline: base, min_samples: 0)

    assert {:ok, %{"gate" => %{"status" => "informational"}}} =
             Report.build(failed, baseline: base)
  end

  test "renders recorded names as inert Markdown", %{tmp_dir: root} do
    name = "a|b `x` @team <img>\n# title"
    base = create(root, [{"home", steady(100), 0}, {"old", [1], 0}])
    run = create(root, [{"home", steady(150), 0}, {name, [1], 1}])
    {:ok, report} = Report.build(run, baseline: base, max_regression_percent: 20)
    markdown = Report.markdown(report)

    assert markdown =~ "regression gate **failed**"
    assert markdown =~ "| `home` | 100ms | 150ms | +50.00% |"
    assert markdown =~ "`a\\|b 'x' @team <img> # title`"
    assert markdown =~ "`old`"
    refute markdown =~ "\n# title"

    {:ok, alone} = Report.build(run)
    assert Report.markdown(alone) =~ "| Endpoint | Requests |"
  end

  test "saves, replaces and refuses baselines", %{tmp_dir: root} do
    dir = Path.join(root, "baselines")
    first = create(root, [{"home", steady(100), 0}])
    second = create(root, [{"home", steady(50), 0}])

    assert {:error, %Error{kind: :missing_baseline}} = Baseline.open("main", dir)
    assert {:ok, _} = Baseline.save(first, "main", dir)
    assert {:ok, saved} = Baseline.save(second, "main", dir)
    assert saved.id == second.id
    assert File.ls!(dir) == ["main"]
    assert {:ok, opened} = Baseline.open("main", dir)
    assert Enum.count(Results.samples(opened)) == 120
    assert Map.keys(opened.manifest["artifacts"]) == ["analysis", "metrics", "samples"]
    # A baseline can be copied from another baseline onto itself.
    assert {:ok, _} = Baseline.save(opened, "main", dir)

    for name <- ["../escape", ".hidden", "a/b", ""] do
      assert {:error, %Error{kind: :invalid_options}} = Baseline.save(first, name, dir)
    end

    failed = create(root, [{"home", [1], 0}], %{"engine_status" => "threshold_failed"})
    assert {:error, %Error{kind: :invalid_options}} = Baseline.save(failed, "main", dir)
    assert {:ok, %{id: id}} = Baseline.open("main", dir)
    assert id == second.id
  end
end
