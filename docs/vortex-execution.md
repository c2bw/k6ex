# Native execution with Vortex

This is what k6ex uses from [Vortex](https://hex.pm/packages/vortex) 0.1.2, what it does itself, and what an
upstream change could improve. k6ex only calls documented functions, and works without the package.

## Capabilities

| Need | Vortex 0.1.2 | In k6ex |
| --- | --- | --- |
| Filters on metric, time, value and strings | `filter/2`, with pruning by zone statistics | Pushed. Always applied by the scan, never as a hint |
| Column selection | `select/2` | Only columns for filters, keys and aggregates are read |
| Row count, sum, mean, minimum, maximum | `aggregate/3`, `group_by/4` | Native |
| Standard deviation | `:stddev` of a sample | Native. The population value is derived from it |
| Exact quantiles | `{:quantile, column, share}`, holds the values, bounded by `:max_bytes` | Native up to `:max_exact_samples` |
| Conditional counts | `{:count, where: condition}` | Native, for rates and histogram buckets |
| Computed group keys | Integer arithmetic in `group_by/4` | Native time windows |
| Approximate quantiles | None | Values are extracted by column and counted in Elixir |
| Last value by another column | `:last` follows file order | Columns and Elixir, because timestamps can be out of order |
| Tags without a column | Text search in the JSON column | Rows are decoded in Elixir |
| Batches of columns | `Vortex.Cursor`, `Vortex.Array.to_columns/2` | Used for the `columns` strategy, one batch in memory |
| Array length, slices, typed buffers | `Array.length/1`, `slice/3`, `to_buffer/2` | Length only |
| Aggregates over a batch in memory | `Array.aggregate/3`, `Array.group_by/4` | Not needed, the scan aggregates directly |
| Arrow, Explorer, Nx | `Vortex.Arrow`, `Vortex.Explorer`, `Vortex.Nx` | Not used. `K6Ex.Analytics.table/1` returns plain maps |
| Statistics in the footer | `layout/2`, and `min/3` and `max/3` of whole columns | Not used, because every query selects a metric |
| Remote range reads | `Vortex.Storage` | Used for runs in object storage |

## Choosing a strategy

`K6Ex.Analytics.explain/1` shows the choice for a query.

1. **native** if all filters, keys and aggregates run in Vortex. Quantiles first count the matching
   samples. Too many of them continue as `columns` in the mode `:auto`.
2. **columns** if only the aggregation needs Elixir.
3. **rows** if a filter or a key needs a decoded tag, or a value condition exceeds 2^53, where
   the stored double is not exact.

Two results are only known to be right after a check, and otherwise run again:

- A null in a tag column can mean that the tag is missing, null or not a string. If a group has one, k6ex
  counts such samples in the JSON column, and uses `rows` if there are any.
- A sum that overflows is `:infinity` in Vortex. k6ex then uses `columns`, which reports an
  `:analysis_overflow` error or, for a mean, still finds the value.

Native work runs outside the BEAM schedulers. Files and cursors are closed when a reader ends,
stops early or raises. If its process is killed, Vortex releases them, which the tests check. No native array outlives
the batch that it belongs to.

## Suggestions for Vortex

In the order of their value to k6ex:

1. **A mergeable quantile sketch as an aggregate**, such as `{:quantile, :value, 0.95, accuracy: 0.01}`
   with DDSketch. The `columns` strategy exists mainly for this. A logarithm expression
   would also be enough, because `group_by` on the bin number builds the sketch.
2. **`{:last, column, by: other}`**, also known as `last_by` or `arg_max`, for gauges with unordered timestamps.
3. **Extraction of a field from a JSON text column**, or a map type. Filters and groups on custom
   tags would no longer need rows.
4. **Statistics of a finished scan**: rows and bytes read, and segments pruned. `explain/1`
   reports them as `:not_executed`, and there is no way to get them afterwards.
5. **Public partial aggregates** that can be stored and merged, for summaries that are
   prepared once and combined for longer windows.
6. **Plain object upload and download in `Vortex.Storage`**. It writes only Vortex files, so a program
   that keeps a manifest next to them needs a second S3 client.
7. **A faster `Array.from_rows/2`.** On batches of 16,384 rows with 14 columns, building column lists in Elixir and calling
   `from_columns/2` took about half the time.
