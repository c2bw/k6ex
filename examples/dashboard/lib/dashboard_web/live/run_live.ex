defmodule DashboardWeb.RunLive do
  @moduledoc "One run: its summary, how it went over time, and its endpoints."
  use DashboardWeb, :live_view

  @charts [
    latency: {"Response time", "ms"},
    throughput: {"Throughput", "requests/s"},
    failures: {"Failed requests", "%"},
    users: {"Virtual users", "users"},
    dropped: {"Dropped iterations", "iterations"}
  ]

  @impl true
  def mount(%{"source" => source, "id" => id}, _, socket) do
    reference = source <> "/" <> id

    {:ok,
     socket
     |> assign(
       page_title: "Run",
       reference: reference,
       results: %{},
       charts: @charts,
       run: nil,
       windows: [],
       window: nil,
       endpoint: nil
     )
     |> load(:run, fn -> Runs.open(reference) end)}
  end

  @impl true
  def handle_params(params, _, socket) do
    endpoint = if params["endpoint"] in [nil, ""], do: nil, else: params["endpoint"]
    {:noreply, socket |> assign(endpoint: endpoint, wanted: params["window"]) |> charts()}
  end

  @impl true
  def handle_event("filter", params, socket) do
    query = params |> Map.take(["endpoint", "window"]) |> URI.encode_query()
    {:noreply, push_patch(socket, to: "/runs/#{socket.assigns.reference}?#{query}")}
  end

  def handle_event("download", _, socket) do
    reference = socket.assigns.reference
    {:noreply, load(socket, :run, fn -> Runs.open(reference, download: true) end)}
  end

  @impl true
  def handle_async(:run, {:ok, {:ok, run}}, socket) do
    {:noreply,
     socket
     |> store(:run, {:ok, {:ok, true}})
     |> assign(run: run, page_title: title(run.manifest, run.id))
     |> load(:summary, fn -> K6Ex.Summary.build(run) end)
     |> charts()}
  end

  def handle_async(key, result, socket), do: {:noreply, store(socket, key, result)}

  defp charts(%{assigns: %{run: nil}} = socket), do: socket

  defp charts(%{assigns: %{run: run, endpoint: endpoint}} = socket) do
    {default, windows} = Queries.windows([run])
    window = Enum.find(windows, default, &(Integer.to_string(&1) == socket.assigns.wanted))
    socket = assign(socket, windows: windows, window: window)

    if Runs.readable?(run) do
      Enum.reduce(@charts, socket, fn {chart, _}, socket ->
        load(socket, chart, fn -> Queries.series(run, chart, endpoint, window) end)
      end)
      |> load(:distribution, fn -> Queries.distribution([{"requests", run}], endpoint) end)
    else
      socket
    end
  end

  defp names({:ok, summary}), do: Enum.map(summary["endpoints"], & &1["name"]) -- ["(other)"]
  defp names(_), do: []

  @impl true
  def render(assigns) do
    ~H"""
    <.result :let={_} result={@results[:run]} label="Run">
      <div class="head">
        <h1>{title(@run.manifest, @run.id)}</h1>
        <.link navigate={"/?" <> URI.encode_query(baseline: @reference)}>Compare with another run</.link>
      </div>
      <p class="facts">
        {Format.time(@run.manifest["started_at"] || @run.manifest["created_at"])}
        <span :if={@run.manifest["target_alias"]}>· {@run.manifest["target_alias"]}</span>
        <span :if={@run.manifest["source_revision"]}>· revision <code>{@run.manifest["source_revision"]}</code></span>
        <span :if={@run.manifest["k6_version"]}>· k6 {@run.manifest["k6_version"]}</span>
        · {@run.manifest["storage"]["id"]} samples · <code>{@run.id}</code>
      </p>

      <.result :let={summary} result={@results[:summary]} label="Summary">
        <p>
          <.verdict verdict={summary["verdict"]["status"]} /> <.data_state state={summary["data_state"]} />
          <span :if={summary["verdict"]["status"] == "inconclusive"}>
            {if summary["engine_status"] == "unknown", do: "Imported samples do not say whether the test succeeded.", else: "The run did not finish (#{summary["engine_status"]})."}
          </span>
          <span :for={t <- summary["failed_thresholds"] || []}>Threshold crossed: <code>{t["metric"]} {t["expression"]}</code> </span>
        </p>
        <p :if={summary["data_state"] not in ["complete"]} class="info">
          Samples are missing, so every number below covers only a part of the test.
        </p>
        <dl class="tiles">
          <.tile label="Requests" value={Format.number(summary["requests"]["count"])} note={summary["requests"]["per_second"] && "#{Format.number(summary["requests"]["per_second"])}/s"} />
          <.tile label="Failed requests" value={Format.percent(summary["requests"]["failed_rate"])} note={"#{Format.number(summary["requests"]["failures"])} requests"} />
          <.tile label="Median" value={Format.ms(summary["latency_ms"]["p50"])} />
          <.tile label="p95" value={Format.ms(summary["latency_ms"]["p95"])} />
          <.tile label="p99" value={Format.ms(summary["latency_ms"]["p99"])} />
          <.tile label="Checks" value={"#{Format.number(summary["checks"]["passed"])} passed"} note={"#{Format.number(summary["checks"]["failed"])} failed"} />
          <.tile label="Dropped iterations" value={Format.number(summary["dropped_iterations"] || 0)} />
        </dl>
        <p class="notes"><.method quantiles={summary["quantiles"]["http"]} /></p>
      </.result>

      <div :if={not Runs.readable?(@run)} class="info">
        The samples of this run are JSON in object storage and must be downloaded for charts. They have
        {Format.bytes(@run.manifest["publication"]["files"]["samples"]["bytes"])}.
        <button phx-click="download" phx-disable-with="Downloading…">Download</button>
      </div>

      <section :if={Runs.readable?(@run)}>
        <.filters endpoints={names(@results[:summary])} endpoint={@endpoint} windows={@windows} window={@window} />
        <p :if={@endpoint} class="notes">Virtual users and dropped iterations belong to the whole test.</p>
        <div class="grid">
          <.result :let={data} :for={{key, {title, unit}} <- @charts} result={@results[key]} label={title}>
            <.line_chart :if={data} id={"chart-#{key}"} title={title} unit={unit} data={data} />
          </.result>
          <.result :let={data} result={@results[:distribution]} label="Distribution">
            <.distribution_chart id="chart-distribution" title="Distribution of response times" data={data} />
          </.result>
        </div>
      </section>

      <.result :let={summary} result={@results[:summary]} label="Endpoints">
        <section :if={summary["endpoints"] != []}>
          <h2>Endpoints</h2>
          <div class="scroll">
            <table>
              <thead>
                <tr><th scope="col">Name</th><th :for={h <- ~w(Requests Failed Median p95 p99 Maximum)} scope="col" class="n">{h}</th></tr>
              </thead>
              <tbody>
                <tr :for={e <- summary["endpoints"]}>
                  <td>{e["name"]}</td>
                  <td class="n">{Format.number(e["count"])}</td>
                  <td class="n">{Format.percent(e["failed_rate"])}</td>
                  <td :for={k <- ~w(p50 p95 p99 max)} class="n">{Format.ms(e["latency_ms"][k])}</td>
                </tr>
              </tbody>
            </table>
          </div>
        </section>
        <section :if={summary["application"]}>
          <h2>In the application</h2>
          <div class="scroll">
            <table>
              <thead>
                <tr><th scope="col">Operation</th><th :for={h <- ["Calls", "Mean", "p95", "Queries per call", "In queries per call"]} scope="col" class="n">{h}</th></tr>
              </thead>
              <tbody>
                <tr :for={o <- summary["application"]["operations"]}>
                  <td>{o["name"]}</td>
                  <td class="n">{Format.number(o["count"])}</td>
                  <td class="n">{Format.ms(o["mean_ms"])}</td>
                  <td class="n">{Format.ms(o["p95_ms"])}</td>
                  <td class="n">{Format.number(o["queries_per_call"])}</td>
                  <td class="n">{Format.ms(o["query_ms_per_call"])}</td>
                </tr>
              </tbody>
            </table>
          </div>
        </section>
      </.result>
    </.result>
    """
  end
end
