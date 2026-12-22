defmodule DashboardWeb.Components do
  @moduledoc false
  use Phoenix.Component
  alias DashboardWeb.Format

  def root(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <meta name="csrf-token" content={Plug.CSRFProtection.get_csrf_token()} />
        <.live_title default="Runs" suffix=" · k6ex">{assigns[:page_title]}</.live_title>
        <link rel="icon" href="data:," />
        <link rel="stylesheet" href="/app.css" />
        <script defer src="/js/phoenix.min.js"></script>
        <script defer src="/js/phoenix_live_view.min.js"></script>
        <script defer src="/app.js"></script>
      </head>
      <body>{@inner_content}</body>
    </html>
    """
  end

  def app(assigns) do
    ~H"""
    <header class="top"><.link navigate="/">k6ex runs</.link></header>
    <main>{@inner_content}</main>
    """
  end

  @doc "Waits for, reports or shows the result of a query."
  attr(:result, :any, required: true)
  attr(:label, :string, required: true)
  slot(:inner_block, required: true)

  def result(assigns) do
    ~H"""
    <%= case @result do %>
      <% {:ok, value} -> %>
        {render_slot(@inner_block, value)}
      <% {:error, message} -> %>
        <div class="problem" role="alert"><strong>{@label} not available.</strong> {message}</div>
      <% _ -> %>
        <div class="loading" role="status">Loading {String.downcase(@label)}…</div>
    <% end %>
    """
  end

  @doc "The verdict of the run. A failed test and missing data are different things."
  attr(:verdict, :string, required: true)

  def verdict(assigns) do
    {class, icon, text} =
      case assigns.verdict do
        "passed" -> {"good", "✓", "Passed"}
        "failed" -> {"bad", "✕", "Failed"}
        "incompatible" -> {"warn", "!", "Not comparable"}
        "insufficient" -> {"warn", "!", "Not enough data"}
        _ -> {"neutral", "?", "No verdict"}
      end

    assigns = assign(assigns, class: class, icon: icon, text: text)

    ~H"""
    <span class={["badge", @class]}><span aria-hidden="true">{@icon}</span> {@text}</span>
    """
  end

  attr(:state, :string, required: true)

  def data_state(%{state: "complete"} = assigns), do: ~H""

  def data_state(assigns) do
    ~H"""
    <span class="badge warn"><span aria-hidden="true">!</span> Samples {String.replace(@state, "_", " ")}</span>
    """
  end

  @doc "Says how percentiles were calculated."
  attr(:quantiles, :map, required: true)

  def method(%{quantiles: %{"method" => "approximate"}} = assigns) do
    ~H"""
    <span class="method">
      ≈ Approximate percentiles, within {Format.percent(@quantiles["accuracy"]["relative"])}, from {Format.number(
        @quantiles["samples"]
      )} samples
    </span>
    """
  end

  def method(%{quantiles: %{"method" => "exact"}} = assigns) do
    ~H"""
    <span class="method">Exact percentiles of {Format.number(@quantiles["samples"])} samples</span>
    """
  end

  def method(assigns), do: ~H""

  attr(:label, :string, required: true)
  attr(:value, :string, required: true)
  attr(:note, :string, default: nil)

  def tile(assigns) do
    ~H"""
    <div class="tile">
      <dt>{@label}</dt>
      <dd>{@value}<small :if={@note}>{@note}</small></dd>
    </div>
    """
  end

  @doc "Selects for the endpoint and the window, above the charts that they change."
  attr(:endpoints, :list, required: true)
  attr(:endpoint, :string, default: nil)
  attr(:windows, :list, required: true)
  attr(:window, :integer, required: true)

  def filters(assigns) do
    ~H"""
    <form id="filters" phx-change="filter" class="filters">
      <label>
        Endpoint
        <select name="endpoint">
          <option value="">All requests</option>
          <option :for={name <- @endpoints} value={name} selected={name == @endpoint}>{name}</option>
        </select>
      </label>
      <label>
        Window
        <select name="window">
          <option :for={w <- @windows} value={w} selected={w == @window}>{Format.window(w)}</option>
        </select>
      </label>
    </form>
    """
  end

  def title(%{"label" => label}, _) when is_binary(label) and label != "", do: label
  def title(_, id), do: "Run #{String.slice(id, 0, 8)}"
end
