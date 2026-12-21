defmodule K6Ex.ExUnit do
  @moduledoc """
  Runs load tests from ExUnit against an application in the same VM.

      defmodule MyApp.LoadTest do
        use ExUnit.Case, async: false
        import K6Ex.ExUnit

        @moduletag :load
        @moduletag timeout: 120_000

        test "the home page stays fast" do
          test =
            K6Ex.new("home")
            |> K6Ex.constant(vus: 5, duration: "10s")
            |> K6Ex.threshold("http_req_duration", "p(95)<200")
            |> K6Ex.get("/", name: "home")
            |> K6Ex.check("available", status: 200)

          assert_load(test, server: MyAppWeb.Endpoint)
        end
      end

  Exclude the tag by default with `ExUnit.start(exclude: [:load])` and run them
  with `mix test --only load`.

  With Ecto's SQL sandbox, requests run in other processes, so check out a
  shared connection: `Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)`.
  One shared connection limits throughput. Results also include the cost of k6
  and the application sharing a machine, so compare them only with similar runs.
  """

  alias K6Ex.{Error, Run, Summary}

  @compile {:no_warn_undefined, [Bandit, ThousandIsland, Plug.Cowboy, :ranch]}

  @doc """
  Serves a Phoenix endpoint or any plug on a free loopback port and calls `fun`
  with its base URL. The server stops when `fun` returns or raises.

  Needs Bandit or Plug.Cowboy. A Phoenix endpoint must already be started, as it
  is in a normal test suite, but needs no `server: true`.
  """
  @spec with_server(module() | {module(), term()}, (String.t() -> result)) :: result
        when result: term()
  def with_server(plug, fun) when is_function(fun, 1) do
    {port, stop} = start_server(plug)

    try do
      fun.("http://127.0.0.1:#{port}")
    after
      stop.()
    end
  end

  @doc """
  Runs a workload and fails the test with a readable summary unless k6 succeeds,
  every threshold passes and every check passes. Returns the run.

  Accepts the options of `K6Ex.run/2`, and:

    * `:server` - a Phoenix endpoint or plug to serve during the run. Without it,
      give a `:base_url`
    * `:telemetry` - record what the application did, see `K6Ex.Telemetry`.
      `true` by default with `:server`
    * `:allow_failed_checks` - leave checks to thresholds, `false` by default
  """
  @spec assert_load(K6Ex.workload() | Path.t(), keyword()) :: Run.t()
  def assert_load(workload, options) do
    {server, options} = Keyword.pop(options, :server)
    {allow_failed_checks, options} = Keyword.pop(options, :allow_failed_checks, false)

    # The application runs here, so its telemetry can explain the results.
    options = Keyword.put_new(options, :telemetry, server != nil)

    result =
      if server,
        do: with_server(server, &K6Ex.run(workload, Keyword.put(options, :base_url, &1))),
        else: K6Ex.run(workload, options)

    case result do
      {:ok, run} -> verify(run, allow_failed_checks)
      {:error, %Error{} = error} -> fail(error.message, error.run)
    end
  end

  defp verify(run, allow_failed_checks) do
    case Summary.build(run) do
      {:ok, summary} ->
        case K6Ex.Verdict.checks(summary, allow_failed_checks) do
          nil -> run
          reason -> fail(reason, run)
        end

      {:error, error} ->
        fail(error.message, run)
    end
  end

  defp fail(message, run) do
    details =
      with %Run{} <- run, {:ok, summary} <- Summary.build(run) do
        "\n\n" <> Summary.text(summary) <> "\n\nRun #{run.path}"
      else
        nil -> ""
        _ -> "\n\nRun #{run.path}"
      end

    raise ExUnit.AssertionError, message: "Load test failed: " <> message <> details
  end

  defp start_server(plug) do
    cond do
      Code.ensure_loaded?(Bandit) ->
        {:ok, _} = Application.ensure_all_started(:bandit)

        {:ok, server} =
          Bandit.start_link(plug: plug, ip: :loopback, port: 0, startup_log: false)

        {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
        {port, fn -> Supervisor.stop(server) end}

      Code.ensure_loaded?(Plug.Cowboy) ->
        {:ok, _} = Application.ensure_all_started(:plug_cowboy)
        ref = Module.concat(__MODULE__, "Server#{System.unique_integer([:positive])}")
        {module, options} = if is_tuple(plug), do: plug, else: {plug, []}
        {:ok, _} = Plug.Cowboy.http(module, options, ref: ref, port: 0, ip: {127, 0, 0, 1})
        {:ranch.get_port(ref), fn -> Plug.Cowboy.shutdown(ref) end}

      true ->
        raise ArgumentError, "serving a plug needs the :bandit or :plug_cowboy dependency"
    end
  end
end
