# Workloads

A workload is a load profile, thresholds and the steps of one iteration. Write it
with `K6Ex.DSL`, or build it as data with the functions of `K6Ex`. Both produce the
same `K6Ex.Test` and the same script.

```elixir
defmodule Checkout do
  use K6Ex.DSL, name: "checkout"

  options do
    rate rate: 50, duration: "30s", max_vus: 200
    threshold "http_req_duration", "p(95)<500"
    threshold "checks", "rate==1"
    data "users", K6Ex.CSV.read!("load/users.csv")
  end

  scenario do
    setup do
      post "/api/login", json: %{"password" => env("PASSWORD")}
      extract "token", json: "data.token"
    end

    one_of do
      weight 80 do
        get "/products", name: "products"
        sleep {1, 3}
      end

      weight 20 do
        post "/api/orders",
          json: %{"user" => field("users", "id")},
          headers: %{"Authorization" => template(["Bearer ", var("token")])}

        check "ordered", status: 201, json: %{"data.state" => "open"}
      end
    end
  end
end
```

`mix k6ex.export` shows the generated script before anything runs.

## Load

* `constant` keeps a number of virtual users busy. `ramp` changes it in stages.
* `rate` starts iterations at a fixed rate, however slow the target gets. Use it to
  measure latency at a known load.
* `iterations` runs a fixed number of iterations.

## Steps

* `get`, `post`, `put`, `patch` and `delete`, with `:json`, `:form` or `:body`.
  Requests without a `:name` are grouped as `GET /path`.
* `check` accepts `:status`, `:body_contains`, `:json`, `:max_duration_ms`, `:path`
  and `:not_path`. A failed check is only a measurement, until a threshold on
  `checks` makes it count.
* `extract` saves a `:json`, `:header` or `:css` value for `var`. A missing value
  fails an `extract NAME` check and skips the rest of the iteration.
* `sleep` pauses for seconds, or a random time within `{min, max}`.
* `one_of` picks one of several flows by weight in each iteration.
* `setup` runs once before the load. Its extracted values are available in every
  iteration, its cookies are not.
* `login`, `live` and `channel` are described in the [Phoenix guide](phoenix.md).

Rows given to `data` are written into the generated script, which is kept with the
results. Use `env` for secrets, and pass them to the run with `:env`.

## Build without the DSL

```elixir
test =
  K6Ex.new("checkout")
  |> K6Ex.constant(vus: 2, duration: "5s")
  |> K6Ex.threshold("http_req_duration", "p(95)<500")
  |> K6Ex.threshold("checks", "rate==1")
  |> K6Ex.get("/products", name: "products")
  |> K6Ex.check("products available", status: 200)
  |> K6Ex.sleep(0.25)
  |> K6Ex.post("/checkout", json: %{"product_id" => 42}, name: "checkout")
  |> K6Ex.check("order accepted", status: 201)

{:ok, js} = K6Ex.compile(test)
:ok = K6Ex.export(test, "load/checkout.js")
```

Use a server you control that implements those routes. The generated script
requires `BASE_URL` at runtime. Both `"items"` and `"/items"` append to a base
path, so they resolve to `http://127.0.0.1:4000/api/items` with that base URL's
`/api` prefix. A check records a measurement. A threshold on `checks` makes
failed checks affect the engine verdict. Ramp profiles use
`K6Ex.ramp(stages: [[duration: "1s", target: 2], [duration: "1s", target: 0]])`.
Use `K6Ex.env("TOKEN")` for header values resolved from the child environment.

```elixir
case K6Ex.run("tmp/local.js", base_url: "http://127.0.0.1:4000") do
  {:ok, run} -> run.path
  {:error, %K6Ex.Error{run: %K6Ex.Run{} = run}} -> run.path
  {:error, error} -> error.message
end
```

## Existing scripts

An existing script needs no changes. To choose its load from Elixir, pass `:vus`
and `:duration` together, or `--vus` and `--duration` on the command line:

```elixir
K6Ex.run("test/load/checkout.js", vus: 100, duration: "30s")
```

This replaces the whole load profile of the script, including stages, iterations and
scenarios, so k6 runs its default function. The manifest records it as
`load_override`. Load set through `:env`, such as `K6_VUS`, also reaches k6 but is not
recorded.

Workload files and scripts are trusted input: a `.exs` file runs as Elixir code.
