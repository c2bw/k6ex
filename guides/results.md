# Results

By default runs keep a manifest and all samples. Summary-only retention disables sample queries. See [retention and measurement limits](running-workloads.md).

Derive metric-aware statistics directly from any saved run without re-running
k6:

```elixir
{:ok, stats} =
  K6Ex.Statistics.calculate(reopened, "http_req_duration",
    tags: %{"name" => "products"},
    quantiles: [0.5, 0.95, 0.99]
  )
```

Counters sum increments (reporting `per_second` only over an explicit positive
window), rates report nonzero ratios, gauges select the last value by
timestamp then sequence, and trends compute exact linearly interpolated
quantiles up to `:max_exact_samples` (100,000 by default). For more samples, see
[large runs](#large-runs). Pass `quantiles: []`
for bounded streaming min/max/mean without retaining values, or `:group_by` to
group by a tag (up to `:max_groups`, 100 by default).

Compare two recorded runs with `K6Ex.Compare.compare/3` or `mix k6ex.compare`:

```sh
mix k6ex.compare tmp/runs/BASE tmp/runs/CANDIDATE \
  --metric http_req_duration --endpoint products --json
```

Comparisons are informational by default and keep original engine verdicts
separate from derived statistics. Rate comparisons include percentage points.
Pass `--from-ns` and `--until-ns` for a relative elapsed window (with
`--baseline-anchor-ns` and `--candidate-anchor-ns` for imported runs without a
recorded start time). Opt into a CI regression gate with
`--max-regression-percent`, `--direction lower|higher`, and `--min-samples`;
mismatched or missing profile, target, k6 version, unit, or data completeness
evidence marks the policy `incompatible` and exits nonzero. k6ex cannot read the
load profile inside an existing script, so run both sides with `--vus` and
`--duration`, plus the same `--target-alias`, to use the gate on them.

## Large runs

An exact quantile needs every value. That is about 32 bytes of memory each while it is
calculated, so exact quantiles have a limit. Beyond it, choose with `:quantile_mode`:

```elixir
{:ok, stats} =
  K6Ex.Statistics.calculate(run, "http_req_duration", group_by: "name", quantile_mode: :auto)

stats["quantiles"]
# %{"method" => "approximate", "algorithm" => "ddsketch", "samples" => 10_000_000,
#   "accuracy" => %{"relative_error" => 0.01, "guaranteed" => true}}
```

| Mode | Quantiles | Memory |
| --- | --- | --- |
| `:exact` (default of `K6Ex.Statistics` and `K6Ex.Compare`) | Exact, or an `:analysis_limit` error beyond `:max_exact_samples` | Grows with the samples up to the limit |
| `:approximate` | Within `:relative_accuracy` (1%) from the first sample | Bounded |
| `:auto` (what `K6Ex.Summary` uses, up to 1,000,000) | Exact up to the limit, then approximate | Bounded |
| `:none` | None. Count, bounds and mean only | Constant |

A summary, and so a report, of more than 1,000,000 requests has approximate quantiles.
`K6Ex.Summary.text/1` and the Markdown report say so. Counts, bounds and means are always
exact.

### The method

Approximate quantiles use [DDSketch](https://www.vldb.org/pvldb/vol12/p2195-masson.pdf). It counts
values in bins whose bounds grow by a constant factor. An estimate is off by at most 1% of
the exact quantile: with 1%, an exact p99 of 200 ms is reported between 198 and 202 ms. This
is a bound and not a typical error, and it holds for p99.9 as it does for p50. It also holds for
the interpolation between two ranks, except between a negative and a positive value. Neither
the order of the samples nor how they are split into parts changes the result.

Errors measured on 1,000,000 values with `mix run scripts/quantile-accuracy.exs`:

| Distribution | p50 | p95 | p99 | p99.9 | Bins |
| --- | ---: | ---: | ---: | ---: | ---: |
| Uniform | 0.67% | 0.64% | 0.76% | 0.10% | 530 |
| Normal | 0.83% | 0.86% | 0.73% | 0.77% | 87 |
| Log-normal | 0.94% | 0.51% | 0.97% | 0.86% | 355 |
| Heavy tail (Pareto) | 0.22% | 0.43% | 0.24% | 0.74% | 492 |
| Rare spikes | 0.15% | 0.35% | 0.71% | 0.00% | 6 |
| Values below 1e-9 | 0.34% | 0.37% | 0.25% | 0.65% | 524 |

Each of these sketches takes less than 20 kB. `:max_sketch_bins` limits all groups
together. Memory grows with the number of groups and the spread of their values, not with the
number of samples. If values differ by more than a factor of 10^35, the smallest share a bin
and `"guaranteed"` becomes `false`. Values closer to zero than 2.2e-308 count as zero.

The other candidates did not fit as well. A t-digest is often closer near p99.9, but has no
bound to rely on in a regression gate, and its result depends on the order of the
samples. An HDR histogram has the same kind of bound, but needs integers and a range that
is known in advance.

### Regression gates

A gate must not fail or pass because of the method. With approximate quantiles, `K6Ex.Compare`
and `K6Ex.Report` therefore look at the range of changes that the accuracy allows. The gate fails when the
whole range is over the limit, passes when the whole range is within it, and is `insufficient`
otherwise. With 1% on both sides the range is about 4 points wide, so either allow for that in the
limit or use a smaller `:relative_accuracy` with `K6Ex.Compare`.

An exact and an approximate run can be compared this way. The report lists a `quantile_method`
difference. `require_same_quantiles: true`, or `--require-same-quantiles`, makes such a gate
`incompatible`. It always is when the accuracy of a side is unknown.

## Read samples

```elixir
{:ok, run} = K6Ex.Results.open(run_path)

run
|> K6Ex.Results.samples(metric: "http_req_duration", tags: %{"name" => "products"})
|> Enum.take(10)
```

The stream keeps the order of k6 and exact nanosecond timestamps. `:from_ns` and
`:until_ns` select a half-open interval, and `:fields` only some keys.
`K6Ex.Results.metrics/1` returns the declarations. A damaged file raises
`K6Ex.ReadError` while streaming. `reduce_samples/4` returns the error instead.

Import samples recorded elsewhere with `k6 run --out json=samples.ndjson`, plain or
gzip compressed:

```sh
mix k6ex.import samples.ndjson --label baseline
```

## Choosing storage

JSON works without any native dependency. For repeated queries over a subset
of a large run, install `{:vortex, "~> 0.1.4"}` in the environments where you
record and read those runs. Run `mix deps.get`. On supported platforms, Vortex
downloads a precompiled native library and verifies its checksum. You only
need Rust for a source build.
See the [binding installation guide](https://github.com/c2bw/vortex#installation).

```elixir
{:ok, run} = K6Ex.Results.import("samples.ndjson", storage: :vortex)
{:ok, reopened} = K6Ex.Results.open(run.path)

reopened
|> K6Ex.Results.samples(
  metric: "http_req_duration",
  tags: %{"name" => "checkout"},
  fields: [:timestamp_ns, :value]
)
|> Enum.take(10)
```

Use the same `:storage` option in `K6Ex.run/2` or `K6Ex.Limit.find/2`.
The corresponding Mix tasks accept `--storage json` or `--storage vortex`.
A saved run selects its reader from the manifest. Requesting Vortex without
the dependency returns a storage error. Keep it installed to reopen Vortex
baselines. JSON and Vortex runs can be compared directly.

k6 still writes incremental NDJSON while it runs. The adapter converts that
output in bounded batches to a single `samples.vortex` after k6 exits. It
checks the closed file's schema and row count before committing the manifest.
Budget space for both files during conversion. With standard retention,
a failed conversion leaves raw data for recovery. Minimal retention removes
both files and keeps the summary. To convert a previous JSON run, import its
`samples.ndjson.gz` into a new directory. This is a new import with no engine
verdict. Keep the original run for its provenance.

Metric, time and string equality filters on `scenario`, `name`, `method`,
`status`, `group` and `expected_response` run inside Vortex. Other tag filters
run in Elixir before projection. A full scan that reconstructs every map can
be slower than reading JSON. See the [storage measurements](https://github.com/c2bw/k6ex/blob/main/docs/storage-benchmark.md).

## Run evidence and recovery

The threshold verdict is `passed` or `failed`, `none` when the script has no
thresholds, and `unknown` without evidence from k6's own summary, which is kept
as `summary.json`. The values that `setup` returned are removed from it, because they can be tokens.

The run directory has owner-only access. The manifest tracks the engine
status, threshold verdict, artifact completeness and observed exit code.
A failed command returns an error and, when created, a recoverable run
directory. `--json` on run, import and inspect prints a JSON object with the run
path on stdout. Diagnostics go to stderr. The Mix tasks leave the consuming
application stopped.

The runner merges stdout and stderr into a bounded diagnostic tail (64 KiB by
default). Use `:retain_logs` or `--no-retain-logs` to control its persistence.
Generated source is kept by default and external source is referenced by its
SHA-256 digest. `:retain_script` or `--no-retain-script` controls source
retention. The digest covers the main script. Replaying an external script also
requires its original import tree, runtime environment and any input data.
By default k6 inherits the environment of the application. With `inherit_env: false`
it gets only a [short list of system variables](running-workloads.md#keep-secrets-from-scripts).
It reads the user's k6 config file in both cases. Explicit `:env` and `:base_url`
set child values without global mutation, and win over inherited ones. k6ex sets its JSON output, disables
usage reporting, disables the management API, enables threshold evaluation and
clears inherited `K6_OUT` and `K6_SUMMARY_EXPORT`. Existing scripts control their
custom summaries and can write files relative to their working directory.

Treat scripts, logs, tags, URLs and recorded samples as sensitive before
sharing a run directory. The manifest does not store environment values,
request headers or the base URL. Independently imported NDJSON never acquires
an engine verdict. Malformed input preserves the original and the run's staged
copy. After investigating it, use `mix k6ex.import ... --salvage` to record a
separate partial run with a skipped-record count. Running k6 again is a separate
action that can repeat workload side effects.

A run ended by `K6Ex.stop/1`, or because its owner process ended, has the engine
status `cancelled` and the data state `partial`. Its samples can be read like
those of a run that reached its `:timeout`. Only `K6Ex.await/2` returns the run,
so after the death of the owner look for it in the results directory.

If the Elixir VM or machine stops mid-run, reopening the run on the same Linux
machine reports `interrupted`, and any samples written so far are listed as the
`raw` artifact. A run that is still active keeps showing `running`. Recover the
samples into a new run with
`mix k6ex.import RUN_DIR/raw.ndjson --salvage`. Detection uses the writer's
process ID and start time, the boot ID and a digest of the host identity, all
stored in the manifest's `owner` field. Without that evidence, such as on
another machine or in a run saved by an older version, the last recorded status
is kept.

With the default backend, samples are checked and stored as `samples.ndjson.gz`. During the run and until that is done, the full
output is on disk as `raw.ndjson`. Import makes a private copy and never deletes the
supplied file. `analysis.json` holds the summary, and `application.json` what the
application did. The decoder defaults to 1 MiB per line, 16,384 points or 8 MiB per batch, and
10,000 definitions. These are input limits and batch budgets. See
`K6Ex.Results.import/2` for custom limits.

The [manifest v1 example](https://github.com/c2bw/k6ex/blob/main/docs/manifest-v1.json) describes a saved import. A
reader refuses unsupported schema versions and artifact paths that escape the
run directory. When changing the on-disk contract, use a new schema version
for incompatible changes. To migrate a raw JSON run between versions, import
the retained `samples.ndjson.gz` or `raw.ndjson` into a fresh run. Keep the
original manifest to preserve engine provenance.
