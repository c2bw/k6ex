# k6ex dashboard

A small Phoenix LiveView application to browse, chart and compare the runs that k6ex recorded. It is an example of the public
API of [k6ex](../../README.md) and useful by itself. It needs no database, Grafana or Prometheus, and no Node.js.

It only reads. It cannot start tests, and never changes or deletes a run.

## Start

```sh
cd examples/dashboard
mix deps.get
mix dashboard.sample          # simulated runs, or --k6 for some with a verdict
mix run --no-halt
```

Open <http://localhost:4040>. For your own runs:

```sh
K6EX_RESULTS=/path/to/project/.k6ex/runs mix run --no-halt
```

| Variable | Default | |
| --- | --- | --- |
| `K6EX_RESULTS` | `.k6ex/runs` | Results directories and `s3://BUCKET/PREFIX` locations, separated by commas |
| `K6EX_CACHE` | `.k6ex/remote` | Copies of files from object storage |
| `DASHBOARD_PORT` | `4040` | |
| `DASHBOARD_BIND` | `127.0.0.1` | Address to listen on |
| `DASHBOARD_HOST` | `localhost` | Name in the address bar, when it is another one |
| `SECRET_KEY_BASE` | Random | Set it to keep pages connected over a restart |

Object storage takes its endpoint, region and keys from the `AWS_` variables of the
[object storage guide](../../guides/remote-storage.md).

**There is no login.** Everyone who can connect can read all runs, including the names of endpoints and your labels. Keep
the default address, or put a proxy with authentication and TLS in front.

## Container

From the root of the repository:

```sh
docker build -f examples/dashboard/Dockerfile -t k6ex-dashboard .
docker run --rm -p 127.0.0.1:4040:4040 -v "$PWD/.k6ex/runs:/runs:ro" --user "$(id -u)" k6ex-dashboard
```

k6ex creates run directories that only their owner can read, so the container has to run as that user.

## What it shows

- **Runs**, newest first, with the verdict of the test. A run without a verdict is not a failed one: imported samples do not
  record whether the test succeeded. Missing samples are marked separately.
- **A run**: totals, response time, throughput, failures, virtual users, dropped iterations, the distribution, endpoints, and
  database queries if the test recorded them.
- **A comparison** with a baseline, by the rules of `K6Ex.Report`. "Not comparable" means that load, target or k6
  version differ or were not recorded.

Below each chart is how its percentiles were calculated. "≈" marks approximate ones, which a chart uses beyond 100,000
requests.

## How it works

Every number comes from `K6Ex.Summary`, `K6Ex.Report` and `K6Ex.Analytics`. [`Dashboard.Queries`](lib/dashboard/queries.ex)
has all queries of the charts. They return at most 600 windows, whatever the size of the run, so no
page holds samples.

Queries run outside of the page process. Changing a filter stops the queries that it replaces, and leaving a page stops all
of them.

## Limits

- Runs stored as JSON are read once for each chart. That takes seconds per million samples. Use Vortex storage for large
  runs.
- JSON samples in object storage are downloaded only after a click. Copies stay in `K6EX_CACHE` until you delete them.
- The list of runs in object storage takes one request for each run.
- The summary lists up to 200 endpoints. A filter on others works with `?endpoint=NAME`.
- The dashboard is an example and not part of the Hex package. Copy it, and depend on a release of k6ex instead of `path:`.
