defmodule K6Ex.TasksTest do
  # Uses the global Mix shell and working directory.
  use ExUnit.Case, async: false

  import K6Ex.RecordedRun, only: [create: 2]

  alias Mix.Tasks.K6ex, as: Tasks

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    shell = Mix.shell()
    cwd = File.cwd!()
    Mix.shell(Mix.Shell.Process)
    File.cd!(dir)

    on_exit(fn ->
      File.cd!(cwd)
      Mix.shell(shell)
    end)
  end

  defp output do
    receive do
      {:mix_shell, _, [text]} -> text <> "\n" <> output()
    after
      0 -> ""
    end
  end

  test "preflight locates DSL errors and checks presence of environment references" do
    File.write!("bad.exs", """
    defmodule BadPreflight do
      use K6Ex.DSL
      scenario do
        iterations iterations: 1
        get "/", body: "bad"
      end
    end
    """)

    assert_raise Mix.Error, ~r/bad.exs:5: steps.0/, fn -> Tasks.Validate.run(["bad.exs"]) end

    File.write!("env.exs", ~S"""
    K6Ex.new("preflight")
    |> K6Ex.iterations(iterations: 1)
    |> K6Ex.get("/", headers: %{"Authorization"=> K6Ex.env("K6EX_DELIBERATELY_UNSET")})
    """)

    assert_raise Mix.Error, ~r/K6EX_DELIBERATELY_UNSET/, fn -> Tasks.Validate.run(["env.exs"]) end
    Tasks.Validate.run(["env.exs", "--skip-env"])
    assert output() =~ "Valid workload"
    preview = ExUnit.CaptureIO.capture_io(fn -> Tasks.Preview.run(["env.exs", "--json"]) end)

    assert %{"steps" => [%{"operation" => "get"}], "environment" => ["K6EX_DELIBERATELY_UNSET"]} =
             JSON.decode!(preview)

    refute preview =~ "Authorization"
    refute File.exists?(".k6ex")
  end

  test "every generated workload is formatted, valid and compiles" do
    formatter =
      K6Ex.MixProject.project() && Code.eval_file(Path.expand("../.formatter.exs", __DIR__))

    {options, _} = formatter

    for type <- ~w(http login live) do
      Tasks.Gen.run(["starter_#{type}", "--type", type])
      path = "load/starter_#{type}.exs"
      source = File.read!(path)

      assert source ==
               source |> Code.format_string!(options) |> IO.iodata_to_binary() |> Kernel.<>("\n")

      assert {:ok, js} = path |> K6Ex.CLI.load_test!() |> K6Ex.compile()
      assert js =~ "export default function"
      assert output() =~ "mix k6ex.run #{path}"
    end

    Tasks.Gen.run(["home", "--type", "exunit"])
    source = File.read!("test/load/home_test.exs")
    assert source =~ "defmodule K6ex.HomeLoadTest"
    assert source =~ "server: K6exWeb.Endpoint"
    assert {:ok, _} = Code.string_to_quoted(source)

    File.write!("load/starter_http.exs", "mine")
    assert_raise Mix.Error, ~r/already exists/, fn -> Tasks.Gen.run(["starter_http"]) end
    assert File.read!("load/starter_http.exs") == "mine"
    assert_raise Mix.Error, fn -> Tasks.Gen.run(["../escape"]) end
  end

  test "baseline and report cover the CI workflow" do
    run = create(".", [{"home", List.duplicate(100, 40), 0}])
    gate = ["--baseline", "main", "--max-regression-percent", "20"]
    latest = ["latest", "--results-dir", "runs"]

    assert_raise Mix.Error, ~r/No baseline named main/, fn -> Tasks.Report.run(latest ++ gate) end
    Tasks.Report.run(latest ++ gate ++ ["--allow-missing-baseline"])
    assert output() =~ "## Load test"

    Tasks.Baseline.run(["main", "latest", "--results-dir", "runs"])
    assert output() =~ "Saved run #{run.id} as baseline main"
    Tasks.Report.run(latest ++ gate)
    assert output() =~ "regression gate **passed**"

    create(".", [{"home", List.duplicate(200, 40), 0}])

    assert_raise Mix.Error, ~r/Regression gate failed: p95 of All requests/, fn ->
      Tasks.Report.run(latest ++ gate ++ ["--output", "report.md"])
    end

    assert File.read!("report.md") =~ "| `home` | 100ms | 200ms | +100% |"

    Tasks.Compare.run(["main" | latest] ++ ["--metric", "http_req_duration"])
    assert output() =~ "Baseline 100"

    Tasks.Inspect.run(latest)
    assert output() =~ "Latency   p50 200ms"

    assert_raise Mix.Error, ~r/No runs in empty/, fn ->
      Tasks.Inspect.run(["latest", "--results-dir", "empty"])
    end
  end

  test "doctor reports the k6 version, target and missing installation" do
    File.write!("k6", "#!/bin/sh\necho \"k6 v${FAKE:-1.6.1} (go)\"\n")
    File.chmod!("k6", 0o700)
    {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listener)
    url = "http://127.0.0.1:#{port}"

    Tasks.Doctor.run(["--k6-path", "k6", "--base-url", url])
    text = output()
    assert text =~ "ok    k6 1.6.1 at"
    assert text =~ "accepts connections"
    :gen_tcp.close(listener)

    assert_raise Mix.Error, ~r/1 of 4 checks failed/, fn ->
      Tasks.Doctor.run(["--k6-path", "k6", "--base-url", url])
    end

    File.write!("k6", "#!/bin/sh\necho 'k6 v3.0.0 (go)'\n")
    Tasks.Doctor.run(["--k6-path", "k6"])
    assert output() =~ "warn  k6 3.0.0"

    assert_raise Mix.Error, fn -> Tasks.Doctor.run(["--k6-path", "missing"]) end
    assert output() =~ "error k6 was not found"
  end
end
