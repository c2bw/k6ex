defmodule DashboardWeb do
  @moduledoc false

  def live_view do
    quote do
      use Phoenix.LiveView
      import DashboardWeb.{Async, Charts, Components}
      alias Dashboard.{Queries, Runs}
      alias DashboardWeb.Format
      alias Phoenix.LiveView.JS
    end
  end

  defmacro __using__(which), do: apply(__MODULE__, which, [])
end

defmodule DashboardWeb.Router do
  use Phoenix.Router
  import Phoenix.LiveView.Router

  pipeline :browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:put_root_layout, html: {DashboardWeb.Components, :root})
    plug(:protect_from_forgery)

    plug(:put_secure_browser_headers, %{
      "content-security-policy" =>
        "default-src 'self'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'self'"
    })
  end

  scope "/", DashboardWeb do
    pipe_through(:browser)

    live_session :default, layout: {DashboardWeb.Components, :app} do
      live("/", RunsLive)
      live("/runs/:source/:id", RunLive)
      live("/compare", CompareLive)
    end
  end
end

defmodule DashboardWeb.ErrorHTML do
  def render(template, _), do: Phoenix.Controller.status_message_from_template(template)
end

defmodule DashboardWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :dashboard

  @session [
    store: :cookie,
    key: "_k6ex_dashboard",
    signing_salt: "k6ex-dashboard",
    same_site: "Lax"
  ]

  socket("/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session]])

  # Everything a browser needs comes from here or from the packages. There is no build step.
  plug(Plug.Static, at: "/", from: :dashboard, only: ~w(app.css app.js))
  plug(Plug.Static, at: "/js", from: {:phoenix, "priv/static"}, only: ~w(phoenix.min.js))

  plug(Plug.Static,
    at: "/js",
    from: {:phoenix_live_view, "priv/static"},
    only: ~w(phoenix_live_view.min.js)
  )

  plug(Plug.RequestId)
  plug(Plug.Parsers, parsers: [:urlencoded], pass: [])
  plug(Plug.Session, @session)
  plug(DashboardWeb.Router)
end
