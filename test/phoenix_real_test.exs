defmodule K6Ex.PhoenixRealTest do
  use ExUnit.Case, async: true

  import K6Ex.ExUnit

  alias K6Ex.{LiveView, Results, Summary, TestApp}

  @moduletag :real_k6
  @moduletag :tmp_dir

  defmodule Session do
    use K6Ex.DSL, name: "session"

    options do
      iterations vus: 1, iterations: 1
      threshold "checks", "rate==1"
    end

    scenario do
      login "/login",
        form: %{"user[email]" => "a@example.test", "user[password]" => env("PASSWORD")}

      get "/home", name: "home"
      check "greets the user", body_contains: "Welcome a@example.test", path: "/home"

      live "/counter", name: "counter" do
        click "increment", %{"by" => "2"}, expect: "2"
        change "validate", %{"counter[name]" => "a&b"}, expect: "typing a&amp;b"
        submit "save", %{"counter[name]" => "é ok"}, expect: "saved é ok"
        wait 0.01
        click "load", %{}, expect: "loaded later"
        click "leave", %{}, navigate: "/login"
      end
    end
  end

  setup_all do
    Application.put_env(:k6ex, TestApp.Endpoint, TestApp.config())
    {:ok, _} = Application.ensure_all_started(:phoenix_live_view)
    start_supervised!({Phoenix.PubSub, name: TestApp.PubSub})
    start_supervised!(TestApp.Endpoint)
    :ok
  end

  setup %{tmp_dir: dir} do
    %{options: [server: TestApp.Endpoint, results_dir: dir, timeout: 30_000]}
  end

  defp once(name), do: K6Ex.new(name) |> K6Ex.iterations(iterations: 1)

  test "logs in with a CSRF token and drives a LiveView in the same session", context do
    run = assert_load(Session, [env: %{"PASSWORD" => "s3cret & safe"}] ++ context.options)
    assert run.manifest["threshold_verdict"] == "passed"

    {:ok, summary} = Summary.build(run)
    assert summary["checks"] == %{"passed" => 3, "failed" => 0, "failing" => []}

    assert Enum.map(summary["live_view"], & &1["name"]) ==
             ["counter increment", "counter join", "counter leave", "counter load"] ++
               ["counter save", "counter validate"]

    refute run.path |> Path.join("scenario.js") |> File.read!() =~ "s3cret"
  end

  test "reports a rejected login and every kind of LiveView failure", context do
    error =
      assert_raise ExUnit.AssertionError, fn ->
        assert_load(Session, [env: %{"PASSWORD" => "wrong"}] ++ context.options)
      end

    assert error.message =~ "k6 reported a threshold failure"
    assert error.message =~ "checks: rate==1"
    assert error.message =~ "logged in: 1 of 1"
    # Without a session the LiveView redirects while joining.
    assert error.message =~ "live counter: 1 of 1"

    login = fn test ->
      K6Ex.Phoenix.login(test, "/login",
        form: %{"user[email]" => "a", "user[password]" => "s3cret & safe"}
      )
    end

    failing = [
      {"missing text", "/counter", [LiveView.click("load", %{}, expect: "never")],
       "waiting for event load"},
      {"crash", "/counter", [LiveView.click("crash")], "the LiveView crashed"},
      {"moved", "/old-counter", [], "redirected to /counter"},
      {"unexpected", "/counter", [LiveView.click("leave")], "redirected to /login"},
      {"elsewhere", "/counter", [LiveView.click("leave", %{}, navigate: "/home")],
       "redirected to /login instead of /home"},
      {"after leaving", "/counter",
       [LiveView.click("leave", %{}, navigate: true), LiveView.click("load")],
       "/login is not a LiveView"},
      {"no element", "/shop", [LiveView.press("#nothing")], "no element matches #nothing"},
      {"wrong type", "/shop", [LiveView.upload("input[type=file]", "a.png", "x")],
       "the upload was rejected"},
      {"no upload", "/shop", [LiveView.upload("#reverse", "a.txt", "x")],
       "is not a LiveView upload"},
      {"stale text", "/shop",
       [LiveView.press("#drop", expect: "pear"), LiveView.press("#js", expect: "apple")],
       "waiting for event js"}
    ]

    failing
    |> Task.async_stream(
      fn {name, path, events, reason} ->
        test =
          once(name)
          |> login.()
          |> K6Ex.live(path, name: name, events: events, timeout: 1_000)

        options = [allow_failed_checks: true] ++ context.options
        run = assert_load(test, options)
        {:ok, summary} = Summary.build(run)
        assert [%{"name" => "live " <> ^name}] = summary["checks"]["failing"]
        assert File.read!(Path.join(run.path, "execution.log")) =~ reason
        assert run.manifest["threshold_verdict"] == "none"
      end,
      timeout: 30_000
    )
    |> Enum.each(&assert {:ok, _} = &1)
  end

  test "sends every method and body, and reuses extracted values and data rows", context do
    test =
      K6Ex.new("api")
      |> K6Ex.iterations(iterations: 3)
      |> K6Ex.threshold("checks", "rate==1")
      |> K6Ex.data("users", [
        %{"email" => "one,\"1\"", "age" => 1},
        %{"email" => "two", "age" => 9_007_199_254_740_993}
      ])
      |> K6Ex.post("/api/items",
        json: %{
          "email" => K6Ex.field("users", "email"),
          "age" => K6Ex.field("users", "age"),
          "note" => K6Ex.template(["for ", K6Ex.field("users", "email")]),
          "fixed" => 9_007_199_254_740_993
        }
      )
      |> K6Ex.check("created",
        status: 201,
        max_duration_ms: 20_000,
        json: %{
          "data.echo.email" => K6Ex.field("users", "email"),
          "data.echo.note" => K6Ex.template(["for ", K6Ex.field("users", "email")])
        }
      )
      |> K6Ex.check("kept the fixed integer", body_contains: ~s("fixed":9007199254740993))
      |> K6Ex.extract("id", json: "data.id")
      |> K6Ex.extract("token", header: "X-Request-Token")
      |> K6Ex.get(K6Ex.template(["/api/items/", K6Ex.var("id"), "?v=", K6Ex.var("id")]),
        headers: %{"Authorization" => K6Ex.template(["Bearer ", K6Ex.var("token")])}
      )
      |> K6Ex.check("round trip", json: %{"id" => K6Ex.var("id"), "token" => "Bearer Hdr/1"})
      |> K6Ex.put("/api/items/7", form: %{"tags[]" => ["a b", "c&d"], "id" => K6Ex.var("id")})
      |> K6Ex.check("put", json: %{"method" => "PUT", "params.tags.1" => "c&d"})
      |> K6Ex.patch("/api/items/7", json: %{"ok" => true})
      |> K6Ex.check("patch", json: %{"method" => "PATCH", "params.ok" => true})
      |> K6Ex.delete("/api/items/7")
      |> K6Ex.check("delete", json: %{"method" => "DELETE"})
      |> K6Ex.post("/api/raw", body: K6Ex.template(["<", K6Ex.var("token"), ">"]))
      |> K6Ex.check("raw", body_contains: "raw:<Hdr/1>")
      |> K6Ex.get("/login", name: "page")
      |> K6Ex.extract("action", css: {"form", "action"})
      |> K6Ex.get("/api/slow", name: "slow")

    run = assert_load(test, context.options)
    {:ok, summary} = Summary.build(run)
    assert summary["checks"]["passed"] == 21
    assert summary["iterations"] == 3

    emails =
      run
      |> Results.samples(metric: "http_reqs", tags: %{"name" => "GET /api/items/{id}"})
      |> Enum.count()

    assert emails == 3
    slow = Enum.find(summary["endpoints"], &(&1["name"] == "slow"))
    assert slow["latency_ms"]["p50"] >= 60
  end

  test "a missing value fails a check and skips the rest of the iteration", context do
    test =
      once("missing")
      |> K6Ex.get("/api/slow", name: "slow")
      |> K6Ex.extract("token", json: "data.token")
      |> K6Ex.get("/home", name: "never", headers: %{"x-token" => K6Ex.var("token")})

    error = assert_raise ExUnit.AssertionError, fn -> assert_load(test, context.options) end
    assert error.message =~ "1 checks failed"
    assert error.message =~ "extract token: 1 of 1"
    refute error.message =~ "never"
  end

  test "keeps a constant arrival rate", context do
    test =
      K6Ex.new("rate")
      |> K6Ex.rate(rate: 20, duration: "1s", start_vus: 2, max_vus: 5)
      |> K6Ex.get("/login", name: "login")
      |> K6Ex.check("ok", status: 200)

    run = assert_load(test, context.options)
    {:ok, summary} = Summary.build(run)
    completed = summary["iterations"]
    dropped = summary["dropped_iterations"]

    # k6 drops an iteration when no virtual user is free, as on a busy CI machine.
    assert completed > 0
    assert (completed + dropped) in 19..21

    # The export of k6 has its own totals, and leaves out a counter that stayed at 0.
    engine = run.path |> Path.join("summary.json") |> File.read!() |> JSON.decode!()
    assert engine["metrics"]["iterations"]["count"] == completed
    assert (get_in(engine, ["metrics", "dropped_iterations", "count"]) || 0) == dropped
    assert summary["max_vus"] in 2..5
    assert is_float(summary["requests"]["per_second"])
  end

  defmodule Shopping do
    use K6Ex.DSL, name: "shopping"

    options do
      iterations vus: 2, iterations: 6
      threshold "checks", "rate==1"
    end

    scenario do
      setup do
        post "/api/items", json: %{"from" => "setup"}
        check "created once", status: 201
        extract "id", json: "data.id"
      end

      one_of do
        weight 1 do
          get "/api/queries/2", name: "never"
        end

        weight 1_000_000 do
          live "/shop", name: "shop" do
            press "#reverse", expect: "[3:plum]"
            press "#item-2 button", expect: "pear picked 2"
            press "#item-2 button", expect: "pear picked 4"
            click "pick", %{"by" => "5"}, target: "#item-3", expect: "plum picked 5"
            press "#drop", expect: "pear picked 4"
            press "#js", expect: "js 7"
            press "#sort", expect: "sort name"
            upload "input[type=file]", "notes.txt", {:bytes, 150_000}, type: "text/plain"
            submit "save", %{}, expect: "saved notes.txt 150000"
            press "#cart", navigate: "/cart", expect: "Cart"
            press "#pay", expect: "paid"
          end

          channel template(["room:", var("id")]),
            name: "room",
            connect: %{"user" => "ada"},
            params: %{"secret" => "yes"} do
            push "echo", %{"text" => var("id")}, expect: "a/b c"
            push "shout", %{"text" => "hi"}, reply: false
            await "shouted", expect: "ada"
            wait 0.01
          end
        end
      end

      sleep {0.01, 0.02}
    end
  end

  test "drives components, navigation, uploads and channels, and explains the app", context do
    run = assert_load(Shopping, context.options)
    {:ok, summary} = Summary.build(run)
    assert summary["checks"]["failed"] == 0
    # One setup check, and a LiveView and a channel check in each iteration.
    assert summary["checks"]["passed"] in 7..13

    assert [%{"count" => 1}] =
             Enum.filter(summary["endpoints"], &(&1["name"] == "POST /api/items"))

    names = Enum.map(summary["live_view"], & &1["name"])
    assert "shop pick" in names and "shop pay" in names and "room join" in names
    assert summary["application"]["vm"]["memory_max_bytes"] > 0
    # k6 writes what setup returned into its summary. It can be a token.
    k6 = run.path |> Path.join("summary.json") |> File.read!() |> JSON.decode!()
    assert is_map(k6["metrics"])
    refute is_map_key(k6, "setup_data")
  end

  test "rejects a channel join and a missing setup value", context do
    options = [allow_failed_checks: true] ++ context.options
    channel = once("channel") |> K6Ex.channel("room:1", name: "room", connect: %{"user" => "a"})
    run = assert_load(channel, options)
    assert File.read!(Path.join(run.path, "execution.log")) =~ "the join was rejected"

    refused = once("refused") |> K6Ex.channel("room:1", name: "room")
    run = assert_load(refused, options)
    assert File.read!(Path.join(run.path, "execution.log")) =~ "status 403"

    setup =
      once("setup")
      |> K6Ex.setup(fn flow ->
        flow |> K6Ex.get("/api/slow") |> K6Ex.extract("id", json: "id")
      end)
      |> K6Ex.get("/login", name: "never")

    assert_raise ExUnit.AssertionError, fn -> assert_load(setup, context.options) end
  end
end
