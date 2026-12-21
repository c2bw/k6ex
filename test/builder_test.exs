defmodule K6Ex.BuilderTest do
  use ExUnit.Case, async: true

  alias K6Ex.Validator
  alias K6Ex.Compiler.JS

  test "emits a deterministic script with ordered requests, checks and repeated thresholds" do
    special = "á\"\x60\n${ignored}\u2028"

    test =
      K6Ex.new("checkout")
      |> K6Ex.ramp(
        start_vus: 0,
        stages: [[duration: "1s", target: 2], [duration: "250ms", target: 0]]
      )
      |> K6Ex.threshold("http_req_duration", "p(95)<500")
      |> K6Ex.threshold("checks", "rate==1")
      |> K6Ex.threshold("http_req_duration", "max<1000")
      |> K6Ex.request_defaults(
        headers: %{"Authorization" => K6Ex.env("TOKEN"), "User-Agent" => "k6ex"},
        tags: %{"pool" => "local"}
      )
      |> K6Ex.get("/products", name: "duplicate", headers: %{"user-agent" => ""})
      |> K6Ex.check(special, status: 200)
      |> K6Ex.check("", status: 200)
      |> K6Ex.sleep(0.25)
      |> K6Ex.post("checkout",
        json: %{"z" => [%{"value" => 1}, nil], "a" => special},
        name: "duplicate"
      )
      |> K6Ex.check("created", status: 201)

    assert :ok = Validator.validate(test)
    assert {:ok, js} = JS.compile(test)
    assert js == File.read!(Path.join(__DIR__, "fixtures/compiler/checkout.js"))
    assert {:ok, ^js} = JS.compile(test)
  end

  test "rejects invalid options with field paths in declaration order" do
    test =
      K6Ex.new("")
      |> K6Ex.constant(vus: -1, duration: "900ms")
      |> K6Ex.threshold(:checks, "")
      |> K6Ex.request_defaults(headers: %{"X-Bad" => "one\ntwo"}, tags: %{atom_key: ""})
      |> K6Ex.check("orphan", status: 600)
      |> K6Ex.get("https://elsewhere.test", json: %{})
      |> K6Ex.sleep(-0.3)
      |> K6Ex.sleep(1.0e300)
      |> K6Ex.post("/test", json: %{symbolic: true})

    assert {:error, errors} = Validator.validate(test)

    assert Enum.map(errors, & &1.path) == [
             [:name],
             [:profile, :vus],
             [:profile, :duration],
             [:thresholds, 0, :metric],
             [:thresholds, 0, :expression],
             [:request_defaults, :headers, "X-Bad"],
             [:request_defaults, :tags],
             [:steps, 0],
             [:steps, 0, :status],
             [:steps, 1, :path],
             [:steps, 1, :json],
             [:steps, 2, :seconds],
             [:steps, 3, :seconds],
             [:steps, 4, :json]
           ]

    assert {:error, ^errors} = JS.compile(test)
  end

  test "validates the profile, application-level path and environment references" do
    test = K6Ex.new("load") |> K6Ex.constant(vus: 2, duration: "1m30.5s")

    assert {:error, [%{path: [:profile]}]} = Validator.validate(K6Ex.new("missing"))

    assert {:error, [%{path: [:profile]}]} =
             test |> K6Ex.ramp(stages: [[duration: "5s", target: 1]]) |> Validator.validate()

    assert {:error, [%{path: [:profile, :stages]}]} =
             K6Ex.new("idle")
             |> K6Ex.ramp(start_vus: 0, stages: [[duration: "1s", target: 0]])
             |> Validator.validate()

    for path <- [
          "//host/path",
          "//host",
          "/../admin",
          "/%252e%252e/admin",
          "..%2fother",
          "/x%5Cy",
          "/x#fragment",
          "/x y",
          "/x%"
        ] do
      assert {:error, [%{path: [:steps, 0, :path]}]} =
               test |> K6Ex.get(path) |> Validator.validate()
    end

    for path <- ["/", "products", "/caf\u00e9?foo=%2F", "/a%25", "/a?dot=.."] do
      assert :ok = test |> K6Ex.get(path) |> Validator.validate()
    end

    assert {:error, [%{path: [:steps, 0, :headers, "Authorization"]}]} =
             test
             |> K6Ex.get("/", headers: %{"Authorization" => K6Ex.env("TOKEN-NAME")})
             |> Validator.validate()

    assert {:error, [%{path: [:steps, 2]}]} =
             test
             |> K6Ex.get("/")
             |> K6Ex.sleep(0)
             |> K6Ex.check("after sleep", status: 200)
             |> Validator.validate()

    assert {:error, [%{path: [:steps, 0, :json]}]} =
             test |> K6Ex.post("/") |> Validator.validate()

    assert :ok = test |> K6Ex.post("/", json: nil) |> Validator.validate()
    assert :ok = Validator.validate_base_url("http://[::1]:4000/prefix/")
    assert :ok = Validator.validate_base_url("https://localhost")

    for base_url <- [
          "",
          "ftp://localhost",
          "http://",
          "http://host:99999",
          "http://user@host",
          "http://host?a",
          "http://host#frag",
          "http://host/a%"
        ] do
      assert {:error, [%{path: [:base_url]}]} = Validator.validate_base_url(base_url)
    end
  end

  test "rejects undefined references, conflicting bodies and misplaced steps" do
    base = K6Ex.new("references") |> K6Ex.iterations(iterations: 1)
    paths = fn test -> test |> Validator.validate() |> elem(1) |> Enum.map(& &1.path) end
    token = K6Ex.var("token")

    for {build, path} <- [
          {&K6Ex.get(&1, K6Ex.template(["/", token])), [:steps, 0, :path]},
          {&K6Ex.get(&1, K6Ex.template(["//", K6Ex.env("HOST")])), [:steps, 0, :path]},
          {&K6Ex.get(&1, "/", headers: %{"a" => token}), [:steps, 0, :headers, "a"]},
          {&K6Ex.get(&1, "/", headers: %{"a" => K6Ex.template(["x\n", K6Ex.env("A")])}),
           [:steps, 0, :headers, "a"]},
          {&K6Ex.post(&1, "/", json: %{"a" => [token]}), [:steps, 0, :json]},
          {&K6Ex.post(&1, "/", json: 1, form: %{}), [:steps, 0, :form]},
          {&K6Ex.post(&1, "/", form: %{"a" => %{}}), [:steps, 0, :form, "a"]},
          {&K6Ex.put(&1, "/", []), [:steps, 0, :json]},
          {&K6Ex.post(&1, "/", body: K6Ex.field("users", "id")), [:steps, 0, :body]},
          {&K6Ex.extract(&1, "token", json: "a"), [:steps, 0]},
          {&(&1 |> K6Ex.get("/") |> K6Ex.extract("a b", json: "a")), [:steps, 1, :name]},
          {&(&1 |> K6Ex.get("/") |> K6Ex.extract("a", json: "a", css: "b")), [:steps, 1]},
          {&(&1 |> K6Ex.get("/") |> K6Ex.check("none", [])), [:steps, 1]},
          {&(&1 |> K6Ex.get("/") |> K6Ex.check("deep", json: %{"a" => %{}})),
           [:steps, 1, :json, "a"]},
          {&K6Ex.live(&1, "/", events: [:click]), [:steps, 0, :events, 0]},
          {&K6Ex.live(&1, "/", events: [K6Ex.LiveView.submit("save", %{"a" => token})]),
           [:steps, 0, :events, 0, :form, "a"]},
          {&K6Ex.data(&1, "users", [%{"a" => 1}, %{"b" => 1}]), [:data, 0, :rows]},
          {&K6Ex.data(&1, "users", []), [:data, 0, :rows]}
        ] do
      assert paths.(build.(base)) == [path]
    end

    rate = K6Ex.new("rate") |> K6Ex.rate(rate: 0, duration: "1s", start_vus: 3, max_vus: 2)
    assert paths.(rate) == [[:profile, :rate], [:profile, :start_vus]]

    assert paths.(K6Ex.new("few") |> K6Ex.iterations(vus: 2, iterations: 1)) == [
             [:profile, :iterations]
           ]
  end

  test "user text in new steps never becomes code" do
    text = "\"}`); ${process} \u2028 </script>"

    test =
      K6Ex.new("escape")
      |> K6Ex.iterations(iterations: 1)
      |> K6Ex.data(text, [%{text => text}])
      |> K6Ex.post("/", form: %{text => [text, K6Ex.field(text, text)]})
      |> K6Ex.check(text, body_contains: text, json: %{text => text})
      |> K6Ex.extract("__proto__", css: {text, text})
      |> K6Ex.live("/",
        name: text,
        events: [K6Ex.LiveView.click(text, %{text => text}, expect: text)]
      )

    assert {:ok, js} = JS.compile(test)
    # Every occurrence of the closing sequence keeps its quote escaped.
    refute js =~ ~r/(?<!\\)"\}`\); \$\{process\}/
    refute js =~ "\u2028"
  end

  test "requests without a name are grouped by method and path" do
    test =
      K6Ex.new("names")
      |> K6Ex.iterations(iterations: 1)
      |> K6Ex.data("users", [%{"id" => 1}])
      |> K6Ex.get("products?page=2")
      |> K6Ex.delete(K6Ex.template(["/users/", K6Ex.field("users", "id")]))

    assert {:ok, js} = JS.compile(test)
    assert js =~ ~s("name": "GET /products")
    assert js =~ ~s("name": "DELETE /users/{id}")
  end
end
