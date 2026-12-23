# k6ex

**k6ex is an Elixir library for load testing HTTP services and Phoenix applications.**
Write workloads with Elixir functions or the `K6Ex.DSL` macros, run them from
IEx, ExUnit or Mix, and inspect the results as Elixir data.

k6ex translates your workload into JavaScript and starts
[Grafana k6](https://k6.io) as a separate process. k6 generates traffic and
evaluates thresholds. By default, k6ex saves every sample for later analysis.
You can also run existing k6 scripts. Reading saved results works without k6.

[Hex package](https://hex.pm/packages/k6ex) · [API documentation](https://hexdocs.pm/k6ex/) · [Changelog](CHANGELOG.md)

## Install from Hex

k6ex requires Elixir 1.18 or newer and has no required Elixir dependencies.
Add it to the list returned by `deps/0` in your project's `mix.exs`.

```elixir
{:k6ex, "~> 0.2.0", only: [:dev, :test], runtime: false}
```

Fetch the library and install a verified copy of k6 for this project.

```sh
mix deps.get
mix k6ex.install
mix k6ex.doctor
```

If you already have k6 on your `PATH`, skip `mix k6ex.install`. k6ex checks
the `:k6_path` option first, then `.k6ex/bin`, then `PATH`. Add `/.k6ex/` to
`.gitignore` to keep the executable and local results out of version control.

For workloads written with the DSL, add `import_deps: [:k6ex]` to
`.formatter.exs`. If your CI runs Mix tasks with `MIX_ENV=prod`, see the
[GitHub Actions guide](docs/github-actions.md).

## Run a load test from Elixir

With a local server listening on port 4000, try this in `iex -S mix`. The test
runs five virtual users for ten seconds and requires the 95th percentile of
request durations to stay below 500 ms.

```elixir
workload =
  K6Ex.new("home")
  |> K6Ex.constant(vus: 5, duration: "10s")
  |> K6Ex.threshold("http_req_duration", "p(95)<500")
  |> K6Ex.get("/", name: "home")
  |> K6Ex.check("home is available", status: 200)
  |> K6Ex.sleep(1)

{:ok, run} = K6Ex.run(workload, base_url: "http://127.0.0.1:4000")
{:ok, summary} = K6Ex.Summary.build(run)
IO.puts(K6Ex.Summary.text(summary))
```

A successful run prints a summary like this.

```
Result    succeeded, thresholds passed
Requests  50 (4.97/s), 0.00% failed
Latency   p50 2.00ms  p95 34.76ms  p99 36.99ms  max 37.58ms
Checks    50 passed, 0 failed
Load      50 iterations, up to 5 VUs

Endpoints  count     p50      p95      p99  failed
home          50  2.00ms  34.76ms  36.99ms   0.00%
```

You can read `summary["latency_ms"]["p95"]` directly in your code.
If a threshold fails, `K6Ex.run/2` returns `{:error, %K6Ex.Error{}}` with the
recorded run in `error.run`.

To end a run early and keep what it measured, start it without blocking.

```elixir
{:ok, handle} = K6Ex.start(workload, base_url: "http://127.0.0.1:4000")
# Later, from any process
:ok = K6Ex.stop(handle)
{:error, %K6Ex.Error{kind: :cancelled, run: partial}} = K6Ex.await(handle)
```

When Phoenix runs in the same BEAM VM as your test, pass `telemetry: true` to
`K6Ex.run/2` to see how much time each route spends in database queries. For example, this
products page reads prices 40 times per request.

```
In the application  calls     mean      p95  queries  in queries  db wait
GET /products         409   5.91ms  10.36ms    41.00      4.52ms   0.91ms

Repeated queries
  GET /products reads prices 40.00 times per call
```

## Compatibility

- **Elixir** — tested with Elixir 1.18 on OTP 27 and Elixir 1.20 on OTP 29.
- **Grafana k6** — supported from 1.6.1 to below 3.0.0. CI tests 1.6.1 and 2.4.0.
- **Operating systems** — Linux and macOS. Windows is unsupported.

## Use the DSL and Mix tasks

For a reusable test, save the same workload as a module in `load/home.exs`.
You can also generate a starter with `mix k6ex.gen home`.

```elixir
defmodule HomeLoad do
  use K6Ex.DSL, name: "home"

  options do
    vus 5
    duration "10s"
    threshold "http_req_duration", "p(95)<500"
  end

  scenario do
    get "/", name: "home"
    check "home is available", status: 200
    sleep 1
  end
end
```

Once the module is loaded, pass `HomeLoad` to `K6Ex.run/2` in place of
`workload`. The Mix tasks can load the file for you. Start your local server
in another terminal (`mix phx.server` for Phoenix), then run the following
commands against a system you control.

```sh
mix k6ex.validate load/home.exs
mix k6ex.preview load/home.exs
mix k6ex.run load/home.exs --base-url http://127.0.0.1:4000
mix k6ex.inspect latest
```

The generator also supports `--type login`, `--type live` and `--type exunit`.

k6 inherits the environment of your application by default, so a script can read its
secrets. Pass `inherit_env: false` to `K6Ex.run/2`, or set it as a project default, to
give k6 only basic system variables and those in `:env`.

See [Running a workload safely](guides/running-workloads.md) for named profiles,
project defaults, environment variables, stopping early, retention modes and how to interpret incomplete measurements.
Use `--retention minimal` for summary-only runs. Keep samples for comparisons.

## What you can do

**Test a Phoenix application** with logins, LiveView, uploads and channels. See the
[Phoenix guide](guides/phoenix.md).

```elixir
scenario do
  login "/users/log-in",
    form: %{"user[email]" => env("LOAD_EMAIL"), "user[password]" => env("LOAD_PASSWORD")}

  live "/products", name: "products" do
    change "search", %{"query" => "lamp"}, expect: "Desk lamp"
    press "#product-1 button", expect: "Added"
    press "a#checkout", navigate: "/checkout"
    submit "order", %{"order[name]" => "Ada"}, expect: "Thank you"
  end
end
```

**Run it from ExUnit** and fail the test when a threshold or check fails:

```elixir
import K6Ex.ExUnit

@tag :load
@tag timeout: 120_000
test "the home page stays fast" do
  assert_load(HomeLoad, server: MyAppWeb.Endpoint)
end
```

**Describe realistic load** with extracted values, test data, mixed flows and think
time. See the [workload guide](guides/workloads.md).

**Find the limit** of what your application handles:

```
$ mix k6ex.limit load/home.exs --base-url http://127.0.0.1:4000
Handles about 425 iterations/s (425 requests/s). It failed at 450/s: http_req_duration p(95)<50
```

**Catch regressions** before they are merged. See
[GitHub Actions](docs/github-actions.md).

```sh
# First run the baseline revision, then repeat the run on the candidate revision.
mix k6ex.run load/home.exs --base-url http://127.0.0.1:4000 --target-alias ci
mix k6ex.baseline main
# After deploying the candidate locally
mix k6ex.run load/home.exs --base-url http://127.0.0.1:4000 --target-alias ci
mix k6ex.report latest --baseline main --max-regression-percent 30
```

**Keep your k6 scripts.** They run unchanged, and you can replace their load:

```elixir
K6Ex.run("test/load/checkout.js", vus: 100, duration: "30s")
```

**Look at every sample later**, over time and by endpoint. See the
[analytics guide](guides/analytics.md) and the [results guide](guides/results.md).

```elixir
{:ok, slow} =
  run
  |> K6Ex.Analytics.metric("http_req_duration")
  |> K6Ex.Analytics.group_by("name")
  |> K6Ex.Analytics.window("5s")
  |> K6Ex.Analytics.aggregate([:count, :p95])
  |> K6Ex.Analytics.collect()
```

To see it all at once, run
[a Phoenix application with a slow page](https://github.com/c2bw/k6ex/blob/main/examples/phoenix.exs)
or open the [Livebook notebooks](https://github.com/c2bw/k6ex/tree/main/notebooks).

## Browse runs

The [dashboard](https://github.com/c2bw/k6ex/tree/main/examples/dashboard) is a small Phoenix application that lists, charts and
compares saved runs. It is an example in the repository and not part of the package.

## Keep runs in object storage

`K6Ex.Results.publish/2` copies a finished run to S3 or Cloudflare R2, where other machines can list, open and
compare it. See the [object storage guide](guides/remote-storage.md).

## Optional Vortex storage

By default, k6ex stores samples as gzip-compressed JSON. For columnar storage,
add [Vortex](https://hex.pm/packages/vortex) to the same Mix environments as
k6ex and run `mix deps.get`.

```elixir
{:vortex, "~> 0.1.4", only: [:dev, :test]}
```

Choose the backend per run with `K6Ex.run(workload, storage: :vortex)` or use Mix.

```sh
mix k6ex.run load/home.exs --base-url http://127.0.0.1:4000 --storage vortex
mix k6ex.import samples.ndjson --storage vortex
```

Vortex can skip unneeded columns and filter metrics, time ranges and common
tags before copying data into Elixir. It requires a native library. See the
[results guide](guides/results.md) for build requirements and tradeoffs.

## Stability

Until version 1.0, a new minor version such as 0.2 can contain breaking changes. The
[changelog](CHANGELOG.md) lists each one with its replacement. Patch versions never
break anything on purpose.

This covers the documented modules and functions, the options of the Mix tasks and the
keys of their `--json` output. Every version also opens runs saved by earlier releases.
It does not cover the text for people, such as summaries, reports and error messages,
nor the generated scripts, nor the files inside a run directory. Read those with
`K6Ex.Results` and `K6Ex.Summary`.

## License

[MIT](LICENSE)
