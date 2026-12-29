# Changelog

k6ex follows [Semantic Versioning](https://semver.org). See the
[stability policy](README.md#stability) for the public API guarantees.

## Unreleased

### Changed

- The optional Vortex storage requires Vortex 0.1.9 or newer. If your project uses it,
  run `mix deps.update vortex`. Saved runs stay readable.

## 0.2.1

### Security

- Values extracted in `setup`, such as a login token, are no longer kept in `summary.json` or
  published with `K6Ex.Results.publish/2`. k6 writes them there, and earlier versions kept them.
  Runs recorded earlier are published without them, but their local files are not changed. If you
  published such a run with 0.2.0, replace the token and delete the published `summary.json`.

### Changed

- The optional Vortex storage requires Vortex 0.1.4 or newer. If your project uses it,
  run `mix deps.update vortex`. Saved runs stay readable.

### Fixed

- Importing a gzip file with several members, as from `cat a.gz b.gz`, reads all of them. Only the
  first was read before, without an error, so import such files again. Other data after the end of a
  gzip file is now an error.
- A run whose timeout or stop came just as k6 finished could fail with "k6 execution owner stopped
  unexpectedly" and stay without samples.

## 0.2.0

### Added

- Query saved runs with `K6Ex.Analytics`: aggregates for each metric type, groups, time windows,
  histograms, streaming, comparison of runs over time, and `explain/1`. With Vortex storage
  most queries run in its native engine.
- Publish finished runs to S3-compatible object storage such as Cloudflare R2 with
  `K6Ex.Results.publish/2`, open them with `K6Ex.Results.open/2`, and delete local copies with
  `K6Ex.Results.forget/1`. Vortex samples are read by range. This needs the optional package `req`.
- List local and published runs with `K6Ex.Results.list/2`.
- A read-only dashboard for saved runs in `examples/dashboard`, built with Phoenix LiveView on the public API.
- Livebook notebooks for historical runs, comparisons, regressions, Phoenix and Ecto, and large
  datasets, in the repository.
- Filter samples by value with `:value` in `K6Ex.Results.samples/2`.
- Calculate quantiles of runs of any size with `quantile_mode: :auto` or `:approximate` in
  `K6Ex.Statistics` and `K6Ex.Compare`, and with `--quantile-mode` in `mix k6ex.compare`.
  Approximate quantiles are within 1% of the exact ones. `"quantiles"` in the report says which
  method was used. The default is still `:exact`.
- Require the same quantile method in regression gates with `:require_same_quantiles`.

### Changed

- The optional Vortex storage requires Vortex 0.1.3 or newer. If your project uses it,
  run `mix deps.update vortex`. Saved runs stay readable.
- Summaries and reports of more than 1,000,000 requests, or socket events, have approximate
  quantiles where they had none. `"quantiles"` in the summary names the method, and
  `"http_exact"` and `"socket_exact"` are still `false`. A regression gate on such runs is
  `insufficient` only when the change is too close to the limit.

### Compatibility

- Saved runs of all earlier versions stay readable, and new runs have the same format. Published
  runs have an additional `"publication"` in their manifest.
- `K6Ex.Run` has a new field `remote`, which is `nil` for local runs.
- Existing features need no new packages. Only object storage needs `req`.

## 0.1.1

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
