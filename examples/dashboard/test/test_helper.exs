Code.require_file("../../../notebooks/support/demo.exs", __DIR__)
Code.require_file("../../../test/support/fake_s3.ex", __DIR__)

Application.put_env(:dashboard, DashboardWeb.Endpoint,
  secret_key_base: String.duplicate("test", 16),
  adapter: Bandit.PhoenixAdapter,
  live_view: [signing_salt: "test-salt"],
  pubsub_server: Dashboard.PubSub,
  render_errors: [formats: [html: DashboardWeb.ErrorHTML], layout: false],
  server: false
)

Application.stop(:dashboard)
{:ok, _} = Application.ensure_all_started(:dashboard)
ExUnit.start()
