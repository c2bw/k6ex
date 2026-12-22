defmodule DashboardWeb.RunsLive do
  @moduledoc "The runs of a source, newest first."
  use DashboardWeb, :live_view

  @page 25

  @impl true
  def mount(_, _, socket),
    do:
      {:ok,
       assign(socket, page_title: "Runs", results: %{}, source: nil, sources: Runs.sources())}

  @impl true
  def handle_params(params, _, socket) do
    source = params["source"] || "0"
    changed? = source != socket.assigns.source

    socket =
      assign(socket,
        source: source,
        search: params["search"] || "",
        baseline: params["baseline"],
        page: page(params["page"])
      )

    {:noreply, if(changed?, do: reload(socket), else: socket)}
  end

  @impl true
  def handle_event("search", params, socket) do
    {:noreply,
     push_patch(socket,
       to: address(socket.assigns, search: params["search"], source: params["source"], page: 1)
     )}
  end

  def handle_event("reload", _, socket), do: {:noreply, reload(socket)}

  @impl true
  def handle_async(key, result, socket), do: {:noreply, store(socket, key, result)}

  defp reload(socket) do
    source = socket.assigns.source
    load(socket, :runs, fn -> Runs.list(source) end)
  end

  defp page(text) do
    case Integer.parse(text || "") do
      {n, ""} when n > 0 -> n
      _ -> 1
    end
  end

  defp address(assigns, changes) do
    params =
      assigns
      |> Map.take([:source, :search, :baseline, :page])
      |> Map.merge(Map.new(changes))
      |> Enum.reject(fn {key, value} ->
        value in [nil, ""] or {key, value} in [page: 1, source: "0"]
      end)

    "/?" <> URI.encode_query(params)
  end

  defp select(runs, search, page) do
    words = search |> String.downcase() |> String.split()

    found =
      Enum.filter(runs, fn run ->
        text =
          [run["label"], run["id"], run["target_alias"], run["source_revision"], run["verdict"]]
          |> Enum.join(" ")
          |> String.downcase()

        Enum.all?(words, &String.contains?(text, &1))
      end)

    pages = max(ceil(length(found) / @page), 1)
    page = min(page, pages)

    %{
      runs: Enum.slice(found, (page - 1) * @page, @page),
      found: length(found),
      pages: pages,
      page: page
    }
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="head">
      <h1>Runs</h1>
      <form id="search" phx-change="search" phx-submit="search" class="filters">
        <label :if={length(@sources) > 1}>
          Source
          <select name="source">
            <option :for={{name, i} <- Enum.with_index(@sources)} value={i} selected={"#{i}" == @source}>{name}</option>
          </select>
        </label>
        <label>Search <input type="search" name="search" value={@search} phx-debounce="200" placeholder="Label, ID, revision, verdict" /></label>
        <button type="button" phx-click="reload">Reload</button>
      </form>
    </div>
    <.result :let={runs} result={@results[:runs]} label="Runs">
      <% view = select(runs, @search, @page) %>
      <p :if={@baseline} class="info">
        Baseline: <strong>{baseline(runs, @source, @baseline)}</strong>. Choose a run to compare with it.
        <.link patch={address(assigns, baseline: nil)}>Clear</.link>
      </p>
      <p :if={runs == []} class="empty">
        No runs in <code>{Enum.at(@sources, String.to_integer(@source))}</code>. Record one with <code>mix k6ex.run</code>, make sample
        data with <code>mix dashboard.sample</code>, or set <code>K6EX_RESULTS</code> to another directory.
      </p>
      <p :if={runs != [] and view.runs == []} class="empty">No run matches “{@search}”.</p>
      <div :if={view.runs != []} class="scroll">
        <table class="runs">
          <thead>
            <tr>
              <th scope="col">Run</th><th scope="col">Verdict</th><th scope="col">Recorded</th>
              <th scope="col" class="n">Duration</th><th scope="col" class="n">Requests/s</th>
              <th scope="col" class="n">Samples</th><th scope="col">Storage</th><th scope="col">Compare</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={run <- view.runs} id={"run-" <> Runs.id(run)}>
              <% reference = @source <> "/" <> Runs.id(run) %>
              <%= if run["problem"] do %>
                <td>{title(run, run["id"])}</td>
                <td colspan="7"><span class="badge warn">! Cannot be read</span> {problem(run["problem"])}</td>
              <% else %>
                <td>
                  <.link navigate={"/runs/" <> reference}>{title(run, run["id"])}</.link>
                  <small>{[run["target_alias"], run["source_revision"] && String.slice(run["source_revision"], 0, 10)] |> Enum.reject(&is_nil/1) |> Enum.join(" · ")}</small>
                </td>
                <td><.verdict verdict={run["verdict"]} /> <.data_state state={run["data_state"]} /></td>
                <td>{Format.time(run["created_at"])}</td>
                <td class="n">{Format.duration(run["duration_ms"])}</td>
                <td class="n">{Format.number(run["requests_per_second"])}</td>
                <td class="n">{Format.number(run["sample_count"])}</td>
                <td>{run["storage"]}</td>
                <td>
                  <%= cond do %>
                    <% reference == @baseline -> %>
                      <strong>Baseline</strong>
                    <% @baseline -> %>
                      <.link navigate={"/compare?" <> URI.encode_query(baseline: @baseline, run: reference)}>Compare</.link>
                    <% true -> %>
                      <.link patch={address(assigns, baseline: reference)}>Use as baseline</.link>
                  <% end %>
                </td>
              <% end %>
            </tr>
          </tbody>
        </table>
      </div>
      <nav :if={view.pages > 1} class="pages" aria-label="Pages">
        <.link :if={view.page > 1} patch={address(assigns, page: view.page - 1)}>Newer</.link>
        <span>Page {view.page} of {view.pages}, {Format.number(view.found)} runs</span>
        <.link :if={view.page < view.pages} patch={address(assigns, page: view.page + 1)}>Older</.link>
      </nav>
    </.result>
    """
  end

  defp baseline(runs, source, reference) do
    case Enum.find(runs, &(source <> "/" <> Runs.id(&1) == reference)) do
      nil -> reference
      run -> title(run, run["id"])
    end
  end

  defp problem("incomplete_publication"),
    do: "Its upload was interrupted. Publish it again to complete it."

  defp problem("incompatible_schema"), do: "It was saved by another version of k6ex."
  defp problem(_), do: "Its manifest is missing or damaged."
end
