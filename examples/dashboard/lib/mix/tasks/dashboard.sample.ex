defmodule Mix.Tasks.Dashboard.Sample do
  @shortdoc "Makes runs to look at"
  @moduledoc """
  Makes sample runs in a results directory.

      mix dashboard.sample [--k6] [DIR]

  The default DIR is `.k6ex/runs`. The runs are simulated from fixed seeds by the generator of the
  notebooks: three versions of a shop, of which the last has a slow checkout, stored as JSON and Vortex.
  Imported samples have no verdict.

  With `--k6` it also runs k6 three times for ten seconds against a small server in this process, once with
  a slow page and once with a crossed threshold. These runs have verdicts and can be compared by the gate.
  """
  use Mix.Task

  @impl true
  def run(args) do
    {opts, rest} = OptionParser.parse!(args, strict: [k6: :boolean])
    directory = List.first(rest) || ".k6ex/runs"
    Mix.Task.run("compile")
    {:ok, _} = Application.ensure_all_started([:k6ex, :bandit])
    Code.require_file(Path.expand("../../../../../notebooks/support/demo.exs", __DIR__))

    versions = [
      {"shop 1.0", [seed: 1]},
      {"shop 1.1", [seed: 2, storage: :vortex]},
      {"shop 1.2",
       [seed: 3, storage: :vortex, slower: %{"checkout" => 1.6}, failing: %{"cart" => 0.02}]}
    ]

    for {label, options} <- versions do
      input = Path.join(System.tmp_dir!(), "dashboard-#{System.unique_integer([:positive])}")
      apply(Demo, :write!, [input, [requests: 30_000] ++ options])

      {:ok, run} =
        K6Ex.Results.import(input,
          label: label,
          results_dir: directory,
          storage: options[:storage] || :json
        )

      File.rm!(input)
      Mix.shell().info("#{label}: #{run.path}")
    end

    if opts[:k6], do: real(directory)
  end

  defmodule Target do
    @moduledoc false
    @behaviour Plug
    def init(delay), do: delay

    def call(conn, delay) do
      if conn.request_path == "/reports", do: Process.sleep(delay), else: Process.sleep(5)
      Plug.Conn.send_resp(conn, 200, "ok")
    end
  end

  defp real(directory) do
    for {label, delay, limit} <- [
          {"api main", 20, 100},
          {"api branch", 45, 100},
          {"api strict", 45, 30}
        ] do
      {:ok, server} =
        Bandit.start_link(plug: {Target, delay}, ip: :loopback, port: 0, startup_log: false)

      {:ok, {_, port}} = ThousandIsland.listener_info(server)

      result =
        K6Ex.new("api")
        |> K6Ex.constant(vus: 5, duration: "10s")
        |> K6Ex.threshold("http_req_duration", "p(95)<#{limit}")
        |> K6Ex.get("/items", name: "items")
        |> K6Ex.get("/reports", name: "reports")
        |> K6Ex.run(
          base_url: "http://127.0.0.1:#{port}",
          label: label,
          target_alias: "sample",
          results_dir: directory
        )

      case result do
        {:ok, run} ->
          Mix.shell().info("#{label}: #{run.path}")

        {:error, %{run: %{path: path}}} ->
          Mix.shell().info("#{label}, failed as planned: #{path}")

        {:error, error} ->
          Mix.raise(Exception.message(error))
      end

      Supervisor.stop(server)
    end
  end
end
