defmodule K6Ex.CLITest do
  use ExUnit.Case, async: false

  @fixture Path.expand("fixtures/k6/success.ndjson", __DIR__)

  @tag :tmp_dir
  test "import and inspect emit JSON, while failed import reports its recovery path", %{
    tmp_dir: root
  } do
    {stdout, "", 0} =
      mix(root, ["k6ex.import", @fixture, "--results-dir", root, "--label", "baseline", "--json"])

    assert %{"path" => path, "label" => "baseline", "sample_count" => 15} = JSON.decode!(stdout)
    assert {^stdout, "", 0} = mix(root, ["k6ex.inspect", path, "--json"])
    assert {text, "", 0} = mix(root, ["k6ex.inspect", path])
    assert text =~ "Run #{path} (unknown, complete)"
    assert text =~ "Samples: 15"

    broken = Path.join(root, "bad.ndjson")
    File.write!(broken, "{\n")
    {stdout, error, 1} = mix(root, ["k6ex.import", broken, "--results-dir", root, "--json"])
    assert %{"path" => failed_run, "data_state" => "partial"} = JSON.decode!(stdout)
    assert File.exists?(Path.join(failed_run, "raw.ndjson"))
    assert error =~ "raw.ndjson:1"
    assert {"", error, 1} = mix(root, ["k6ex.inspect", path, "--unknown"])
    assert error =~ "Usage"
  end

  @tag :tmp_dir
  test "export accepts scenario modules and compare enforces policies from the CLI", %{
    tmp_dir: root
  } do
    scenario_file = Path.join(root, "checkout.exs")
    exported_js = Path.join(root, "checkout.js")

    File.write!(scenario_file, """
    defmodule CLIScenarioCheckout do
      use K6Ex.DSL
      @behaviour K6Ex.Scenario

      @impl true
      def scenario do
        scenario "checkout" do
          constant(vus: 1, duration: "1s")
          get("/products", name: "products")
          check("ok", status: 200)
        end
      end
    end

    CLIScenarioCheckout
    """)

    expected_stdout = Path.expand(exported_js) <> "\n"

    assert {^expected_stdout, "", 0} =
             mix(root, ["k6ex.export", scenario_file, "--output", exported_js])

    assert File.read!(exported_js) =~ "http.get(baseURL + \"/products\""

    epoch = 1_767_225_600_000_000_000
    base = make_measured_run(root, "base", "trend", [10, 20], epoch)
    fast = make_measured_run(root, "fast", "trend", [10, 21], epoch + 5_000_000_000)
    slow = make_measured_run(root, "slow", "trend", [20, 40], epoch + 5_000_000_000)

    {stdout, "", 0} =
      mix(root, [
        "k6ex.compare",
        base.path,
        fast.path,
        "--metric",
        "latency",
        "--endpoint",
        "products",
        "--statistic",
        "mean",
        "--from-ns",
        "0",
        "--until-ns",
        "2000000000",
        "--max-regression-percent",
        "10",
        "--direction",
        "lower",
        "--min-samples",
        "2",
        "--json"
      ])

    assert %{"policy" => %{"status" => "passed"}, "differences" => []} = JSON.decode!(stdout)

    {stdout, stderr, 1} =
      mix(root, [
        "k6ex.compare",
        base.path,
        slow.path,
        "--metric",
        "latency",
        "--endpoint",
        "products",
        "--statistic",
        "mean",
        "--from-ns",
        "0",
        "--until-ns",
        "2000000000",
        "--max-regression-percent",
        "10",
        "--direction",
        "lower",
        "--min-samples",
        "2",
        "--json"
      ])

    assert %{"policy" => %{"status" => "failed"}} = JSON.decode!(stdout)
    assert stderr =~ "Comparison policy failed"

    rate_base = make_measured_run(root, "rate-base", "rate", [0, 0], epoch)
    rate_next = make_measured_run(root, "rate-next", "rate", [1, 0], epoch)

    {text_out, "", 0} =
      mix(root, ["k6ex.compare", rate_base.path, rate_next.path, "--metric", "latency"])

    assert text_out =~ "Percentage points 50.0"
    assert text_out =~ "Policy informational"
  end

  defp make_measured_run(root, name, type, values, start) do
    declaration = %{
      "type" => "Metric",
      "metric" => "latency",
      "data" => %{"type" => type, "contains" => if(type == "trend", do: "time", else: "default")}
    }

    points =
      values
      |> Enum.with_index()
      |> Enum.map(fn {value, i} ->
        time = DateTime.from_unix!(start + i * 1_000_000_000, :nanosecond)

        %{
          "type" => "Point",
          "metric" => "latency",
          "data" => %{
            "value" => value,
            "time" => DateTime.to_iso8601(time),
            "tags" => %{"name" => "products"}
          }
        }
      end)

    source = Path.join(root, name <> ".ndjson")
    File.write!(source, Enum.map([declaration | points], &[JSON.encode!(&1), ?\n]))
    {:ok, run} = K6Ex.Results.import(source, results_dir: root)

    {:ok, run} =
      K6Ex.Manifest.update(run, %{
        "started_at" => start |> DateTime.from_unix!(:nanosecond) |> DateTime.to_iso8601(),
        "threshold_verdict" => "passed",
        "target_alias" => "local",
        "k6_version" => "1.6.1",
        "script_sha256" => "abc",
        "source_revision" => "rev1",
        "declared_workload" => %{"profile" => %{"vus" => 1}}
      })

    run
  end

  @tag :real_k6
  @tag :tmp_dir
  test "run emits a recoverable JSON manifest and exits nonzero for failed thresholds", %{
    tmp_dir: root
  } do
    path = Path.join(root, "smoke.js")

    File.write!(path, """
    import { check } from 'k6';
    export const options = { vus: 1, iterations: 1, thresholds: { checks: ['rate==1'] } };
    export default function() { check(0, { 'failed check': (value) => value === 1 }); }
    """)

    assert {stdout, error, 1} = mix(root, ["k6ex.run", path, "--results-dir", root, "--json"])
    assert error =~ "threshold failure"

    assert %{"path" => run_path, "engine_status" => "threshold_failed", "exit_status" => 99} =
             JSON.decode!(stdout)

    assert {:ok, run} = K6Ex.Results.open(run_path)
    assert [_] = Enum.to_list(K6Ex.Results.samples(run, metric: "checks"))

    load = ["--vus", "2", "--duration", "1s"]
    assert {stdout, _, 1} = mix(root, ["k6ex.run", path, "--results-dir", root, "--json"] ++ load)
    assert %{"load_override" => %{"vus" => 2, "duration" => "1s"}} = JSON.decode!(stdout)
  end

  if System.get_env("K6EX_SKIP_VORTEX") != "1" do
    @tag :tmp_dir
    test "standalone Mix tasks start the Vortex supervisor", %{tmp_dir: root} do
      assert {out, "", 0} =
               mix(root, [
                 "k6ex.import",
                 @fixture,
                 "--results-dir",
                 root,
                 "--storage",
                 "vortex",
                 "--json"
               ])

      assert %{"path" => path, "storage" => %{"id" => "vortex", "version" => 1}} =
               JSON.decode!(out)

      assert {^out, "", 0} = mix(root, ["k6ex.inspect", path, "--json"])
    end
  end

  defp mix(root, args) do
    errors = Path.join(root, "stderr.txt")

    {stdout, status} =
      System.cmd("sh", ["-c", ~s(exec mix "$@" 2>"$K6EX_CLI_STDERR"), "sh" | args],
        env: [{"MIX_ENV", "test"}, {"K6EX_CLI_STDERR", errors}, {"ERL_FLAGS", "+S 4:4"}]
      )

    {stdout, File.read!(errors), status}
  end
end
