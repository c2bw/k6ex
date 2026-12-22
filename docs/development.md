# Development and compatibility

Run these checks at the repository root with Python 3 and k6 in PATH.
The consumer check builds a local tarball. It does not publish to Hex.

```sh
mix deps.get
mix format --check-formatted
mix compile --warnings-as-errors
mix test --warnings-as-errors
K6EX_REAL_K6=1 mix test --only real_k6 --warnings-as-errors
mix docs --warnings-as-errors
mix run scripts/check-api.exs
scripts/consumer-smoke.sh
```

Run engine versions sequentially within a checkout. Independent ExUnit runs
can remove one another's test directories. The package check uses a fresh
plain Mix project, then a Phoenix consumer with the repository's locked
dependencies copied as source and compiled independently.

## Compatibility contracts

Keep the historical runs in `test/fixtures` unchanged. The pre-release fixture
was imported by commit `5dd4e6b` from `success.ndjson`. Its machine-specific
owner metadata was removed. Its analysis cache uses version 1. Readers must
rebuild that cache in memory using the original samples. Add a representative
sanitized fixture with every change of storage format.

The public API check inspects BEAM documentation and typespecs. For new
functions also review option precedence, units, return values, invalid input,
lazy exceptions and JSON compatibility. Update `docs/output-v1.schema.json`
and `test/contracts_test.exs` together. Version the contract for incompatible
changes. Opaque structs and internal cache formats may change independently.

## Examples

The notebooks and the dashboard use the library from this checkout.

```sh
elixir scripts/run-notebooks.exs          # every cell, needs k6
cd examples/dashboard && mix test
```

`elixir scripts/run-notebooks.exs --specs DIR` also writes the charts as Vega-Lite JSON. Look at them after a change,
because an empty chart is no error.

## Object storage

`test/remote_test.exs` uses a server in memory that can fail on purpose. To also check a real one, create a bucket and run

```sh
K6EX_S3_TEST=s3://BUCKET/PREFIX AWS_ENDPOINT_URL=... AWS_ACCESS_KEY_ID=... AWS_SECRET_ACCESS_KEY=... \
  mix test test/remote_test.exs --only live_s3
```

It leaves two small runs in the bucket. On 2026-12-22 this passed with SeaweedFS 4.59 in a local container.
Amazon S3 and Cloudflare R2 were not tried.

## Storage benchmarks

`mix k6ex.bench` compares the storage formats and query strategies, see [its guide](../benchmarks/README.md). CI
runs the smoke suite, whose times mean nothing.

## Analysis benchmarks

```sh
MIX_ENV=prod mix run scripts/benchmark.exs 100000
MIX_ENV=prod mix run scripts/benchmark.exs 1000001
```

The script generates deterministic duration samples over 100 endpoint names.
It measures import, cached summary, first sample, streaming groups, one
endpoint's exact p95 and a separate in-memory socket event workload. It writes
JSON lines and removes its temporary files. Memory is total BEAM memory sampled
about every 20 ms. Short peaks can be missed. Reductions are VM-wide. Run on
an idle machine and repeat before comparing revisions.

One local Linux x86-64 pass with Elixir 1.20.2, OTP 29 and 24 online schedulers
gave these observations. CI runs a small functional check without speed bounds.

| Samples | Import | Peak BEAM during import | Grouped scan | Filtered p95 | Socket summary |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 100,000 | 1.06 s | 106 MB | 1.16 s | 0.74 s | 0.16 s |
| 1,000,001 | 6.27 s | 155 MB | 10.09 s | 7.16 s | 1.31 s |

The larger input crosses the exact summary limit, so its summary uses approximate
quantiles. These times are from before that, and from before JSON was decoded on several
cores. The filtered statistic stays below the limit.

## Development environment

Development used Elixir 1.20.2, OTP 29.0.4, and Linux 7.0.0-48-generic x86_64. The Mix project requires Elixir 1.18 or newer for standard-library JSON. The fixture engine is [k6 v1.6.1](https://github.com/grafana/k6/releases/tag/v1.6.1), commit `2ac2bb560e`, built with Go 1.25.7. The local binary used for the initial probes was `/tmp/k6ex-tools/k6`.

## k6 wire probes

Run `python3 scripts/regenerate-fixtures.py --k6 /absolute/path/to/k6` with k6 v1.6.1. The script starts a disposable loopback HTTP server, sanitizes the ephemeral URL and calendar date, and writes the small surviving captures in `test/fixtures/k6`. Timing and ordering may differ between captures. The only configured target is the fixture server.

| Probe | Exit | Console | NDJSON |
| --- | ---: | --- | --- |
| Tagged GET, passing check, custom time trend | 0 | stdout | 30 records |
| Failed check, no threshold on checks | 0 | stdout | 30 records |
| Failed checks threshold, tagged duration threshold | 99 | stdout and stderr | 30 records |
| Malformed JS | 107 | stderr | Absent |
| User-defined `handleSummary` | 0 | Neither | 30 records |
| SIGTERM after first request | 105 | stdout and stderr | 30 records in this capture |

`run --out json=/absolute/path` accepted spaces in a path passed as one argument. The output contains Metric and Point records, including nanosecond RFC3339 timestamps, null tags, definitions of tagged submetrics and per-request name tags. k6's ordinary end summary went to stdout. The custom callback wrote its requested file relative to the child working directory. Interruption can retain valid records even with an incomplete workload.

`--summary-export` writes even when the script defines `handleSummary`. In v1.6.1 each threshold in that file is `true` when it was **crossed**, so `true` means failed.

Both facts also hold in v2.4.0, as does exit code 99 for crossed thresholds. The real k6 tests pass with both versions.

k6 hangs when a callback of `k6/ws` throws, in v1.6.1 and v2.4.0. The session timeout does not fire either. `phoenix_socket.js` therefore catches every error in a callback and ends the session with it.

## Subprocesses

`lib/k6_ex/supervise.sh` runs k6 under `/bin/sh` through an Erlang port. The port's stdin carries signal names, and its end means that the VM is gone, so k6 is stopped then too. The script prints a random marker with the wait status after it has reaped the child. Without that line, cleanup counts as unconfirmed. With `setsid`, which macOS lacks, signals also reach the processes the child started.

## Phoenix clients

`lib/k6_ex/compiler/phoenix_socket.js` implements the Phoenix channel protocol 2.0.0. `channel.js` and `live_view.js` build on it. The diff merging in `live_view.js` follows `rendered.js` of LiveView, so compare the two when a new LiveView version changes the diff format. `test/support/phoenix_app.ex` is a real Phoenix application for the tests. On 2026-12-21 the login, LiveView and telemetry were also checked by hand in a new Phoenix 1.8 project with `mix phx.gen.auth`, LiveView 1.2.18 and SQLite. `K6Ex.ExUnit` was checked in a separate project with `plug_cowboy`, which the test suite does not cover.

## Installer checksums

`mix k6ex.install` pins the SHA-256 checksums of its default k6 version. To raise the version, copy them from the `checksums.txt` of the release, and add the version to CI and to `K6Ex.Runner`.

## Release

1. Set the version in `mix.exs` and update `CHANGELOG.md`, the installation examples and the sample manifest.
2. Verify package ownership and run the checks above. Commit on `main`, push, and wait for CI.
3. Check the package with `mix hex.build --unpack`, and the pages with `mix docs`.
4. Tag the commit `vVERSION` and push the tag. The source links in the docs point to it.
5. Run `mix hex.publish`.

Modules with `@moduledoc false` are internal. Everything else is covered by the promise in the README, so add a public function only when users need it.

## Vortex integration

The lockfile pins Vortex 0.1.3, which ships checksums for precompiled native
libraries. The Linux package job uses the precompiled library. Run the
JSON-only and Vortex checks separately in this order.

```sh
MIX_ENV=test K6EX_SKIP_VORTEX=1 mix deps.get
K6EX_SKIP_VORTEX=1 mix test --warnings-as-errors
mix deps.get
K6EX_REAL_K6=1 mix test test/vortex_test.exs test/cli_test.exs --warnings-as-errors
python3 -m venv tmp/vortex-reader
tmp/vortex-reader/bin/python -m pip install vortex-data==0.97.0
tmp/vortex-reader/bin/python scripts/check-vortex.py
```

The Python check opens files emitted by the actual Mix task and compares each
row to a pinned source fixture. The test suite also checks shutdown, abort,
publication conflicts, truncated files, exact numeric representation,
cross-backend comparisons, filters and stable sample ordering. The package
smoke test builds an unpacked consumer without Vortex.

### Physical schema v1

The manifest identifies `vortex` version 1. One immutable file holds the source
order. File metadata under `k6ex` repeats the storage descriptor. The binding
handles atomic publication and staged-file cleanup. k6ex registers the artifact
after reopening it and validating the schema and count.

| Columns | Type | Meaning |
| --- | --- | --- |
| seq | u64 | Original point ordinal, with gaps for rejected points |
| timestamp_ns | i64 | UTC epoch nanoseconds |
| metric | UTF-8 | Key into metrics.json for definitions and units |
| value | f64 | Value in the original metric unit |
| integer_value | nullable UTF-8 | Exact decimal spelling of integer values, authoritative when present |
| tags_present | Boolean | Distinguishes absent tags from explicit null |
| extra_tags_json | nullable UTF-8 | Null for absent or null tags, otherwise residual object including non-string promoted keys |
| scenario, name, method, status, group, expected_response | nullable UTF-8 | Original string values only |
| metadata_json | nullable UTF-8 | Additional record and data keys, null for no extras |

See [storage measurements](storage-benchmark.md) for reproducible comparisons, and
[native execution](vortex-execution.md) for what queries use from Vortex and what they lack.
