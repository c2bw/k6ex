defmodule K6Ex.MixProject do
  use Mix.Project

  @version "0.2.0"
  @source_url "https://github.com/c2bw/k6ex"

  def project do
    [
      app: :k6ex,
      version: @version,
      elixir: ">= 1.18.0 and < 2.0.0",
      elixirc_paths: elixirc_paths(Mix.env()),
      description: description(),
      package: package(),
      source_url: @source_url,
      docs: docs(),
      deps: deps()
    ]
  end

  def application, do: [extra_applications: [:crypto]]

  defp description do
    "Load test Elixir and Phoenix applications with Grafana k6, including LiveView, " <>
      "and see which queries made them slow."
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url, "Changelog" => @source_url <> "/blob/main/CHANGELOG.md"},
      files: ~w(lib .formatter.exs mix.exs README.md CHANGELOG.md LICENSE NOTICE)
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      extras: [
        "README.md",
        "guides/running-workloads.md",
        "guides/workloads.md",
        "guides/phoenix.md",
        "guides/results.md",
        "guides/analytics.md",
        "guides/remote-storage.md",
        "docs/github-actions.md",
        "CHANGELOG.md",
        "LICENSE"
      ],
      groups_for_modules: [
        "Write workloads": [K6Ex, K6Ex.DSL, K6Ex.Scenario, K6Ex.Test, K6Ex.CSV],
        Phoenix: [K6Ex.Phoenix, K6Ex.LiveView, K6Ex.Channel, K6Ex.ExUnit, K6Ex.Telemetry],
        "Judge runs": [K6Ex.Summary, K6Ex.Report, K6Ex.Baseline, K6Ex.Limit, K6Ex.Compare],
        "Read results": [
          K6Ex.Run,
          K6Ex.Handle,
          K6Ex.Results,
          K6Ex.Analytics,
          K6Ex.Statistics,
          K6Ex.Sample,
          K6Ex.Metric,
          K6Ex.Error,
          K6Ex.ReadError
        ]
      ]
    ]
  end

  # The benchmarks belong to this repository and are not in the package.
  defp elixirc_paths(:test), do: ["lib", "bench", "test/support"]
  defp elixirc_paths(:dev), do: ["lib", "bench"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:telemetry, "~> 1.0", optional: true},
      # Only for runs in object storage.
      {:req, "~> 0.5.10 or ~> 0.6", optional: true},
      {:ex_doc, "~> 0.38", only: :dev, runtime: false},
      # A real Phoenix application for the login and LiveView tests.
      {:phoenix, "~> 1.8", only: :test},
      {:phoenix_live_view, "~> 1.1", only: :test},
      {:bandit, "~> 1.6", only: :test},
      {:stream_data, "~> 1.4", only: :test}
    ] ++ vortex_dep()
  end

  # Exercise the same dependency graph as a consumer without the optional NIF.
  defp vortex_dep do
    if Mix.env() == :test and System.get_env("K6EX_SKIP_VORTEX") == "1",
      do: [],
      else: [{:vortex, "~> 0.1.4", optional: true}]
  end
end
