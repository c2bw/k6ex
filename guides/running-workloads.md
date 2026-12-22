# Running a workload safely

## Check the workload first

Generate a starter and check the same trusted Elixir file that CI will run.

```sh
mix k6ex.gen home
mix k6ex.validate load/home.exs
mix k6ex.preview load/home.exs
```

Validation evaluates the file, resolves the scenario, validates references and
options, and generates JavaScript in memory. It checks for an iteration step and
the presence of variables referenced by `env/1`. Use `--skip-env` if secrets will
only be present in the job that launches k6. The validator does not contact the
target or start k6. Your Elixir code can perform arbitrary operations, so review
it first. k6 evaluates threshold expressions at run time.

DSL validation errors include a source file and line when available. In code,
match `{:error, %K6Ex.Error{kind: :invalid_specification, causes: causes}}`.
Each cause has a zero-based field path and a message. The optional `:source`
identifies the declaration. An invalid runtime option may instead identify
an atom in `error.field`. Values are omitted from this field.

Preview shows the declared load before overrides. Use `--json` for the outline
or `--js` to see the generated script. The latter can contain literal form data
and entire CSV datasets.

## Share project defaults

In `config/config.exs`, after importing Config, add project-specific settings.

```elixir
config :k6ex,
  base_url: "http://127.0.0.1:4000",
  results_dir: ".k6ex/runs",
  target_alias: "local",
  timeout: 120_000,
  retention: :standard,
  profiles: [
    smoke: [vus: 1, duration: "5s"],
    load: [vus: 20, duration: "1m"]
  ]
```

The other supported defaults are `:k6_path`, `:grace_period`, `:max_log_bytes` and
`:inherit_env`.
Timeout and grace period are milliseconds. Run options take precedence over
project defaults. A selected profile supplies both VUs and duration, replacing
the declared load, including stages. Explicit VUs or duration override the
corresponding profile value. Without a profile these two options go together.
Capacity searches set their own rate and reject profiles.

```sh
mix k6ex.run load/home.exs --profile smoke
mix k6ex.inspect latest
```

The equivalent Elixir option is `profile: :smoke`. The results directory also
applies to imports and latest-run lookup. Doctor probes the configured engine
and directory. It only connects to a target when given `--base-url` explicitly.

## Keep secrets from scripts

By default k6 inherits every environment variable of the application, and a script
can read them through `__ENV`. Turn this off for a run, or for the project with
`config :k6ex, inherit_env: false`.

```elixir
K6Ex.run("load/checkout.js",
  base_url: "http://127.0.0.1:4000",
  inherit_env: false,
  env: %{"LOAD_TOKEN" => System.fetch_env!("LOAD_TOKEN")}
)
```

The version check, the shell that supervises k6 and k6 itself then get only

- these variables of the application, if they are set: `PATH`, `HOME`, `TMPDIR`, `TZ`,
  `LANG`, `LC_ALL`, `SSL_CERT_FILE`, `SSL_CERT_DIR`, `HTTP_PROXY`, `HTTPS_PROXY`,
  `NO_PROXY`, `http_proxy`, `https_proxy` and `no_proxy`
- the variables in `:env`, which win over inherited ones. `false` unsets a variable,
  also one from this list
- what k6ex sets itself, such as `BASE_URL`

The shell may add its own, such as `PWD`. The environment is read when a run starts.
Options from `K6_` variables, such as `K6_VUS`, are not inherited either. A workload
that uses `env/1` needs those variables in `:env`. With Mix, name each one with
`--env`, which passes its current value on. Validate, run and limit accept it.

```sh
export LOAD_TOKEN=... LOAD_EMAIL=...
mix k6ex.validate load/home.exs --env LOAD_TOKEN
mix k6ex.run load/home.exs --env LOAD_TOKEN --env LOAD_EMAIL
```

Without `--env`, `mix k6ex.validate` reports the variables that k6 would not get.

**This is not a sandbox.** It only controls environment variables.

- A script can still read every file that the operating system user can read. This
  includes `.env` files and credentials below `HOME`. On Linux the environment of
  the application is also a file in `/proc`. `open()` in k6 1.6.1 and 2.4.0 fails to
  read it, but do not rely on that.
- It can still reach any network address, and send there what it has read.
- Proxy URLs can contain a user name and password, and are passed on. Unset them with
  `env: %{"HTTPS_PROXY" => false}`, for each variable you use.

Run scripts you do not trust as another user, in a container or on another machine.

## Stop a run early

`K6Ex.run/2` blocks until k6 has finished. `K6Ex.start/2` takes the same input and
options, and returns a handle.

```elixir
{:ok, handle} = K6Ex.start("load/checkout.js", vus: 20, duration: "10m")

# From any process, for example when an alert fires
:ok = K6Ex.stop(handle)

case K6Ex.await(handle) do
  {:ok, run} -> run
  {:error, %K6Ex.Error{kind: :cancelled, run: partial}} -> partial
end
```

- A stop sends TERM, and KILL after `:grace_period`. The run is saved with the
  engine status `cancelled` and the samples written so far. The `run` is `nil` when
  the stop came before the run directory existed.
- If k6 has already exited, the stop has no effect. Its results are stored
  completely and `await/2` returns them.
- The process that calls `start/2` owns the run. Only the owner can await it, and
  k6 stops when the owner ends. Start the run from a long-lived process if the
  caller, such as a web request, ends sooner.
- `await/2` waits forever by default. With a timeout it exits like `Task.await/2`.
  The run continues, and an owner that catches the exit can await again.
- The result is returned once. A second await returns an error of the kind
  `:already_awaited`.

## Decide what to retain

Choose `:retention` in Elixir or pass `--retention` to run or limit.

| Mode | Files after normal completion |
| --- | --- |
| standard | Samples, metrics, analysis, manifest, engine summary when available, bounded logs and generated scripts |
| debug | Standard files plus a copy of the input JavaScript file |
| minimal | Manifest, analysis and any application measurements |

In standard and debug modes, use `--no-retain-logs` and `--no-retain-script`
with the run task to narrow the selection. Minimal overrides both flags.
It removes the runner's script copy, logs, engine summary, metrics and samples
after analysis, including on threshold failure. It leaves the original script
alone. A finished minimal run has data state `summary_only`. You can inspect it
and generate an informational report. Sample queries, named baselines and
regression gates require retained data. A run that was stopped early stays
`partial`, also without its samples. If its cached analysis is lost, the
summary cannot be rebuilt.

**Minimal is a retention policy, not a sanitizer.** During execution data is
written to disk. A crash or unconfirmed process shutdown can leave temporary
files. Workload-created files are outside the policy. Names, threshold text,
URLs, identifiers and application measurements can still appear in summaries.
Keep secrets in environment references, use stable operation names without
personal data, ignore `/.k6ex/` in Git and review files before sharing.
CI baseline caches include samples. Use synthetic data there.

## Interpret the decision

The summary's `verdict` records execution, thresholds, checks and data status.
Its status follows engine success and availability of results. An imported run
has an unknown engine result and is inconclusive. A failed check alone can
coexist with a successful k6 exit. Set a checks threshold to enforce it in k6.
ExUnit rejects failed checks by default. Capacity search also rejects them
unless a checks threshold governs them.

HTTP failure rates require equal numbers of duration and failure observations
per endpoint. Inspect `failure_samples`, `failures` and `count`. Equal counts
cannot prove that each pair describes the same request. Unknown rates are null.
HTTP durations and socket durations each have a separate million-value budget for exact
quantiles. Beyond it the quantiles of that family are [approximate](results.md#large-runs), within 1%.
The summary's `quantiles` object names the method, and its `limits`
object reports exactness and groups folded into `(other)` after 200 names.

For an enforced report, use a complete successful baseline and candidate,
the same target alias, engine version and load profile, and at least 30 requests
by default. A missing established endpoint blocks comparison. One that drops
below the minimum yields insufficient evidence. Missing failure observations,
grouped endpoints and unavailable relative p95 changes also prevent a pass.
Known regressions still fail when other evidence is insufficient.

```sh
mix k6ex.report latest --baseline main --max-regression-percent 15 \
  --require-same-endpoints --require-same-workload
```

The first flag requires identical endpoint sets including low-volume endpoints.
The second compares the recorded script bytes by hash. Formatting or embedded
test data changes can invalidate it. It cannot verify external imports,
environment variables or database contents. In Elixir use
`require_same_endpoints: true` and `require_same_workload: true` in
`K6Ex.Report.build/2`. A metric-specific `K6Ex.Compare` policy still evaluates
only the selected statistic and records engine verdicts separately.

## Consume JSON

Select a parser by `kind` and `schema_version`. Version 1 covers run, summary,
report, comparison, statistics, application, limit and workload outline output.
Ignore extra keys. The [JSON schema](https://github.com/c2bw/k6ex/blob/main/docs/output-v1.schema.json)
specifies required fields and decision statuses. Internal analysis cache
versions are independent. Use the public readers to open historical runs.
