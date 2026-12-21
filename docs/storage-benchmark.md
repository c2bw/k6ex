# Sample storage measurements

For this workload, gzip JSON took less time to import and to return all samples.
Vortex used less disk space and spent much less time on the two filtered
queries. Choose based on how often you expect to read a subset of a run.
These are local observations on synthetic data, not predictions for other workloads.

## Median of three trials

Times for full, metric and slice queries are milliseconds. Sizes are decimal MB.
The last three columns are sampled peaks during conversion.

| Points | Format | Stored MB | Prepare s | Points/s | Full ms | Metric ms | Slice ms | RSS MB | BEAM MB | Temp MB |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 100,000 | Raw JSON | 23.43 | 0.57 | 176,376 | 851.9 | 893.0 | 973.2 | 376.9 | 96.5 | 0.0 |
| 100,000 | Gzip JSON | 1.49 | 0.73 | 136,195 | 922.2 | 963.7 | 952.2 | 358.9 | 93.2 | 24.6 |
| 100,000 | Vortex | 1.06 | 2.21 | 45,305 | 1,442.5 | 15.3 | 7.7 | 460.9 | 160.2 | 23.4 |
| 1,000,000 | Raw JSON | 235.29 | 4.96 | 201,445 | 9,223.4 | 8,697.9 | 9,175.6 | 457.9 | 102.4 | 0.0 |
| 1,000,000 | Gzip JSON | 14.85 | 8.41 | 118,945 | 9,488.1 | 9,220.0 | 11,435.2 | 431.5 | 107.3 | 249.9 |
| 1,000,000 | Vortex | 14.08 | 27.11 | 36,881 | 16,504.8 | 151.2 | 22.2 | 605.3 | 227.4 | 246.4 |

## Method

Linux x86-64 on an Intel Xeon Gold 5118, 24 schedulers, Elixir 1.20.2,
OTP 29, Vortex 0.1.0 built in release mode. Commands ran in Mix's dev
environment. The script scales up the k6 1.6.1 success fixture, permutes
timestamps within a second and assigns eight repeated endpoint labels
and unique product URLs. Both storage backends keep source order.
No engine execution or fixture generation time is included.

* Raw preparation validates the input in place. Stored preparation includes
  copying input, validating, computing the summary, writing the run and
  reopening it. Raw size is the input alone. Stored sizes include sidecars.
  JSON uses gzip level 2. Vortex uses the binding's default compression.
* Full scans reconstruct every sample. The metric query selects
  `http_req_duration`. The slice adds tag `name=page-2` and the half-open
  window from 250 to 750 ms into the second. The latter two queries consume
  sequence and value only. Raw JSON decodes whole records.
* Row counts, value sums and sequence sums agreed across all three formats
  before timings were accepted. The metric matched 6,667 and 66,667 rows.
  The slice matched 526 and 4,209 rows respectively.
* Each trial ran raw, gzip and Vortex in that order. Files were just written,
  with no cache flush or cold-cache control. Other builds and tests shared
  this machine. RSS and BEAM are process-wide and include memory retained
  between trials. Temp counts the output directory including staged input,
  excluding the original. Sampling every 50 ms can miss brief peaks.

## Reproduce

```sh
mix deps.get
mix compile
mix run scripts/storage-benchmark.exs 100000 3
mix run scripts/storage-benchmark.exs 1000000 3
```

The script emits one JSON line per trial and format. The input SHA-256
digests for this measurement were

* 100,000 points — `3da6def18d38e2185dd257c25933914593dde51eea28b7b658a32d3d5d6c12b9`
* 1,000,000 points — `a50fd4f7aac36c38aa8b1fff5e892ba98679ee7538830382e54ac22a8a90ff43`
