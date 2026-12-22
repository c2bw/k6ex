import Config

config :phoenix, :json_library, JSON

config :dashboard, DashboardWeb.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  live_view: [signing_salt: "k6ex-dashboard"],
  pubsub_server: Dashboard.PubSub,
  render_errors: [formats: [html: DashboardWeb.ErrorHTML], layout: false]

config :logger, level: if(config_env() == :test, do: :warning, else: :info)
