defmodule DashboardWeb.CompareLive do
  @moduledoc "A run next to its baseline, with the regression gate of `K6Ex.Report`."
  use DashboardWeb, :live_view

  @impl true
  def mount(params, _, socket) do
    {baseline, run} = references = {params["baseline"], params["run"]}

    {:ok,
     socket
     |> assign(
       page_title: "Comparison",
       references: references,
       results: %{},
       runs: nil,
       windows: [],
       window: nil,
       endpoint: nil,
       limit: 10
     )
     |> load(:runs, fn ->
       with {:ok, baseline} <- Runs.open(baseline),
            {:ok, run} <- Runs.open(run),
            do: {:ok, {baseline, run}}
     end)}
  end

  @impl true
  def handle_params(params, _, socket) do
    limit =
      case Integer.parse(params["limit"] || "") do
        {n, ""} when n in 0..1000 -> n
        _ -> 10
      end

    before = socket.assigns.limit
    endpoint = if params["endpoint"] in [nil, ""], do: nil, else: params["endpoint"]
    socket = assign(socket, endpoint: endpoint, wanted: params["window"], limit: limit)
    {:noreply, socket |> then(&if(limit != before, do: report(&1), else: &1)) |> charts()}
  end

  @impl true
  def handle_event("filter", params, socket), do: {:noreply, patch(socket, params)}
  def handle_event("limit", params, socket), do: {:noreply, patch(socket, params)}

  defp patch(socket, changes) do
    {baseline, run} = socket.assigns.references

    current = %{
      "baseline" => baseline,
      "run" => run,
      "endpoint" => socket.assigns.endpoint || "",
      "window" => socket.assigns.window,
      "limit" => socket.assigns.limit
    }

    params = Map.merge(current, Map.take(changes, ["endpoint", "window", "limit"]))
    push_patch(socket, to: "/compare?" <> URI.encode_query(params))
  end

  @impl true
  def handle_async(:runs, {:ok, {:ok, runs}}, socket) do
    {:noreply,
     socket |> store(:runs, {:ok, {:ok, true}}) |> assign(runs: runs) |> report() |> charts()}
  end

  def handle_async(key, result, socket), do: {:noreply, store(socket, key, result)}

  defp report(%{assigns: %{runs: nil}} = socket), do: socket

  defp report(%{assigns: %{runs: {baseline, run}, limit: limit}} = socket) do
    load(socket, :report, fn ->
      K6Ex.Report.build(run, baseline: baseline, max_regression_percent: limit)
    end)
  end

  defp charts(%{assigns: %{runs: nil}} = socket), do: socket

  defp charts(%{assigns: %{runs: {baseline, run}}} = socket) do
    {default, windows} = Queries.windows([baseline, run])
    window = Enum.find(windows, default, &(Integer.to_string(&1) == socket.assigns.wanted))

    socket = assign(socket, windows: windows, window: window)
    if Runs.readable?(baseline) and Runs.readable?(run), do: load_charts(socket), else: socket
  end

  defp load_charts(
         %{assigns: %{runs: {baseline, run}, endpoint: endpoint, window: window}} = socket
       ) do
    socket
    |> load(:latency, fn -> Queries.compare(baseline, run, endpoint, window) end)
    |> load(:distribution, fn ->
      Queries.distribution([{"baseline", baseline}, {"this run", run}], endpoint)
    end)
  end

  defp names({:ok, report}),
    do: Enum.map(report["comparison"]["endpoints"], & &1["name"]) -- ["(other)"]

  defp names(_), do: []

  @impl true
  def render(assigns) do
    ~H"""
    <h1>Comparison</h1>
    <.result :let={_} result={@results[:runs]} label="Runs">
      <% {baseline, run} = @runs %>
      <% {baseline_ref, run_ref} = @references %>
      <p class="facts">
        Baseline <.link navigate={"/runs/" <> baseline_ref}>{title(baseline.manifest, baseline.id)}</.link>
        ({Format.time(baseline.manifest["created_at"])}), this run <.link navigate={"/runs/" <> run_ref}>{title(run.manifest, run.id)}</.link>
        ({Format.time(run.manifest["created_at"])})
        · <.link navigate={"/compare?" <> URI.encode_query(baseline: run_ref, run: baseline_ref)}>Swap</.link>
      </p>

      <form id="limit" phx-change="limit" phx-submit="limit" class="filters">
        <label>p95 may grow by at most <input type="number" name="limit" min="0" max="1000" value={@limit} phx-debounce="400" /> %</label>
      </form>
      <.result :let={report} result={@results[:report]} label="Report">
        <p><.verdict verdict={report["gate"]["status"]} /> {explain(report["gate"])}</p>
        <ul :if={report["gate"]["reasons"] != []} class="reasons">
          <li :for={reason <- report["gate"]["reasons"]}>{reason}</li>
        </ul>
        <div class="scroll">
          <table>
            <thead>
              <tr>
                <th scope="col">p95 of</th><th scope="col" class="n">Baseline</th><th scope="col" class="n">This run</th>
                <th scope="col" class="n">Difference</th><th scope="col" class="n">Change</th><th scope="col" class="n">Requests</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={row <- [report["comparison"]["overall"] | report["comparison"]["endpoints"]] |> Enum.reject(&is_nil/1)}>
                <td>{row["name"]}</td>
                <td class="n">{Format.ms(row["baseline_p95_ms"])}</td>
                <td class="n">{Format.ms(row["candidate_p95_ms"])}</td>
                <td class="n">{signed(row["delta_ms"])}</td>
                <td class="n">{Format.change(row["percent"])}</td>
                <td class="n">{Format.number(row["baseline_count"])} / {Format.number(row["candidate_count"])}</td>
              </tr>
              <tr>
                <td>Failed requests</td>
                <td class="n">{Format.percent(report["comparison"]["error_rate"]["baseline"])}</td>
                <td class="n">{Format.percent(report["comparison"]["error_rate"]["candidate"])}</td>
                <td class="n">{points(report["comparison"]["error_rate"]["points"])}</td>
                <td></td><td></td>
              </tr>
            </tbody>
          </table>
        </div>
        <p :if={report["comparison"]["missing_endpoints"] != []} class="info">Only in the baseline: {Enum.join(report["comparison"]["missing_endpoints"], ", ")}</p>
        <p :if={report["comparison"]["new_endpoints"] != []} class="info">Only in this run: {Enum.join(report["comparison"]["new_endpoints"], ", ")}</p>
      </.result>

      <p :for={{name, reference, run} <- [{"baseline", baseline_ref, baseline}, {"compared run", run_ref, run}]} :if={not Runs.readable?(run)} class="info">
        The charts need the samples of the {name}, which are JSON in object storage. Download them on
        <.link navigate={"/runs/" <> reference}>its page</.link> and come back.
      </p>
      <section :if={Runs.readable?(baseline) and Runs.readable?(run)}>
        <.filters endpoints={names(@results[:report])} endpoint={@endpoint} windows={@windows} window={@window} />
        <div class="grid">
          <.result :let={data} result={@results[:latency]} label="Response time">
            <.line_chart id="chart-latency" title="Response time, p95" unit="ms" data={data} />
          </.result>
          <.result :let={data} result={@results[:distribution]} label="Distribution">
            <.distribution_chart id="chart-distribution" title="Distribution of response times" data={data} />
          </.result>
        </div>
        <p class="notes">Both runs start at 0:00. A line ends where its run has no samples.</p>
      </section>
    </.result>
    """
  end

  defp explain(%{"status" => "passed"}), do: "No regression beyond the limit."
  defp explain(%{"status" => "failed"}), do: "Slower or less reliable than the limit allows."

  defp explain(%{"status" => "incompatible"}),
    do:
      "The runs were not made under the same conditions, or do not record them. Read the numbers with care."

  defp explain(_), do: "There are too few requests to decide."

  defp signed(nil), do: "–"
  defp signed(ms) when ms < 0, do: "−" <> Format.ms(-ms)
  defp signed(ms), do: "+" <> Format.ms(ms)

  defp points(nil), do: "–"
  defp points(n), do: "#{if n >= 0, do: "+", else: "−"}#{Format.number(abs(n))} points"
end
