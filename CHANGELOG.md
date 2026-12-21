# Changelog

k6ex follows [Semantic Versioning](https://semver.org). See the
[stability policy](README.md#stability) for the public API guarantees.

## Unreleased

### Added

- Start a run without blocking with `K6Ex.start/2`, stop it early with
  `K6Ex.stop/1` and read its partial results from `K6Ex.await/2`.
- Run k6 without the environment variables of the application with
  `inherit_env: false`, per run or as a project default. The default is still `true`.
- Pass single variables to k6 with `--env NAME` in `mix k6ex.run`, `k6ex.limit` and
  `k6ex.validate`.

### Changed

- The optional Vortex storage requires Vortex 0.1.2 or newer. If your project uses it,
  run `mix deps.update vortex`. Saved runs stay readable.

### Fixed

- `:on_progress` delivers `:vus` as an integer instead of a string. It is
  still `nil` before the first sample.
- k6 no longer starts when the calling process ends at the last moment of the
  k6 version check.

## 0.1.0

Initial release of the Elixir library for load testing with Grafana k6.

### Workloads

- Write workloads as Elixir data with `K6Ex`, define modules with `K6Ex.DSL`,
  or run existing k6 scripts.
- Model HTTP requests, checks, extracted values, test data, weighted flows,
  think time and one-time setup.
- Install a verified k6 executable with `mix k6ex.install`. Validate and
  preview workloads before running them with named load profiles.

### Phoenix and ExUnit

- Exercise CSRF-protected logins, channels and LiveView interactions,
  including components, navigation and uploads.
- Run workloads from ExUnit and measure database queries and wait times
  by route or LiveView callback.

### Results and CI

- Save samples as gzip-compressed JSON by default, keep only a summary,
  or use Vortex for column selection and filtering by metric, time and tags.
- Compare runs against baselines and generate Markdown or versioned JSON
  reports with regression limits and optional workload and endpoint checks.
- Find the highest load that meets your thresholds with `mix k6ex.limit`.
