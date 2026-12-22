# Livebook notebooks

Open one of these in [Livebook](https://livebook.dev) from a checkout of this repository, because they use the library and
two small files next to them.

| Notebook | Needs |
| --- | --- |
| [Getting started](getting_started.livemd) | k6 |
| [Analyzing historical runs](historical_runs.livemd) | |
| [Comparing two application versions](comparing_versions.livemd) | |
| [Investigating latency regressions](latency_regressions.livemd) | |
| [Analyzing Phoenix and Ecto performance](phoenix_and_ecto.livemd) | k6 |
| [Exploring large Vortex datasets](large_datasets.livemd) | A platform with Vortex |
| [Comparing JSON and Vortex storage](json_and_vortex.livemd) | A platform with Vortex |

In your own notebooks use the package, `{:k6ex, "~> 0.1"}`, once a release contains `K6Ex.Analytics`.

[`support/demo.exs`](support/demo.exs) simulates recorded runs from a seed. [`support/chart.exs`](support/chart.exs) has small
Vega-Lite charts to copy. Neither is part of the library: queries return plain maps for any chart library.

Runs are written to `k6ex-notebooks` and `k6ex-livebook` in the temporary directory. Delete these when you are done.

`elixir scripts/run-notebooks.exs` runs every cell of every notebook, or of those named as arguments, and fails when one raises.
