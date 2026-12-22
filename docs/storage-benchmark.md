# Sample storage measurements

Measured on 2026-12-22 with [`mix k6ex.bench`](../benchmarks/README.md) on synthetic runs. These are observations on one
machine, and not predictions for other workloads.

**Use JSON**, the default, for runs that you summarize, compare and keep. It imports faster, needs no native library,
and is quicker for the first samples. Reading every sample takes about as long as with Vortex.

**Use Vortex** when you query a run more than a few times, or a large run at all. Queries that took JSON seconds took milliseconds,
because JSON reads the whole file for each one. Files were about a third smaller.

Vortex gains little when a query reads whole samples of every metric, such as a full export or a filter on only a tag without
a column. It is slower for the first few samples.

## Size and import

| Profile and samples | Raw | JSON (gzip) | Vortex | Import JSON | Import Vortex |
| --- | ---: | ---: | ---: | ---: | ---: |
| http, 10,000,000 | 2284 MB | 136 MB | 86.55 MB | 93.4 s | 163.2 s |
| http, 1,000,000 | 228 MB | 13.63 MB | 8.74 MB | 7.67 s | 16.0 s |
| cardinality, 200,000 | 60.26 MB | 3.34 MB | 2.30 MB | 2.30 s | 6.20 s |
| metrics, 200,000 | 41.84 MB | 2.65 MB | 1.80 MB | 1.48 s | 2.84 s |
| phoenix, 200,000 | 43.80 MB | 2.95 MB | 2.19 MB | 1.76 s | 5.68 s |

Real URLs and tags repeat less than synthetic ones, so expect lower compression.

## Reading samples

`K6Ex.Results.samples/2` on 1,000,000 samples, profile `http`.

| Read | Raw | JSON | Vortex |
| --- | ---: | ---: | ---: |
| Every sample as a map | 10.2 s | 10.4 s | 11.8 s |
| Two fields of every sample | 9.37 s | 9.79 s | 1.87 s |
| First 100 samples | 3.8 ms | 4.7 ms | 94 ms |
| First sample of a metric, 21 times | 14.7 ms | 27 ms | 1.41 s |
| One metric | 9.09 s | 9.17 s | 152 ms |
| One endpoint | 9.30 s | 9.80 s | 81 ms |
| 1% of the time | 8.96 s | 9.66 s | 27 ms |
| Metric, endpoint and 10% of the time | 9.79 s | 10.00 s | 20 ms |
| A tag without a column | 10.5 s | 11.0 s | 7.62 s |

## Analytics

`K6Ex.Analytics` on `http_req_duration`, which is 71,000 of 1,000,000 samples and 710,000 of 10,000,000. The last row
counts the metric `checks`.

| Query | JSON, 1M | Vortex, 1M | JSON, 10M | Vortex, 10M |
| --- | ---: | ---: | ---: | ---: |
| Count and mean | 6.63 s | 47 ms | 66.1 s | 74 ms |
| Exact p95 | 6.24 s | 33 ms | 72.8 s | 61 ms |
| Approximate p95 | 8.18 s | 215 ms | 64.5 s | 1.27 s |
| p95 by endpoint | 6.07 s | 19.8 ms | 80.5 s | 123 ms |
| p95 by 10 s window | 6.37 s | 19.4 ms | 83.6 s | 188 ms |
| p95 by 30 s window and scenario | 8.60 s | 35 ms | - | - |
| Histogram | 7.49 s | 24 ms | - | - |
| Count for a tag without a column | 6.40 s | 517 ms | - | - |

Vortex has no approximate quantiles, so they are calculated in Elixir. With Vortex storage the exact ones are faster.

The other profiles with 200,000 samples, JSON / Vortex:

| Query | cardinality | metrics | phoenix |
| --- | ---: | ---: | ---: |
| Every sample as a map | 2.28 s / 2.88 s | 2.78 s / 2.16 s | 2.53 s / 2.30 s |
| 1% of the time | 2.19 s / 10.6 ms | 1.90 s / 13.8 ms | 2.64 s / 21 ms |
| Exact p95 | 2.49 s / 7.5 ms | 1.20 s / 10.2 ms | 1.23 s / 8.9 ms |
| p95 by 10 s window | 1.90 s / 11.0 ms | 1.20 s / 23 ms | 1.79 s / 38 ms |
| Count for a tag without a column | 2.19 s / 111 ms | 1.41 s / 91 ms | 1.23 s / 70 ms |

### Native execution

One query with each strategy on Vortex: p95, sum and bounds by 30 s window and scenario.

| Strategy | 1M | 10M |
| --- | ---: | ---: |
| `native` | 35 ms | 196 ms |
| `columns` | 304 ms | 2.72 s |
| `rows` | 927 ms | - |

`-` was not measured. [Native execution](vortex-execution.md) explains the strategies.

## Memory

Peak resident memory of the process in MB, with about 90 MB (JSON) or 125 MB (Vortex) before the work starts.

| Work | JSON, 1M | Vortex, 1M | JSON, 10M | Vortex, 10M |
| --- | ---: | ---: | ---: | ---: |
| Import | 267 | 454 | 395 | 799 |
| Every sample as a map | 93 | 204 | - | - |
| Exact p95 | 260 | 209 | 336 | 420 |
| Approximate p95 | 250 | 223 | 192 | 387 |
| p95 by endpoint | 258 | 246 | 285 | 447 |
| p95 by 10 s window | 259 | 253 | 273 | 351 |

Ten times the samples took at most 2.5 times the memory. Imports also need disk space for a private copy
of the raw output, 2.4 GB for 10,000,000 samples.

## Effect of parallel decoding and writing by column

The code before and after commit `79aa9f3` imported the same 200,000 samples in turn, six times each. Reductions count the work of the BEAM and hardly
depend on other load.

| Import | Reductions before | Reductions now |
| --- | ---: | ---: |
| JSON | 100.8 million | 100.8 million |
| Vortex | 132.4 million | 111.3 million |

A p95 over 1,000,000 JSON samples took 12.5 to 20.8 s before and 6.2 to 7.5 s now, because several cores decode. Its peak
memory rose from 122 to 264 MB.

## Method and limits

* Intel Xeon Gold 5118, 24 schedulers, 14 GB of memory, Linux, Elixir 1.20.2, OTP 29, Vortex 0.1.2.
* Medians of 3 runs after 1 warm-up, and of 2 imports. With 10,000,000 samples 2 runs and 1 import, so those
  numbers are rougher: grouped JSON queries varied by 20 s and more between the two.
* **The machine was not idle.** Another project ran benchmarks during the profile `metrics`, the end of the
  10,000,000 samples and the comparison of old and new code. Read differences below about 30% as noise.
* Every format held the same samples, and every query gave the same result for all formats, before times were accepted.
* Files were in the page cache. No cold cache was measured.
* 100,000,000 samples were not run. They need about 60 GB of disk, and 16 GB were free.
* The times do not include k6, or the start of the BEAM.

Exact options, all repetitions and further cases are in the files that the benchmark writes. Digests of the
input, which the generator makes again from the same options and seed 1:

* http, 10,000,000 — `84bffbfcae6c36ce00868db760bbdf1311c5ef97de90d39ddc559eab5521a0eb`
* http, 1,000,000 — `28087c5eae0807468d99d6c30760e41ae09d58944cc608b266b57138372c22bc`
* cardinality, 200,000 — `9c474041278067e9481433f8b006213e8df2c54141c3d74c74902052c1c34542`
* metrics, 200,000 — `b201cf5dfecf51f0ac1a135a3101e46f4930a6abbe07784bb4901d23f15cb490`
* phoenix, 200,000 — `b07ee59c254c62258539ebce51718ef16bf1339d7663ba0e5a2bca483f976575`

## Reproduce

```sh
mix k6ex.bench --samples 1000000 --repeat 3 --import-repeat 2
mix k6ex.bench --samples 200000 --profile cardinality --repeat 3 --import-repeat 2
mix k6ex.bench --samples 10000000 --repeat 2 --import-repeat 1 --format json --format vortex \
  --case query_mean --case query_p95 --case query_windows
```
