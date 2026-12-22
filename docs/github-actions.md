# Regression checks in GitHub Actions

This job tests the application on each pull request against a baseline from
`main`, and shows the report on the job page. The baseline is an ordinary
directory, kept in the Actions cache.

```yaml
name: Load test

on:
  push:
    branches: [main]
  pull_request:

permissions:
  contents: read

jobs:
  load:
    runs-on: ubuntu-latest
    env:
      MIX_ENV: prod
      # Add DATABASE_URL and the other settings your release needs.
      SECRET_KEY_BASE: only-for-this-job-only-for-this-job-only-for-this-job-only-for-this-job
      PHX_SERVER: "true"
    steps:
      - uses: actions/checkout@v5
      - uses: erlef/setup-beam@v1
        with:
          elixir-version: "1.20.2"
          otp-version: "29.0"
      - uses: grafana/setup-k6-action@v1
        with:
          k6-version: "2.4.0"

      - uses: actions/cache/restore@v4
        with:
          path: .k6ex/baselines
          key: k6ex-baseline-${{ github.run_id }}
          restore-keys: k6ex-baseline-

      - run: mix deps.get
      - run: mix compile
      - run: mix k6ex.validate load/home.exs
      - name: Start the application
        run: |
          mix phx.server > server.log 2>&1 &
          curl --silent --output /dev/null --retry 30 --retry-delay 1 --retry-all-errors http://127.0.0.1:4000/

      - name: Run and report even if a threshold fails
        run: |
          status=0
          mix k6ex.run load/home.exs --base-url http://127.0.0.1:4000 \
            --target-alias ci --vus 5 --duration 30s \
            --no-retain-script --no-retain-logs || status=$?
          mix k6ex.report latest --baseline main --allow-missing-baseline \
            --max-regression-percent 30 --require-same-endpoints --output report.md || status=$?
          if test -f report.md; then cat report.md >> "$GITHUB_STEP_SUMMARY"; fi
          exit $status

      - if: github.ref == 'refs/heads/main'
        run: mix k6ex.baseline main
      - if: github.ref == 'refs/heads/main'
        uses: actions/cache/save@v4
        with:
          path: .k6ex/baselines
          key: k6ex-baseline-${{ github.run_id }}
```

The job runs `mix k6ex.*` with `MIX_ENV: prod`, so k6ex must be available there:
`{:k6ex, "~> 0.2.0", runtime: false}` without `:only`. Otherwise run those steps with
another `MIX_ENV`.

Hosted runners vary in speed between jobs. Start with a generous limit such as
30%, run for at least 30 seconds, and use a dedicated runner for tighter limits.
Recorded runs can contain URLs and other sensitive data, so think before
uploading `.k6ex` as an artifact.


This example assumes a clean runner with no earlier run directories. The cache
holds only the baseline. Its sample tags can contain full URLs, so use synthetic
data and keep credentials out of URLs. Use standard retention for the gate.
After bootstrapping, remove `--allow-missing-baseline` if a cache miss should
fail CI. Add `--require-same-workload` when candidate and baseline scripts must
match byte for byte.
