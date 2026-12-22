import Config

if config_env() != :test do
  # Directories and s3://BUCKET/PREFIX locations, separated by commas.
  sources = System.get_env("K6EX_RESULTS", ".k6ex/runs")

  # There is no login, so only this computer can connect unless you decide otherwise.
  bind = System.get_env("DASHBOARD_BIND", "127.0.0.1")
  {:ok, ip} = bind |> String.to_charlist() |> :inet.parse_address()
  port = String.to_integer(System.get_env("DASHBOARD_PORT", "4040"))
  host = System.get_env("DASHBOARD_HOST", "localhost")

  config :dashboard,
    sources: sources |> String.split(",", trim: true) |> Enum.map(&String.trim/1),
    cache_dir: System.get_env("K6EX_CACHE", ".k6ex/remote")

  config :dashboard, DashboardWeb.Endpoint,
    server: true,
    http: [ip: ip, port: port],
    url: [host: host, port: port],
    # Other websites must not reach the dashboard through the browser of its user.
    check_origin: ["//#{host}", "//localhost", "//127.0.0.1"],
    # Sessions hold nothing, so a new secret for each start is fine.
    secret_key_base:
      System.get_env("SECRET_KEY_BASE") || Base.encode64(:crypto.strong_rand_bytes(48))
end
