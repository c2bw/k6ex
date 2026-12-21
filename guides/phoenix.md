# Phoenix

## Log in and use LiveView

`login` submits a CSRF protected form, as made by `mix phx.gen.auth`. The steps after
it use the same session.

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

`live` loads the page, joins it over a real WebSocket and sends each event after the
previous one is answered. It keeps the page up to date like a browser does, so
`:expect` checks what a user would see, and `press` finds elements by CSS selector
and reads their `phx-click`, `phx-value-*` and `phx-target`.

* A link or redirect to another page must be announced with `:navigate`. Otherwise it
  fails the check `live NAME`, so being sent to a login page cannot go unnoticed.
  The events after it run on the new page.
* `click`, `submit` and `change` take `:target`, a selector inside the component that
  handles the event.
* `upload "input[type=file]", "photo.jpg", {:bytes, 200_000}, type: "image/jpeg"`
  uploads generated content. Follow it with the `submit` that consumes it.
* A rejected join, a crash or a timeout fails the check too. The first reason of each
  virtual user is in `execution.log`.

The metrics `liveview_join_duration` and `liveview_event_duration` can have
thresholds. Client hooks and other JavaScript do not run, and uploads directly to
external storage are not supported. See `K6Ex.LiveView` for all events.

## Channels

```elixir
channel "room:lobby", connect: %{"token" => env("TOKEN")} do
  push "new_message", %{"body" => "hello"}, reply: false
  await "new_message", expect: "hello"
  wait 1
end
```

`push` waits for a reply unless you pass `reply: false`. See `K6Ex.Channel`.

## From ExUnit

`assert_load` serves your endpoint on a free port, runs k6, and fails with the summary
when a check or threshold fails:

```elixir
defmodule MyApp.LoadTest do
  use MyApp.DataCase, async: false
  import K6Ex.ExUnit

  @moduletag :load
  @moduletag timeout: 120_000

  test "the product page stays fast" do
    assert_load(MyApp.ProductsLoad, server: MyAppWeb.Endpoint)
  end
end
```

Exclude the tag with `ExUnit.start(exclude: [:load])` and run `mix test --only load`.
See `K6Ex.ExUnit` for the Ecto sandbox and the limits of testing on one machine.

## Why is it slow?

With `:server`, k6ex listens to the telemetry of Phoenix, LiveView and Ecto during the
run. The summary shows for each route and callback

* the time inside the application. If it is far below what k6 measured, requests
  waited elsewhere
* the number of queries. When it grows with the data, a preload is missing
* the time in queries, and the part spent waiting for a database connection. If that
  is high, raise `pool_size` or hold connections for less time

`mix k6ex.report` with a baseline says which routes changed, such as "GET /products
went from 3 to 41 queries". Your application needs no changes, and SQL is never
recorded. See `K6Ex.Telemetry` for use outside ExUnit.

With the Ecto sandbox in shared mode, all requests share one connection. Query counts
are right, but the waiting time says nothing about production.
