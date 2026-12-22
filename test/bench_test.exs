defmodule K6Ex.BenchTest do
  use ExUnit.Case, async: true

  alias K6Ex.{Import, Results, Summary}
  alias K6Ex.Bench.{Cases, Dataset, Report, Runner}

  @moduletag :tmp_dir

  test "every profile is valid, exact in size and the same for the same seed", %{tmp_dir: dir} do
    for profile <- Dataset.profiles() do
      path = Path.join(dir, "#{profile}.ndjson")
      first = Dataset.write!(path, profile: profile, samples: 12_345, seed: 7)
      assert {:ok, report} = Import.validate(path)
      assert report.count == 12_345
      assert report.unresolved_metrics == []
      assert Dataset.write!(path, profile: profile, samples: 12_345, seed: 7) == first
      assert Dataset.write!(path, profile: profile, samples: 12_345, seed: 8) != first
    end
  end

  test "option values are found by name" do
    for profile <- Dataset.profiles() do
      assert Dataset.choice!(:profile, Atom.to_string(profile)) == profile
    end

    assert Dataset.choice!(:latency, "pareto") == :pareto

    assert_raise ArgumentError, ~r/profile must be one of/, fn ->
      Dataset.choice!(:profile, "no such profile")
    end
  end

  test "the custom tag case matches samples in every profile", %{tmp_dir: dir} do
    for profile <- Dataset.profiles() do
      path = Path.join(dir, "#{profile}.ndjson")
      opts = [profile: profile, samples: 5_000]
      Dataset.write!(path, opts)
      {:ok, run} = Results.import(path, results_dir: Path.join(dir, "runs"))

      assert [%{"values" => %{"count" => count}}] =
               Cases.run("query_custom_tag", run, Dataset.config(opts))

      assert count > 0
    end
  end

  test "options change the data", %{tmp_dir: dir} do
    path = Path.join(dir, "data.ndjson")

    times = fn opts ->
      Dataset.write!(path, [samples: 6_000, duration_s: 100] ++ opts)
      path |> Import.samples() |> Enum.map(& &1.timestamp_ns)
    end

    random = times.(order: :random)
    assert random != Enum.sort(random)
    sorted = times.(order: :sorted)
    assert Enum.all?(sorted, &(&1 >= Dataset.epoch() and &1 < Dataset.epoch() + 100_000_000_000))

    Dataset.write!(path, samples: 5_000, failure_rate: 1.0, metadata: true)
    samples = Enum.to_list(Import.samples(path))
    assert Enum.all?(samples, &(&1.metadata != %{}))
    assert Enum.all?(samples, &(&1.metric != "http_req_failed" or &1.value == 1))

    for bad <- [[samples: 0], [profile: :x], [latency: :x], [unknown: 1], [failure_rate: 2]] do
      assert_raise ArgumentError, fn -> Dataset.config(bad) end
    end
  end

  # The fixture was recorded by k6 itself.
  test "synthetic requests have the shape of real ones", %{tmp_dir: dir} do
    path = Path.join(dir, "data.ndjson")
    Dataset.write!(path, samples: 5_000)
    fixture = Path.expand("fixtures/k6/success.ndjson", __DIR__)

    [real, synthetic] =
      for source <- [fixture, path] do
        {:ok, %{metrics: metrics}} = Import.validate(source)
        {metrics, source |> Import.samples() |> Map.new(&{&1.metric, &1})}
      end

    for {name, sample} <- elem(real, 1), name != "custom_latency" do
      made = elem(synthetic, 1)[name]
      assert made, "#{name} is not generated"
      assert Map.keys(made.tags || %{}) == Map.keys(sample.tags || %{}) or name == "vus"
      assert Map.keys(made.metadata) == Map.keys(sample.metadata)

      for key <- [:type, :contains] do
        assert Map.get(elem(real, 0)[name], key) == Map.get(elem(synthetic, 0)[name], key)
      end
    end

    {:ok, run} = Results.import(path, results_dir: Path.join(dir, "runs"))
    {:ok, summary} = Summary.build(run)
    assert summary["requests"]["count"] == summary["requests"]["failure_samples"]
  end

  @tag timeout: 120_000
  test "a benchmark writes its reports, cleans up and can be compared", %{tmp_dir: dir} do
    work = Path.join(dir, "work")

    options = [
      dataset: [samples: 2_000, profile: :metrics],
      formats: ~w(raw json),
      cases: ~w(combined grouped),
      repeat: 2,
      warmup: 0,
      import_repeat: 1,
      parallel: 4,
      work_dir: work,
      output: Path.join(dir, "results")
    ]

    results = Runner.run(options)
    assert File.ls!(work) == []
    saved = Report.read(Path.join([dir, "results", results["id"]]))
    assert saved == results

    status = Map.new(saved["measurements"], &{{&1["case"], &1["format"]}, &1["status"]})
    assert status[{"import", "json"}] == "completed"
    assert status[{"combined", "raw"}] == "completed"
    assert status[{"grouped", "raw"}] == "unsupported"
    assert Report.markdown(saved) =~ "grouped on raw: unsupported"
    assert Report.compare(saved, saved) =~ "within the spread"

    other = put_in(saved, ["configuration", "source", "sha256"], "other")
    assert_raise ArgumentError, fn -> Report.compare(saved, other) end
  end
end
