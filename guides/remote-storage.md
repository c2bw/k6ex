# Keep runs in object storage

A run is a local directory. Publish it to S3-compatible object storage to keep its history beyond one
machine, for example from CI. Runs are recorded locally first, and only finished runs can be published.

Add the client library, which k6ex uses only for this:

```elixir
{:req, "~> 0.5"}
```

```elixir
{:ok, run} = K6Ex.Results.latest()
{:ok, location} = K6Ex.Results.publish(run, destination: "s3://load-tests/shop")
# "s3://load-tests/shop/runs/M4b0znOfUcgg2NATp6em8g"

{:ok, runs} = K6Ex.Results.list("s3://load-tests/shop")
{:ok, run} = K6Ex.Results.open(location)
{:ok, summary} = K6Ex.Summary.build(run)
```

An opened run works everywhere a local one does, in `K6Ex.Summary`, `K6Ex.Report`, `K6Ex.Compare` and
`K6Ex.Analytics`.

## Connection

| Option | Environment | Default |
| --- | --- | --- |
| `:endpoint` | `AWS_ENDPOINT_URL_S3`, `AWS_ENDPOINT_URL` | Amazon S3 of the region |
| `:region` | `AWS_REGION`, `AWS_DEFAULT_REGION` | `"us-east-1"` |
| `:credentials` | `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN` | |

For Cloudflare R2 use its endpoint and the region `auto`:

```elixir
r2 = [endpoint: "https://ACCOUNT.r2.cloudflarestorage.com", region: "auto"]
K6Ex.Results.publish(run, [destination: "s3://load-tests/shop"] ++ r2)
```

`:credentials` also takes a function, for tokens from another library that expire. Vortex samples keep the
credentials that were valid when the run was opened, so open it again after they expire. Credentials files and
instance roles are not read. The keys need `PutObject` to publish, and `GetObject` and `ListBucket` to read.
k6ex never deletes objects.

Plain HTTP works only for this computer, or with `allow_http: true`. Requests use the form
`ENDPOINT/BUCKET/KEY`.

## What is published

```text
shop/runs/RUN-ID/
  samples.vortex        or samples.ndjson.gz
  metrics.json
  analysis.json         prepared totals for the summary
  summary.json          from k6, without the values that setup returned
  application.json      routes and tables, for tests in the same VM
  manifest.json         written last
```

Never the script, the log, or the host that recorded the run. `exclude: ["application"]` also leaves out what the
application did.

**The samples contain every tag that k6 recorded.** That includes `url`, with its query string, and your own tags. Do not
publish runs with tokens or personal data in URLs. The manifest contains the label, the source revision and the load
profile.

## Interrupted uploads

Objects are written one by one, with a checksum, and the manifest last. Object storage has no renaming of directories, so the
manifest is what makes a run exist.

- After an interruption, publish the same run again. It continues with what is missing. The local run is never
  changed.
- Until then `open/2` gives `:incomplete_publication`, and `list/2` shows the run with that `"problem"`.
- Nothing is ever replaced. If the destination has other data for the run, the error is `:remote_conflict`.
- To remove an abandoned upload, delete its `runs/RUN-ID/` with the tool of your provider. An empty manifest
  cannot exist, so every directory without `manifest.json` is one. A lifecycle rule cannot tell them apart from finished
  runs, so do not use one for this.

The server must support `If-None-Match: *` for uploads. Amazon S3, Cloudflare R2, MinIO and SeaweedFS do. One file can
have at most 5 GiB.

## Reading samples

| | Vortex | JSON |
| --- | --- | --- |
| `open(location)` | Queries read parts of the remote file | Everything but the samples works |
| `open(location, download: true)` | Copies the file, then reads locally | Copies the file, then reads locally |

k6ex never downloads samples without `download: true`. Look at the size first:

```elixir
run.manifest["publication"]["files"]["samples"]["bytes"]
```

How much a query reads depends on it. These are bytes received for a run of 10 minutes with 1 million samples in a file of
8.7 MB, each with a newly opened run:

| Query | Received |
| --- | --- |
| Open the run | 0.08 MB |
| Count samples of one metric | 0.6 MB |
| p95 of one metric for one minute | 1.2 to 2.3 MB |
| p95 of one metric for the whole run | 5.5 MB |

Values are most of the file and those of all metrics are stored together, so a filter on the metric does not
avoid them. A time range does, in steps of about 100,000 samples. Restrict the time with `K6Ex.Analytics.between/3` for large
runs, and use `download: true` for many queries over a whole run. An opened run keeps up to 8 MB of what it read in
memory.

Copies are in `.k6ex/remote`, or `:cache_dir`. They are checked against the manifest each time and used again while they are valid.
Nothing deletes them by itself. `K6Ex.Results.forget/1` deletes the copy of one run, and it is safe to delete the
whole directory while no run from it is in use.

## Problems

| Error | Reason |
| --- | --- |
| `:remote_failure`, `AccessDenied` | The keys do not permit this, or belong to another bucket |
| `:remote_failure`, `SignatureDoesNotMatch` | The secret, the region or the clock is wrong |
| `:remote_failure`, did not answer | Endpoint or network. k6ex already tried four times |
| `:not_found` | No run at this location. Take it from `list/2` |
| `:invalid_output` | An object is missing, or differs from the manifest |
