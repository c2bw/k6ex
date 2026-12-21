defmodule K6Ex.RunnerRealTest do
  use ExUnit.Case, async: true

  alias K6Ex.{Error, Results, Runner}

  @moduletag :real_k6

  test "runs a sibling import, preserves a custom summary, and retains threshold failures" do
    directory =
      Path.join(System.tmp_dir!(), "k6 real, " <> Base.url_encode64(:crypto.strong_rand_bytes(8)))

    File.mkdir!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)

    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    on_exit(fn -> :gen_tcp.close(listener) end)
    {:ok, port} = :inet.port(listener)
    server = Task.async(fn -> Enum.map(1..2, fn _ -> respond(listener) end) end)

    File.write!(Path.join(directory, "helper.js"), "export const route = '/checkout';\n")
    script = Path.join(directory, "checkout.js")

    File.write!(script, """
    import http from 'k6/http';
    import { check } from 'k6';
    import { route } from './helper.js';

    export const options = {
      vus: 1,
      iterations: 1,
      thresholds: __ENV.USE_THRESHOLD === '1' ? {checks: ['rate==1']} : {},
    };

    export default function () {
      const response = http.get(__ENV.BASE_URL + route, { tags: { name: 'checkout' } });
      check(response, { 'created': (res) => res.status === 201 });
    }

    export function handleSummary() { return { 'custom.json': '{"preserved":true}' }; }
    """)

    options = [
      base_url: "http://127.0.0.1:#{port}",
      results_dir: Path.join(directory, "runs"),
      timeout: 10_000
    ]

    assert {:ok, run} = Runner.run(script, options)
    assert run.manifest["engine_status"] == "succeeded"
    assert [sample] = Enum.to_list(Results.samples(run, metric: "checks"))
    assert sample.value == 0
    assert File.read!(Path.join(directory, "custom.json")) == ~s({"preserved":true})

    options = Keyword.put(options, :env, %{"USE_THRESHOLD" => "1"})

    assert {:error, %Error{kind: :threshold_failed, exit_status: 99, run: failed}} =
             Runner.run(script, options)

    assert failed.manifest["threshold_verdict"] == "failed"
    assert {:ok, reopened} = Results.open(failed.path)

    assert [%{tags: %{"name" => "checkout"}}] =
             Enum.to_list(
               Results.samples(reopened, metric: "http_reqs", tags: %{"name" => "checkout"})
             )

    assert Task.await(server) == ["GET /checkout HTTP/1.1", "GET /checkout HTTP/1.1"]
  end

  @tag :tmp_dir
  test "a load override replaces script scenarios and lets the comparison gate pass", %{
    tmp_dir: directory
  } do
    script = Path.join(directory, "scenarios.js")

    File.write!(script, """
    import { sleep } from 'k6';
    export const options = {
      scenarios: { once: { executor: 'per-vu-iterations', vus: 1, iterations: 1, exec: 'once' } },
    };
    export function once() {}
    export default function () { sleep(0.1); }
    """)

    options = [
      results_dir: Path.join(directory, "runs"),
      target_alias: "local",
      timeout: 15_000,
      vus: 3,
      duration: "1s"
    ]

    [base, next] =
      1..2
      |> Enum.map(fn _ -> Task.async(fn -> K6Ex.run(script, options) end) end)
      |> Task.await_many(20_000)
      |> Enum.map(fn {:ok, run} -> run end)

    assert base |> Results.samples(metric: "vus_max") |> Enum.any?(&(&1.value == 3))
    assert base |> Results.samples(metric: "iterations") |> Enum.count() > 3

    assert {:ok, %{"policy" => %{"status" => "passed"}}} =
             K6Ex.Compare.compare(base, next,
               metric: "iterations",
               window: {0, 10_000_000_000},
               policy: %{direction: :higher, max_regression_percent: 90, min_samples: 1}
             )
  end

  test "a real k6 timeout keeps the engine exit code and its emitted metrics" do
    directory =
      Path.join(
        System.tmp_dir!(),
        "k6 timeout " <> Base.url_encode64(:crypto.strong_rand_bytes(8))
      )

    File.mkdir!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)
    script = Path.join(directory, "slow.js")

    File.write!(script, """
    import { sleep } from 'k6';
    import { Counter } from 'k6/metrics';
    const started = new Counter('started');
    export const options = { vus: 1, duration: '30s' };
    export default function () {
      started.add(1);
      sleep(30);
    }
    """)

    options = [results_dir: Path.join(directory, "runs"), timeout: 1_500, grace_period: 2_000]

    assert {:error, %Error{kind: :timeout, exit_status: 105, run: run}} =
             Runner.run(script, options)

    assert run.manifest["engine_status"] == "timed_out"
    assert run.manifest["data_state"] == "partial"
    assert [%{value: 1}] = Enum.to_list(Results.samples(run, metric: "started"))
  end

  @tag :tmp_dir
  test "a stopped run ends early and keeps the samples written so far", %{tmp_dir: directory} do
    script = Path.join(directory, "long.js")

    File.write!(script, """
    import { sleep } from 'k6';
    import { Counter } from 'k6/metrics';
    const started = new Counter('started');
    export const options = {
      vus: 2,
      duration: '60s',
      thresholds: { started: ['count<1'] },
    };
    export default function () {
      started.add(1);
      sleep(0.1);
    }
    """)

    test = self()
    results = Path.join(directory, "runs")
    options = [results_dir: results, on_progress: &send(test, {:progress, &1})]
    assert {:ok, handle} = K6Ex.start(script, options)
    # The samples of k6 reach the file about once a second.
    assert_receive {:progress, %{vus: 2, iterations: iterations}} when iterations > 0, 15_000
    Process.sleep(1_500)

    [id] = File.ls!(results)
    assert processes(id) != []
    assert K6Ex.stop(handle) == :ok
    assert {:error, %Error{kind: :cancelled, exit_status: 105, run: run}} = K6Ex.await(handle)

    assert run.manifest["engine_status"] == "cancelled"
    assert run.manifest["data_state"] == "partial"
    assert run.manifest["duration_ms"] in 1_500..30_000
    assert {:ok, reopened} = Results.open(run.path)
    assert Enum.count(Results.samples(reopened, metric: "started")) > 10
    assert {:ok, %{"iterations" => count}} = K6Ex.Summary.build(reopened)
    assert count > 10
    assert processes(id) == []
  end

  @tag :tmp_dir
  test "a script sees a secret of the application only when it inherits the environment", %{
    tmp_dir: directory
  } do
    name = "K6EX_SECRET_" <> Base.encode16(:crypto.strong_rand_bytes(4))
    System.put_env(name, "hidden")
    on_exit(fn -> System.delete_env(name) end)
    script = Path.join(directory, "secret.js")

    File.write!(script, """
    import { Counter } from 'k6/metrics';
    const seen = new Counter('seen');
    export const options = { vus: 1, iterations: 1 };
    export default function () {
      seen.add(1, {
        secret: String(__ENV.#{name}),
        names: Object.keys(__ENV).filter((name) => name.startsWith('K6EX_SECRET_')).join(),
        given: String(__ENV.GIVEN),
        url: String(__ENV.BASE_URL),
      });
    }
    """)

    seen = fn options ->
      options =
        [
          results_dir: Path.join(directory, "runs"),
          timeout: 15_000,
          base_url: "http://localhost:1",
          env: %{"GIVEN" => "yes"}
        ] ++ options

      assert {:ok, run} = K6Ex.run(script, options)
      assert [%{tags: tags}] = Enum.to_list(Results.samples(run, metric: "seen"))
      tags
    end

    assert %{"secret" => "hidden", "given" => "yes"} = seen.([])

    assert %{
             "secret" => "undefined",
             "names" => "",
             "given" => "yes",
             "url" => "http://localhost:1"
           } = seen.(inherit_env: false)
  end

  # The run directory is in the command lines of k6 and its shell.
  defp processes(id) do
    {lines, _} = System.cmd("ps", ["-A", "-ww", "-o", "args="])
    lines |> String.split("\n") |> Enum.filter(&String.contains?(&1, id))
  end

  defp respond(listener) do
    {:ok, socket} = :gen_tcp.accept(listener, 10_000)
    {:ok, request_line} = read_request(socket, "")

    :ok =
      :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK")

    :ok = :gen_tcp.close(socket)
    request_line
  end

  defp read_request(socket, contents) do
    if String.contains?(contents, "\r\n\r\n") do
      {:ok, contents |> String.split("\r\n", parts: 2) |> hd()}
    else
      case :gen_tcp.recv(socket, 0, 2_000) do
        {:ok, chunk} -> read_request(socket, contents <> chunk)
        error -> error
      end
    end
  end
end
