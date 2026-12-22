defmodule Dashboard.MixProject do
  use Mix.Project

  def project do
    [
      app: :dashboard,
      version: "0.1.0",
      elixir: "~> 1.18",
      deps: deps(),
      releases: [dashboard: [include_executables_for: [:unix]]]
    ]
  end

  def application, do: [mod: {Dashboard.Application, []}, extra_applications: [:logger]]

  defp deps do
    [
      # Outside of this repository use the version of a release here.
      {:k6ex, path: "../.."},
      {:phoenix, "~> 1.8"},
      {:phoenix_live_view, "~> 1.1"},
      {:bandit, "~> 1.6"},
      # Vortex samples. Remove it on a platform without its native library.
      {:vortex, "~> 0.1.2"},
      # Runs in object storage.
      {:req, "~> 0.5.10 or ~> 0.6"},
      {:lazy_html, ">= 0.1.0", only: :test}
    ]
  end
end
