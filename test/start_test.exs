defmodule K6Ex.StartTest do
  use ExUnit.Case, async: true

  alias K6Ex.{Error, Handle, Results}

  @moduletag :linux
  @moduletag timeout: 30_000
  @fixture Path.expand("fixtures/k6/success.ndjson", __DIR__)

  setup do
    id = "k6ex-start-" <> Base.encode16(:crypto.strong_rand_bytes(8))
    directory = Path.join(System.tmp_dir!(), id)
    File.mkdir!(directory)
    script = Path.join(directory, "script.js")
    File.write!(script, "export default function () {}")
    executable = Path.join(directory, "k6")

    # It announces its state with files, and waits for files.
    File.write!(executable, ~S"""
    #!/bin/sh
    announce() { echo "$$" > "$STATE/$1.new" && mv "$STATE/$1.new" "$STATE/$1"; }
    await() { while [ ! -e "$STATE/$1" ]; do sleep 0.02; done; }
    if [ "$1" = version ]; then
      case "$FAKE_VERSION_MODE" in
        wait) announce version; exec sleep 30 ;;
        ignore) trap '' TERM; announce version; await release ;;
      esac
      echo 'k6 v1.6.1'
      exit 0
    fi
    announce run
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --out) shift; raw=${1#json=} ;;
      esac
      shift
    done
    cp "$FIXTURE" "$raw"
    case "$FAKE_MODE" in
      wait) announce waiting; exec sleep 30 ;;
      ignore) trap '' TERM; announce waiting; exec sleep 30 ;;
      finish) trap '' TERM; announce waiting; await release ;;
    esac
    exit "${FAKE_EXIT:-0}"
    """)

    File.chmod!(executable, 0o700)

    on_exit(fn ->
      # Nothing may outlive a test, whether it passed or not.
      left = eventually(fn -> processes(id) == [] end)
      File.rm_rf!(directory)
      assert left, "k6 or a shell is still running"
    end)

    %{
      directory: directory,
      script: script,
      options: [
        k6_path: executable,
        results_dir: Path.join(directory, "runs"),
        env: %{"FIXTURE" => @fixture, "STATE" => directory}
      ]
    }
  end

  describe "stop" do
    test "during a run returns the partial run", context do
      {:ok, handle} = start(context, %{"FAKE_MODE" => "wait"})
      pid = wait_for(context, "waiting")
      assert K6Ex.stop(handle) == :ok
      assert {:error, %Error{kind: :cancelled, run: run}} = K6Ex.await(handle)

      assert %{"engine_status" => "cancelled", "data_state" => "partial"} = run.manifest
      assert run.manifest["termination_signal"] == "sigterm"
      assert run.manifest["cleanup_confirmed"]
      refute alive?(pid)
      assert {:ok, reopened} = Results.open(run.path)
      assert Enum.count(Results.samples(reopened)) == 15
      assert {:ok, %{"requests" => %{"count" => 1}}} = K6Ex.Summary.build(reopened)
      assert_no_messages()
    end

    test "works in every retention mode", context do
      for {mode, files} <- [
            standard:
              ~w(analysis.json execution.log manifest.json metrics.json samples.ndjson.gz),
            debug:
              ~w(analysis.json execution.log manifest.json metrics.json samples.ndjson.gz scenario.js),
            minimal: ~w(analysis.json manifest.json)
          ] do
        {:ok, handle} = start(context, %{"FAKE_MODE" => "wait"}, retention: mode)
        wait_for(context, "waiting")
        K6Ex.stop(handle)
        assert {:error, %Error{kind: :cancelled, run: run}} = K6Ex.await(handle)
        assert Enum.sort(File.ls!(run.path)) == files
        assert {:ok, reopened} = Results.open(run.path)
        assert %{"engine_status" => "cancelled", "data_state" => "partial"} = reopened.manifest
        assert {:ok, %{"requests" => %{"count" => 1}}} = K6Ex.Summary.build(reopened)
        File.rm!(Path.join(context.directory, "waiting"))
      end
    end

    test "kills a child that ignores TERM after the grace period", context do
      {:ok, handle} = start(context, %{"FAKE_MODE" => "ignore"}, grace_period: 300)
      pid = wait_for(context, "waiting")
      K6Ex.stop(handle)
      assert {:error, %Error{kind: :cancelled, run: run}} = K6Ex.await(handle)
      assert run.manifest["termination_signal"] == "sigkill"
      assert run.manifest["data_state"] == "partial"
      refute alive?(pid)
    end

    test "works twice, from another process", context do
      {:ok, handle} = start(context, %{"FAKE_MODE" => "wait"})
      wait_for(context, "waiting")
      assert [:ok, :ok] = Task.await(Task.async(fn -> [K6Ex.stop(handle), K6Ex.stop(handle)] end))
      assert {:error, %Error{kind: :cancelled, run: %K6Ex.Run{}}} = K6Ex.await(handle)
      assert_no_messages()
    end

    test "during the version check prevents k6 from starting", context do
      {:ok, handle} = start(context, %{"FAKE_VERSION_MODE" => "wait"})
      pid = wait_for(context, "version")
      K6Ex.stop(handle)
      assert {:error, %Error{kind: :cancelled, run: nil}} = K6Ex.await(handle)
      refute alive?(pid)
      assert_never_started(context)
    end

    test "counts when the version check still succeeds after it", context do
      {:ok, handle} =
        start(context, %{"FAKE_VERSION_MODE" => "ignore"}, grace_period: 20_000)

      wait_for(context, "version")
      K6Ex.stop(handle)
      release(context)
      assert {:error, %Error{kind: :cancelled, run: nil}} = K6Ex.await(handle)
      assert_never_started(context)
    end

    test "right after the start prevents k6 from starting", context do
      {:ok, handle} = start(context, %{"FAKE_MODE" => "wait"})
      K6Ex.stop(handle)
      assert {:error, %Error{kind: :cancelled, run: nil}} = K6Ex.await(handle)
      assert_never_started(context)
    end

    test "during the storage conversion lets it finish", context do
      # Large enough for the stop to arrive while the samples are converted.
      large = Path.join(context.directory, "large.ndjson")
      lines = File.read!(@fixture)
      points = for line <- String.split(lines, "\n"), line =~ ~s("type":"Point"), do: [line, ?\n]
      File.write!(large, [lines | List.duplicate(points, 4_000)])

      {:ok, handle} = start(context, %{"FIXTURE" => large})
      wait_for(context, "run")
      [id] = eventually(fn -> ls(context) end)
      manifest = Path.join([context.options[:results_dir], id, "manifest.json"])

      converting? = fn ->
        match?(
          %{"engine_status" => "succeeded", "data_state" => "pending"},
          JSON.decode!(File.read!(manifest))
        )
      end

      assert eventually(converting?, 5)
      K6Ex.stop(handle)
      K6Ex.stop(handle)
      assert converting?.(), "the conversion ended before the stop"

      assert {:ok, run} = K6Ex.await(handle)
      assert %{"engine_status" => "succeeded", "data_state" => "complete"} = run.manifest
      assert run.manifest["sample_count"] == 15 * 4_001
      assert Enum.count(Results.samples(run)) == 15 * 4_001
      assert_no_messages()
    end

    test "does not hide the result of k6 when it finishes at the same time", context do
      for {code, kind} <- [{"0", :ok}, {"99", :threshold_failed}, {"105", :cancelled}] do
        {:ok, handle} =
          start(context, %{"FAKE_MODE" => "finish", "FAKE_EXIT" => code}, grace_period: 20_000)

        wait_for(context, "waiting")
        K6Ex.stop(handle)
        release(context)

        case K6Ex.await(handle) do
          {:ok, run} ->
            assert kind == :ok
            assert run.manifest["data_state"] == "complete"

          {:error, error} ->
            assert error.kind == kind
            assert error.exit_status == String.to_integer(code)
        end

        for name <- ["waiting", "release"], do: File.rm!(Path.join(context.directory, name))
      end
    end

    test "after the end changes nothing, before and after the await", context do
      {:ok, handle} = start(context, %{})
      assert eventually(fn -> finished?(context) end)
      assert K6Ex.stop(handle) == :ok
      assert {:ok, run} = K6Ex.await(handle)
      assert run.manifest["data_state"] == "complete"
      assert eventually(fn -> not Process.alive?(handle.pid) end)
      assert K6Ex.stop(handle) == :ok
      assert_no_messages()
    end
  end

  describe "await" do
    test "returns what run returns, and mistakes are returned by start", context do
      options = options(context, %{"FAKE_EXIT" => "17"}, [])
      assert {:error, from_run} = K6Ex.run(context.script, options)
      {:ok, handle} = K6Ex.start(context.script, options)
      assert {:error, from_await} = K6Ex.await(handle)

      assert Map.take(from_run, [:kind, :message, :exit_status, :causes]) ==
               Map.take(from_await, [:kind, :message, :exit_status, :causes])

      assert {:error, %Error{field: :timeout}} = K6Ex.start(context.script, timeout: -1)
      assert {:error, %Error{kind: :invalid_specification}} = K6Ex.start(K6Ex.new(""))

      {:ok, missing} = K6Ex.start(context.script <> ".missing", options)
      assert {:error, %Error{kind: :invalid_specification, run: nil}} = K6Ex.await(missing)
    end

    test "can time out and be repeated without stopping the run", context do
      {:ok, handle} = start(context, %{"FAKE_MODE" => "finish"})
      pid = wait_for(context, "waiting")

      assert catch_exit(K6Ex.await(handle, 50)) == {:timeout, {K6Ex, :await, [handle, 50]}}
      assert {:timeout, _} = catch_exit(K6Ex.await(handle, 0))
      assert alive?(pid)
      release(context)
      assert {:ok, run} = K6Ex.await(handle, 20_000)
      assert run.manifest["data_state"] == "complete"
      assert_no_messages()
    end

    test "never loses a result that arrives together with the timeout", context do
      for _ <- 1..5 do
        {:ok, handle} = start(context, %{})
        assert {:ok, %K6Ex.Run{}} = poll(handle)
        assert_no_messages()
      end
    end

    test "a second time returns an error at once", context do
      {:ok, handle} = start(context, %{})
      assert {:ok, _} = K6Ex.await(handle)
      assert {:error, %Error{kind: :already_awaited, run: nil}} = K6Ex.await(handle)
      assert eventually(fn -> not Process.alive?(handle.pid) end)
      assert {:error, %Error{kind: :already_awaited}} = K6Ex.await(handle, 0)
    end

    test "is only for the owner", context do
      {:ok, handle} = start(context, %{})

      error =
        Task.await(Task.async(fn -> assert_raise ArgumentError, fn -> K6Ex.await(handle) end end))

      assert error.message =~ "only the process that started a run can await it"
      assert {:ok, _} = K6Ex.await(handle)
    end

    test "returns an error when the run process crashes, during and before it", context do
      for time <- [:during, :before] do
        {:ok, handle} = start(context, %{"FAKE_MODE" => "wait"})
        pid = wait_for(context, "waiting")
        killer = fn -> Process.exit(handle.pid, :kill) end

        if time == :before do
          killer.()
          assert eventually(fn -> not Process.alive?(handle.pid) end)
        else
          test = self()

          spawn_link(fn ->
            # The owner is waiting once the request has reached the run process.
            assert eventually(fn ->
                     {:messages, messages} = Process.info(handle.pid, :messages)
                     Process.alive?(test) and Enum.any?(messages, &match?({:await, _, _}, &1))
                   end)

            killer.()
          end)
        end

        assert {:error, %Error{kind: :spawn_failure}} = K6Ex.await(handle)
        assert eventually(fn -> not alive?(pid) end)
        assert_no_messages()
        File.rm!(Path.join(context.directory, "waiting"))
      end
    end
  end

  describe "the owner" do
    test "stops k6 when it ends, and the partial run is saved", context do
      {owner, handle} = start_elsewhere(context, %{"FAKE_MODE" => "wait"})
      pid = wait_for(context, "waiting")
      Process.exit(owner, :kill)

      assert eventually(fn -> finished?(context) end)
      [id] = ls(context)
      assert {:ok, run} = Results.open(Path.join(context.options[:results_dir], id))
      assert %{"engine_status" => "cancelled", "data_state" => "partial"} = run.manifest
      assert Enum.count(Results.samples(run)) == 15
      refute alive?(pid)
      assert eventually(fn -> not Process.alive?(handle.pid) end)
    end

    test "prevents k6 from starting when it ends during the version check", context do
      env = %{"FAKE_VERSION_MODE" => "ignore"}
      {owner, handle} = start_elsewhere(context, env, grace_period: 20_000)
      wait_for(context, "version")
      monitor = Process.monitor(owner)
      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^monitor, :process, _, _}, 1_000
      release(context)
      assert eventually(fn -> not Process.alive?(handle.pid) end)
      assert_never_started(context)
    end

    test "gets no messages without await, and the kept result goes with it", context do
      {:ok, handle} = start(context, %{})
      assert eventually(fn -> finished?(context) end)
      assert_no_messages()
      assert Process.alive?(handle.pid)
      assert {:ok, _} = K6Ex.await(handle)

      {owner, handle} = start_elsewhere(context, %{})
      assert eventually(fn -> length(ls(context)) == 2 and finished?(context) end)
      Process.exit(owner, :kill)
      assert eventually(fn -> not Process.alive?(handle.pid) end)
    end
  end

  defp start(context, env, options \\ []),
    do: K6Ex.start(context.script, options(context, Map.new(env), options))

  defp options(context, env, options) do
    context.options |> Keyword.merge(options) |> Keyword.update!(:env, &Map.merge(&1, env))
  end

  defp start_elsewhere(context, env, options \\ []) do
    test = self()

    owner =
      spawn(fn ->
        send(test, {:started, start(context, env, options)})
        Process.sleep(:infinity)
      end)

    assert_receive {:started, {:ok, %Handle{} = handle}}, 1_000
    {owner, handle}
  end

  defp poll(handle) do
    K6Ex.await(handle, 1)
  catch
    :exit, {:timeout, _} -> poll(handle)
  end

  # The fake k6 writes its PID to the file.
  defp wait_for(context, name) do
    path = Path.join(context.directory, name)
    assert eventually(fn -> File.exists?(path) end), "the fake k6 never reached #{name}"
    path |> File.read!() |> String.trim()
  end

  defp release(context), do: File.touch!(Path.join(context.directory, "release"))

  defp assert_never_started(context) do
    refute File.exists?(Path.join(context.directory, "run"))
    refute File.exists?(context.options[:results_dir])
  end

  defp assert_no_messages, do: assert(Process.info(self(), :messages) == {:messages, []})

  defp ls(context) do
    case File.ls(context.options[:results_dir]) do
      {:ok, [_ | _] = ids} -> ids
      _ -> nil
    end
  end

  defp finished?(context) do
    Enum.all?(ls(context) || [""], fn id ->
      path = Path.join([context.options[:results_dir], id, "manifest.json"])

      with {:ok, json} <- File.read(path),
           do: JSON.decode!(json)["data_state"] in ["complete", "partial"],
           else: (_ -> false)
    end)
  end

  defp alive?(pid), do: File.exists?("/proc/" <> pid)

  # The command lines of k6 and its shells contain the test's directory.
  defp processes(id) do
    for path <- Path.wildcard("/proc/[0-9]*/cmdline"),
        {:ok, line} <- [File.read(path)],
        String.contains?(line, id),
        do: line
  end

  defp eventually(predicate, interval \\ 25, attempts \\ 600)
  defp eventually(predicate, _, 0), do: predicate.()

  defp eventually(predicate, interval, attempts) do
    predicate.() ||
      (
        Process.sleep(interval)
        eventually(predicate, interval, attempts - 1)
      )
  end
end
