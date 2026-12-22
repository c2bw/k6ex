# Benchmarks

`mix k6ex.bench` compares plain NDJSON, gzip-compressed JSON and Vortex on the same
synthetic run. The task belongs to this repository and is not in the Hex package.
The [recorded results](../docs/storage-benchmark.md) say when each format is the better choice.

```sh
mix k6ex.bench --suite smoke                             # 10,000 samples, only checks that it works
mix k6ex.bench                                           # 100,000 samples, HTTP profile
mix k6ex.bench --samples 1000000 --profile cardinality
mix k6ex.bench --samples 10000000 --repeat 3 --import-repeat 1
mix k6ex.bench --suite standard                          # 1,000,000 samples, each profile
mix k6ex.bench --suite full                              # up to 100,000,000 samples
mix k6ex.bench --compare benchmarks/results/OLD benchmarks/results/NEW
```

Only the smoke suite runs in CI. Allow about 225 bytes for each sample of raw input, and
more than twice that in total, because an import works on a private copy: 100,000,000 samples
need close to 60 GB. The task checks the free space first. `--work-dir` chooses the disk, and
the directory it makes there is removed at the end, also after an error.

## Options

| Option | Meaning |
| --- | --- |
| `--samples`, `--profile` | Size, and `http`, `cardinality`, `metrics` or `phoenix` |
| `--seed` | The same options and seed give the same bytes (1) |
| `--endpoints`, `--scenarios`, `--vus`, `--duration` | Shape of the run, duration in seconds |
| `--cardinality`, `--failure-rate`, `--metadata` | Distinct users, share of failures, extra fields |
| `--latency` | `lognormal`, `normal`, `uniform` or `pareto` |
| `--timestamps` | `uniform`, `ramp` or `burst` |
| `--order` | `source` (nearly ordered, like k6), `sorted` within each chunk, or `random` |
| `--format`, `--case` | Only these. Can be repeated |
| `--repeat`, `--warmup`, `--import-repeat` | Measured runs, warm-up runs, imports |
| `--cache cold` | Drops the files from the page cache before every run |

## How it measures

- The generator streams. It derives a random state for each chunk of 5,000 samples from the
  seed, so memory does not depend on the size. The source digest is part of every result.
  Digests can differ between machines whose math libraries round differently.
- Every case runs in an operating system process of its own, one at a time. The native library is
  loaded before the baseline is taken.
- Before any query is timed, all formats must give the same digest over every field of every
  sample. Each query must also give the same result for all formats, sums within 1e-9.
- Times use the monotonic clock. Reports give the median and the median absolute deviation, and
  `measurements.json` has every single time.
- On Linux the peak resident memory is the kernel's own high-water mark, reset before
  each run. Elsewhere it is sampled. BEAM memory is sampled every 10 ms and can miss short peaks.
- Resident memory minus BEAM memory is not a measurement of native allocations. It also holds the
  runtime, mapped files and allocator caches.
- `--cache cold` needs `dd` and `fincore`. A run fails if a page of the file is still cached.
  Without the option, the results are for a warm cache.
- `storage_only` reads and decompresses the stored bytes without making samples. Compare
  it with `full_scan` to see what turning them into Elixir terms costs.

Each run writes `environment.json`, `configuration.json`, `measurements.json` and `report.md` to
`benchmarks/results/RUN_ID`, which Git ignores.
