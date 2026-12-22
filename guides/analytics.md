# Analyze saved runs

`K6Ex.Analytics` answers questions about the samples of a run after it ended: how latency moved
over time, which endpoint was slow, or how two runs differ minute by minute. It works the
same for JSON and Vortex storage and needs neither k6 nor a server.

A query starts from a run and is built step by step. Nothing is read until `collect/1`,
`histogram/2` or `compare/2`, or until something enumerates a `stream/1`.

```elixir
alias K6Ex.Analytics

{:ok, result} =
  run
  |> Analytics.metric("http_req_duration")
  |> Analytics.where(scenario: "scenario-0")
  |> Analytics.group_by(["name", "method"])
  |> Analytics.aggregate([:count, :mean, :p95])
  |> Analytics.collect()

[%{"group" => %{"name" => _, "method" => _}, "values" => %{"p95" => p95}} | _] = result["rows"]
true = is_float(p95)
"ms" = result["unit"]
```

`Analytics.table/1` turns the rows into flat maps for charts and data frames. This ranks the
endpoints by p95.

```elixir
ranking = result |> Analytics.table() |> Enum.sort_by(& &1["p95"], :desc) |> Enum.take(5)
[%{"name" => _, "method" => _, "count" => _, "mean" => _, "p95" => _} | _] = ranking
```

## Over time

```elixir
{:ok, latency} =
  run
  |> Analytics.metric("http_req_duration")
  |> Analytics.window("30s")
  |> Analytics.aggregate([:samples_per_second, :p50, :p95, :p99])
  |> Analytics.collect()

[%{"window" => %{"elapsed_s" => start, "partial" => false}} | _] = latency["rows"]
true = start == 0
```

- A window includes its start and excludes its end. All arithmetic uses integer nanoseconds in UTC.
- Windows start at the first sample of the run in any metric, unless `:origin` says
  otherwise. Every metric of a run therefore has the same windows.
- Windows without samples are left out. `fill: true` adds them, with a count of 0.
- `"partial"` marks windows that the run or the time range covers only in part, usually the last one.
  Rates divide by the whole window, or by the part inside the range of `between/3`, so
  the rate of the last window of a run is too low.

### Streaming windows

k6 writes samples when a request ends, so timestamps in the file are not strictly in order. A window
is only final when no more samples for it can come. There are two ways to deal with that:

| | Reads | Memory | Out-of-order samples |
| --- | --- | --- | --- |
| `stream(query)` | Everything before the first row | All rows of the result | Always correct |
| `stream(query, max_lateness: "2s")` | Only as far as needed | Windows that are still open | Correct, or a `:late_sample` error |

```elixir
first_minutes =
  run
  |> Analytics.metric("http_req_duration")
  |> Analytics.window("10s")
  |> Analytics.aggregate([:mean, :p95])
  |> Analytics.stream(max_lateness: "5s")
  |> Enum.take(12)

12 = length(first_minutes)
```

A window is given out once a sample is `:max_lateness` newer than its end. It never changes later.
If a sample for it still arrives, the stream raises instead of dropping it. `between/3` is the better
choice for a part of the run that you know, because Vortex then skips the rest of the file.

## Metric types

What a number means depends on the type of the metric, and aggregates that have no meaning
are an error.

```elixir
value = fn metric, aggregate ->
  {:ok, %{"rows" => [row]}} =
    run |> Analytics.metric(metric) |> Analytics.aggregate(aggregate) |> Analytics.collect()

  row["values"] |> Map.values() |> hd()
end

# Requests: increments per second.
requests_per_second = value.("http_reqs", :per_second)
# Failures: the share of samples.
failed = value.("http_req_failed", :failure_rate)
# The mean of sampled values.
users = value.("vus", :mean)

true = requests_per_second > 0 and failed < 1 and users > 0
{:error, %K6Ex.Error{kind: :invalid_options}} =
  run |> Analytics.metric("vus") |> Analytics.aggregate(:sum) |> Analytics.collect()
```

`:count` counts samples, which is the number of requests only for metrics with one sample for
each request. `:sum` adds the increments of a counter. `:stddev` divides by n - 1, and
`:stddev_pop` by n.

## Distribution

```elixir
{:ok, %{"rows" => [%{"values" => %{"buckets" => buckets}}]}} =
  run
  |> Analytics.metric("http_req_duration")
  |> Analytics.histogram(boundaries: [10, 25, 50, 100, 250, 500, 1000], normalize: true)

8 = length(buckets)
```

A bucket includes its lower bound and excludes its upper bound. The first and the last are open, so
no sample is lost. Together with `window/2` this gives the data for a heat map.

## Compare runs over time

```elixir
{:ok, comparison} =
  Analytics.compare([run, other_run],
    metric: "http_req_duration",
    window: "1m",
    aggregate: :p95
  )

[%{"elapsed_s" => _, "runs" => [%{"state" => "observed"}, %{"state" => _}]} | _] =
  comparison["rows"]
```

The runs line up at their first samples. `"state"` tells a measured zero from a window without
samples (`"empty"`) and from one before or after the run (`"outside"`). `"differences"` lists
different load profiles, targets and versions. This shows how runs differ and is not a gate. Use
`K6Ex.Report` or `K6Ex.Compare` to pass or fail a build.

## Speed and memory

`explain/1` shows how a query would run, without reading a sample.

```elixir
{:ok, plan} =
  run
  |> Analytics.metric("http_req_duration")
  |> Analytics.where(name: "endpoint-3")
  |> Analytics.aggregate(:p95)
  |> Analytics.explain()

true = plan["strategy"] in ["native", "rows"]
```

| Strategy | Storage | What happens |
| --- | --- | --- |
| `native` | Vortex | The native engine filters, groups and aggregates. Elixir receives only the result |
| `columns` | Vortex | The native engine filters and decodes the needed columns, Elixir aggregates. For approximate quantiles, `:last`, `overflow: :other` and streams with `:max_lateness` |
| `rows` | JSON, Vortex | Elixir reads samples as maps. For Vortex only when a filter or key needs a tag without a column |

Vortex has columns for the tags `scenario`, `name`, `method`, `status`, `group` and
`expected_response`. Filters and groups on other tags read whole samples.
JSON always reads the whole file. See the [storage measurements](https://github.com/c2bw/k6ex/blob/main/docs/storage-benchmark.md).

All strategies give the same rows. Counts, bounds and exact quantiles are equal, and sums, means and
deviations agree to about nine digits, because the order of additions differs.

What a query keeps in memory:

- one accumulator for each row, at most `:max_rows` (100,000) and `:max_groups` (1,000)
- for exact quantiles, at most `:max_exact_samples` (100,000) values over all rows
- for approximate quantiles, at most `:max_sketch_bins` (2,000,000) bins over all rows
- never the samples themselves

Exceeding a limit is an `:analysis_limit` error that names the option to change. Samples are never
left out silently. `overflow: :other` puts groups beyond `:max_groups` into one row
with `"overflow" => true`. Vortex computes exact quantiles much faster than Elixir, so with
Vortex storage consider `quantile_mode: :exact` with a high `:max_exact_samples`. That takes
about 8 bytes of native memory for each sample.

See [large runs](results.md#large-runs) for how approximate quantiles work.

## How each function works

| Function | Reads | Memory | Quantiles |
| --- | --- | --- | --- |
| Query builders | Nothing | A small struct | |
| `Analytics.explain/1` | Manifest and metric definitions | Small | Names the plan, measures nothing |
| `Analytics.collect/1`, `histogram/2`, `compare/2` | All matching samples, before returning | Bounded by the options above | Exact, then approximate beyond the limit |
| `Analytics.stream/1` | As `collect/1`, at the first row | As `collect/1` | As `collect/1` |
| `Analytics.stream/2` with `:max_lateness` | While you take rows | Open windows | Exact or approximate for each window, named in the row |
| `Results.samples/2` | While you take samples | One batch, up to 16,384 samples for Vortex | |
| `Statistics.trend/2` | All matching samples | Bounded by its options | Exact by default, an error beyond the limit |
| `Summary.build/1` | Prepared totals | Small | Exact up to 1,000,000 requests |
| `Results.list/2` | Manifests | One entry for each run | |

With the strategy `native`, Vortex holds the values for exact quantiles outside the memory of the BEAM. It uses at most 256 MB and
64 bytes for each of `:max_exact_samples`, and otherwise the query fails with `:analysis_limit`.

## Problems

| Message | What to do |
| --- | --- |
| `has no meaning for a gauge` | The aggregate does not fit the metric type. The message lists those that do |
| `More than 1000 groups` | A tag has many values, often a URL. Give requests a `name`, filter, raise `:max_groups` or use `overflow: :other` |
| `More than 100000 rows` | Use longer windows or fewer groups |
| `A sample arrived 3.2s after newer ones` | Raise `:max_lateness` above that, or stream without it |
| `The run has no metric` | See `K6Ex.Results.metrics/1`. k6 records a metric only when it is used |
| `The native strategy cannot run this query` | Remove `strategy:`. `explain/1` gives the reason |
| A query is slow | See `"strategy"` and `"reason"` in `explain/1`. For JSON, consider [Vortex](results.md#choosing-storage) |

## Limits

- One query reads one metric, except for `:count` by `:metric`. Derived metrics, such as a ratio of two, take two queries.
- The mean of a gauge weighs every sample the same, however long the value lasted.
- Percentiles cannot be combined afterwards. Query the longer window or the whole group instead.
- Tags are compared as recorded. There are no patterns, ranges or lists of values.
- Values are floats in results. Integers beyond 2^53 stay exact only in `K6Ex.Results.samples/2`.
