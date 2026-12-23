defmodule K6Ex.RunnerTest do
  use ExUnit.Case, async: true

  alias K6Ex.{Error, Runner}

  @fixture Path.expand("fixtures/k6/success.ndjson", __DIR__)

  setup do
    directory =
      Path.join(
        System.tmp_dir!(),
        "k6ex runner , " <> Base.url_encode64(:crypto.strong_rand_bytes(8))
      )

    File.mkdir!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)

    script = Path.join(directory, "source ; $(false).js")
    File.write!(script, "export default function () {}")
    executable = Path.join(directory, "fake k6")

    File.write!(executable, ~S"""
    #!/bin/sh
    if [ "$1" = version ]; then
      printf 'k6 v%s\n' "${FAKE_VERSION:-1.6.1}"
      exit 0
    fi
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --out) shift; raw=${1#json=} ;;
        --vus) shift; vus=$1 ;;
        --summary-export) shift; summary=$1 ;;
        --duration) shift; duration=$1 ;;
        --) shift; script=$1; break ;;
      esac
      shift
    done
    [ -f "$script" ] || exit 5
    # The temporary directory is a symbolic link on macOS.
    [ "$(pwd -P)" = "$(cd "$(dirname "$script")" && pwd -P)" ] || exit 6
    cp "$FIXTURE" "$raw"
    if [ -n "$FAKE_SUMMARY" ]; then printf '%s' "$FAKE_SUMMARY" > "$summary"; fi
    if [ "$FAKE_WAIT" = ignore ]; then trap '' TERM; fi
    if [ -n "$FAKE_WAIT" ]; then
      printf '%s\n' "$$" > "$FAKE_PID_FILE"
      exec sleep 30
    fi
    printf '%04096d\n' 0
    printf 'load=%s,%s\n' "$vus" "$duration"
    printf '%s %s\n' "$BASE_URL" "$TEST_SECRET" >&2
    exit "${FAKE_EXIT:-0}"
    """)

    File.chmod!(executable, 0o700)

    options = [
      k6_path: executable,
      results_dir: Path.join(directory, "results, dir"),
      env: %{"FIXTURE" => @fixture}
    ]

    %{directory: directory, script: script, options: options}
  end

  test "isolates per-child environment, keeps bounded merged logs and preserves the original script path",
       context do
    run = fn label ->
      context.options
      |> Keyword.merge(base_url: "http://localhost/#{label}", max_log_bytes: 64)
      |> Keyword.update!(:env, &Map.put(&1, "TEST_SECRET", "$HOME; " <> label))
      |> then(&Runner.run(context.script, &1))
    end

    tasks = Enum.map(["left", "right"], &Task.async(fn -> run.(&1) end))
    assert [{:ok, left}, {:ok, right}] = Task.await_many(tasks)
    assert left.path != right.path

    Enum.each([{left, "left"}, {right, "right"}], fn {result, label} ->
      assert result.manifest["data_state"] == "complete"
      assert result.manifest["log_truncated"]
      assert File.stat!(result.path).mode |> Bitwise.band(0o777) == 0o700
      log = File.read!(Path.join(result.path, "execution.log"))
      assert byte_size(log) == 64
      assert String.ends_with?(log, "http://localhost/#{label} $HOME; #{label}\n")
      refute File.read!(Path.join(result.path, "manifest.json")) =~ "SECRET"
      refute File.read!(Path.join(result.path, "manifest.json")) =~ "localhost"
      refute File.exists?(Path.join(result.path, "scenario.js"))
    end)
  end

  test "does not keep the values that setup returned", context do
    summary = ~s({"metrics":{"http_reqs":{"rate":2.5}},"setup_data":{"token":"setup-secret"}})
    options = Keyword.update!(context.options, :env, &Map.put(&1, "FAKE_SUMMARY", summary))
    assert {:ok, run} = Runner.run(context.script, options)
    assert run.manifest["requests_per_second"] == 2.5

    assert run.path |> Path.join("summary.json") |> File.read!() |> JSON.decode!() ==
             %{"metrics" => %{"http_reqs" => %{"rate" => 2.5}}}

    for file <- File.ls!(run.path),
        do: refute(File.read!(Path.join(run.path, file)) =~ "setup-secret")
  end

  # A signal to a supervisor that is gone would end the process of the run.
  test "the supervisor outlives its child until the port is closed" do
    supervisor = File.read!(Path.expand("../lib/k6_ex/supervise.sh", __DIR__))

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        args: ["-c", supervisor, "k6ex", "MARKER", "1", "/bin/sh", "-c", "exit 3"]
      ])

    assert_receive {^port, {:data, "\nMARKER 3\n"}}, 5_000

    for signal <- ["TERM\n", "KILL\n"] do
      refute_receive {^port, _}, 100
      assert Port.command(port, signal)
    end

    refute_receive {^port, _}, 100
    {:os_pid, pid} = Port.info(port, :os_pid)
    Port.close(port)

    assert Enum.any?(1..100, fn _ ->
             Process.sleep(20)
             match?({_, 1}, System.cmd("kill", ["-0", "#{pid}"], stderr_to_stdout: true))
           end)
  end

  test "distinguishes missing binary and invalid options before creating a run", context do
    assert {:error, %Error{kind: :invalid_options, run: nil}} =
             Runner.run(context.script, Keyword.put(context.options, :timeout, -1))

    assert {:error, %Error{kind: :missing_executable, run: nil}} =
             Runner.run(
               context.script,
               Keyword.put(context.options, :k6_path, context.script <> ".missing")
             )

    refute File.exists?(context.options[:results_dir])
  end

  test "passes a load override to k6 and records it apart from the declared workload", context do
    options = Keyword.merge(context.options, vus: 3, duration: "1m30s")
    assert {:ok, run} = Runner.run(context.script, options)
    assert File.read!(Path.join(run.path, "execution.log")) =~ "load=3,1m30s\n"
    assert {:ok, reopened} = K6Ex.Results.open(run.path)
    assert reopened.manifest["load_override"] == %{"vus" => 3, "duration" => "1m30s"}
    assert reopened.manifest["declared_workload"] == nil

    assert {:ok, plain} = Runner.run(context.script, context.options)
    assert File.read!(Path.join(plain.path, "execution.log")) =~ "load=,\n"
    assert plain.manifest["load_override"] == nil
  end

  test "rejects an incomplete or invalid load override before creating a run", context do
    for {load, message} <- [
          {[vus: 3], "vus and duration must be given together"},
          {[duration: "2s"], "vus and duration must be given together"},
          {[vus: 0, duration: "2s"], "invalid value for vus"},
          {[vus: 3, duration: "900ms"], "invalid value for duration"},
          {[vus: 3, duration: "--out"], "invalid value for duration"}
        ] do
      assert {:error, %Error{kind: :invalid_options, message: ^message, run: nil}} =
               Runner.run(context.script, context.options ++ load)
    end

    refute File.exists?(context.options[:results_dir])
  end

  test "a passed verdict needs evidence of a threshold", context do
    verdict = fn env ->
      options = Keyword.update!(context.options, :env, &Map.merge(&1, env))
      {_, result} = Runner.run(context.script, options)
      run = if is_struct(result, Error), do: result.run, else: result
      {run.manifest["threshold_verdict"], run.manifest["failed_thresholds"]}
    end

    with_threshold = fn crossed ->
      JSON.encode!(%{"metrics" => %{"checks" => %{"thresholds" => %{"rate==1" => crossed}}}})
    end

    assert {"unknown", nil} = verdict.(%{})
    assert {"unknown", nil} = verdict.(%{"FAKE_SUMMARY" => "not json"})
    assert {"none", []} = verdict.(%{"FAKE_SUMMARY" => ~s({"metrics":{"checks":{"value":1}}})})
    assert {"passed", []} = verdict.(%{"FAKE_SUMMARY" => with_threshold.(false)})

    assert {"failed", [%{"metric" => "checks", "expression" => "rate==1"}]} =
             verdict.(%{"FAKE_SUMMARY" => with_threshold.(true), "FAKE_EXIT" => "99"})
  end

  test "keeps raw output errors alongside engine errors", context do
    invalid = Path.join(context.directory, "invalid.ndjson")
    File.write!(invalid, "invalid json\n")
    options = Keyword.put(context.options, :env, %{"FIXTURE" => invalid, "FAKE_EXIT" => "17"})

    assert {:error, %Error{kind: :nonzero_exit, exit_status: 17, run: run, causes: [_ | _]}} =
             Runner.run(context.script, options)

    assert File.read!(Path.join(run.path, "raw.ndjson")) == "invalid json\n"
    assert run.manifest["threshold_verdict"] == "unknown"
  end

  test "leaves a threshold-like exit from an unverified version unclassified", context do
    options =
      Keyword.update!(
        context.options,
        :env,
        &Map.merge(&1, %{"FAKE_VERSION" => "3.0.0", "FAKE_EXIT" => "99"})
      )

    assert {:error, %Error{kind: :nonzero_exit, exit_status: 99, run: run}} =
             Runner.run(context.script, options)

    assert run.manifest["data_state"] == "partial"
    assert run.manifest["threshold_verdict"] == "unknown"
  end

  @tag :linux
  test "timeout escalates to SIGKILL and reaps a process that ignores SIGTERM", context do
    pid_file = Path.join(context.directory, "child.pid")
    options = wait_options(context.options, pid_file, "ignore")
    options = Keyword.merge(options, timeout: 500, grace_period: 1_000)

    assert {:error, %Error{kind: :timeout, run: run}} = Runner.run(context.script, options)
    assert run.manifest["engine_status"] == "timed_out"
    assert run.manifest["termination_signal"] == "sigkill"
    assert run.manifest["data_state"] == "partial"
    refute File.exists?("/proc/" <> read_pid(pid_file))
  end

  @tag :linux
  test "caller death cancels the child and persists its partial evidence", context do
    pid_file = Path.join(context.directory, "child.pid")
    options = wait_options(context.options, pid_file, "accept")
    caller = spawn(fn -> Runner.run(context.script, options) end)
    assert eventually(fn -> File.exists?(pid_file) end)
    [id] = File.ls!(options[:results_dir])
    run_path = Path.join(options[:results_dir], id)

    Process.exit(caller, :kill)

    assert eventually(fn ->
             case K6Ex.Results.open(run_path) do
               {:ok, %{manifest: %{"engine_status" => "cancelled", "data_state" => "partial"}}} ->
                 true

               _ ->
                 false
             end
           end)

    refute File.exists?("/proc/" <> read_pid(pid_file))
  end

  @tag :linux
  test "a run whose VM was killed reopens as interrupted with recoverable samples", context do
    pid_file = Path.join(context.directory, "child.pid")
    options = wait_options(context.options, pid_file, "accept")

    code =
      "K6Ex.Runner.run(#{inspect(context.script)}, #{inspect(options, limit: :infinity, printable_limit: :infinity)})"

    ebin = Path.join(Mix.Project.build_path(), "lib/*/ebin")

    vm =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        args: ["-pa", ebin, "-e", code],
        env: [{~c"ERL_FLAGS", ~c"+S 2:2"}]
      ])

    assert eventually(fn -> File.exists?(pid_file) end, 400)
    [id] = File.ls!(options[:results_dir])
    run_path = Path.join(options[:results_dir], id)
    manifest_path = Path.join(run_path, "manifest.json")

    # Another VM is still writing, so the run is live.
    assert {:ok, live} = K6Ex.Results.open(run_path)
    assert live.manifest["engine_status"] == "running"

    recorded = File.read!(manifest_path)
    {_, 0} = System.cmd("kill", ["-KILL", live.manifest["owner"]["os_pid"]])

    assert eventually(fn -> interrupted?(run_path) end)
    if Port.info(vm), do: Port.close(vm)

    assert {:ok, run} = K6Ex.Results.open(run_path)
    assert run.manifest["data_state"] == "partial"
    assert run.manifest["threshold_verdict"] == "unknown"
    assert run.manifest["artifacts"]["raw"] == "raw.ndjson"
    assert File.read!(manifest_path) == recorded
    assert eventually(fn -> not File.exists?("/proc/" <> read_pid(pid_file)) end, 200)

    assert {:ok, recovered} =
             K6Ex.Results.import(Path.join(run_path, "raw.ndjson"),
               mode: :salvage,
               results_dir: Path.join(context.directory, "recovered")
             )

    assert recovered.manifest["sample_count"] > 0
  end

  @tag :linux
  test "a run whose owner process was killed reopens as interrupted in the same VM", context do
    pid_file = Path.join(context.directory, "child.pid")
    options = wait_options(context.options, pid_file, "accept")
    task = Task.async(fn -> Runner.run(context.script, options) end)
    assert eventually(fn -> File.exists?(pid_file) end)
    [id] = File.ls!(options[:results_dir])
    run_path = Path.join(options[:results_dir], id)

    assert {:ok, live} = K6Ex.Results.open(run_path)
    assert live.manifest["engine_status"] == "running"

    live.manifest["owner"]["process"]
    |> String.to_charlist()
    |> :erlang.list_to_pid()
    |> Process.exit(:kill)

    assert {:error, %Error{kind: :spawn_failure}} = Task.await(task)
    assert interrupted?(run_path)
  end

  defp interrupted?(run_path) do
    match?(
      {:ok, %{manifest: %{"engine_status" => "interrupted"}}},
      K6Ex.Results.open(run_path)
    )
  end

  defp wait_options(options, pid_file, mode) do
    Keyword.update!(
      options,
      :env,
      &Map.merge(&1, %{"FAKE_WAIT" => mode, "FAKE_PID_FILE" => pid_file})
    )
  end

  defp read_pid(path), do: path |> File.read!() |> String.trim()

  defp eventually(predicate, attempts \\ 100)
  defp eventually(predicate, 0), do: predicate.()

  defp eventually(predicate, attempts) do
    if predicate.() do
      true
    else
      Process.sleep(25)
      eventually(predicate, attempts - 1)
    end
  end

  test "minimal retention on success and threshold failure", context do
    for status <- [0, 99] do
      opts =
        context.options
        |> Keyword.merge(retention: "minimal", retain_logs: true, retain_script: true)
        |> Keyword.update!(
          :env,
          &Map.merge(&1, %{
            "FAKE_EXIT" => to_string(status),
            "TEST_SECRET" => "example",
            "FAKE_SUMMARY" => "{}"
          })
        )

      test = K6Ex.new("smoke") |> K6Ex.constant(vus: 1, duration: "1s") |> K6Ex.get("/")
      result = K6Ex.run(test, opts)

      run =
        case result do
          {:ok, run} when status == 0 -> run
          {:error, %Error{kind: :threshold_failed, run: run}} when status == 99 -> run
        end

      assert Enum.sort(File.ls!(run.path)) == ["analysis.json", "manifest.json"]
      assert {:ok, reopened} = K6Ex.Results.open(run.path)
      assert reopened.manifest["data_state"] == "summary_only"
      assert {:ok, %{"requests" => %{"count" => 1}}} = K6Ex.Summary.build(reopened)
      assert File.exists?(context.script)
    end
  end
end
