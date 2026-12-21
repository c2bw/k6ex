defmodule K6Ex.ScenarioTest do
  use ExUnit.Case, async: true

  alias K6Ex.{Results, Scenario, Test}
  alias K6Ex.Compiler.JS

  defp without_locations(test),
    do: %{test | locations: %{}, steps: Enum.map(test.steps, &%{&1 | source: nil})}

  defmodule EmptyScenario do
    use K6Ex.DSL
    @behaviour K6Ex.Scenario

    @impl true
    def scenario do
      scenario "empty" do
      end
    end
  end

  defmodule LocalLoopback do
    use K6Ex.DSL
    @behaviour K6Ex.Scenario

    @impl true
    def scenario do
      scenario "loopback" do
        ramp(start_vus: 1, stages: [[duration: "1s", target: 1]])
        threshold("checks", "rate==1")
        get("/health", name: "health")
        check("healthy", status: 200)
        sleep(1.05)
      end
    end
  end

  defmodule Checkout do
    use K6Ex.DSL
    @behaviour K6Ex.Scenario

    @impl true
    def scenario do
      path = "/products"

      scenario "checkout" do
        constant(vus: 1, duration: "2s")
        threshold("checks", "rate==1")
        request_defaults(headers: %{"X-Token" => env("TOKEN")})
        get(path)
        check("available", status: 200)
        sleep(0.25)
        post("/checkout", json: %{"id" => 42})
      end
    end
  end

  defmodule FlatCheckout do
    use K6Ex.DSL, name: "checkout"

    @path "/products"

    options do
      vus 1
      duration "2s"
      threshold "checks", "rate==1"
      request_defaults headers: %{"X-Token" => env("TOKEN")}
    end

    scenario do
      get @path
      check "available", status: 200
      sleep 0.25
      post "/checkout", json: %{"id" => 42}
    end
  end

  defmodule HalfProfile do
    use K6Ex.DSL

    options do
      vus 1
    end

    scenario do
      get "/"
    end
  end

  defmodule InvalidCallback do
    def scenario, do: %{}
  end

  defmodule RaisingCallback do
    def scenario, do: raise("private exception detail")
  end

  test "the DSL callback returns the same description and script as the builder" do
    manual =
      K6Ex.new("checkout")
      |> K6Ex.constant(vus: 1, duration: "2s")
      |> K6Ex.threshold("checks", "rate==1")
      |> K6Ex.request_defaults(headers: %{"X-Token" => K6Ex.env("TOKEN")})
      |> K6Ex.get("/products")
      |> K6Ex.check("available", status: 200)
      |> K6Ex.sleep(0.25)
      |> K6Ex.post("/checkout", json: %{"id" => 42})

    assert {:ok, resolved} = Scenario.resolve(Checkout)
    assert without_locations(resolved) == manual
    assert {:ok, js} = JS.compile(manual)
    assert {:ok, ^js} = JS.compile(Checkout.scenario())
    assert :ok = K6Ex.validate(Checkout)
    assert {:ok, ^js} = K6Ex.compile(Checkout)
    assert %Test{name: "empty", steps: [], profiles: []} = EmptyScenario.scenario()
  end

  test "the flat DSL form defines the same workload as the callback form" do
    assert without_locations(FlatCheckout.scenario()) == without_locations(Checkout.scenario())
    assert K6Ex.compile(FlatCheckout) == K6Ex.compile(Checkout)
    assert K6Ex.Scenario in FlatCheckout.__info__(:attributes)[:behaviour]

    assert HalfProfile.scenario().name == "K6Ex.ScenarioTest.HalfProfile"
    # Every function reports mistakes in the same way.
    output = Path.join(System.tmp_dir!(), "k6ex-never-written.js")

    for result <- [
          K6Ex.validate(HalfProfile),
          K6Ex.compile(HalfProfile),
          K6Ex.export(HalfProfile, output),
          K6Ex.run(HalfProfile)
        ] do
      assert {:error, %K6Ex.Error{kind: :invalid_specification, message: message} = error} =
               result

      assert [%{path: [:profile, :duration]}] = error.causes
      assert message =~ "scenario_test.exs:"
      assert message =~ "profile.duration: expected a finite positive duration"
    end

    refute File.exists?(output)

    assert {:error, %K6Ex.Error{kind: :invalid_specification, message: message}} =
             K6Ex.Limit.find(String)

    assert message =~ "scenario: expected a loaded module exporting scenario/0"
  end

  test "misplaced flat declarations identify the problem" do
    for {body, message} <- [
          {"scenario do\nend\noptions do\nend", "options must come before scenario"},
          {"options do\nend\noptions do\nend", "options may be declared once"},
          {"scenario do\nend\nscenario do\nend", "an unnamed scenario may be declared once"},
          {"options do\nget \"/\"\nend\nscenario do\nend", "expected a load option"}
        ] do
      name = "MisplacedDeclaration#{System.unique_integer([:positive])}"

      assert_raise CompileError, ~r/#{message}/, fn ->
        Code.compile_string("defmodule #{name} do\nuse K6Ex.DSL\n#{body}\nend")
      end
    end
  end

  @tag :tmp_dir
  test "exports a scenario module to JavaScript", %{tmp_dir: dir} do
    path = Path.join(dir, "checkout.js")
    assert :ok = K6Ex.export(Checkout, path)
    assert {:ok, expected} = K6Ex.compile(Checkout)
    assert File.read!(path) == expected
  end

  @tag :real_k6
  @tag :tmp_dir
  test "runs a DSL scenario module against a disposable loopback server", %{tmp_dir: dir} do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, packet: :http_bin])

    {:ok, {_ip, port}} = :inet.sockname(listener)

    server =
      Task.async(fn ->
        try do
          {:ok, socket} = :gen_tcp.accept(listener, 5_000)
          {:ok, {:http_request, :GET, {:abs_path, path}, _}} = :gen_tcp.recv(socket, 0, 5_000)
          drain_headers(socket)

          :ok =
            :gen_tcp.send(
              socket,
              "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok"
            )

          :ok = :gen_tcp.close(socket)
          path
        after
          :gen_tcp.close(listener)
        end
      end)

    assert {:ok, run} =
             K6Ex.run(LocalLoopback,
               base_url: "http://127.0.0.1:#{port}",
               results_dir: Path.join(dir, "runs")
             )

    assert Task.await(server) == "/health"
    assert {:ok, reopened} = Results.open(run.path)

    assert [%{tags: %{"check" => "healthy"}, value: 1}] =
             Enum.to_list(Results.samples(reopened, metric: "checks"))
  end

  defp drain_headers(socket) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, :http_eoh} -> :ok
      {:ok, {:http_header, _, _, _, _}} -> drain_headers(socket)
    end
  end

  test "invalid modules and callback outcomes return scenario errors" do
    assert {:error,
            [%{path: [:scenario], message: "expected a loaded module exporting scenario/0"}]} =
             Scenario.resolve(Test)

    assert {:error, [%{path: [:scenario], message: "scenario/0 must return a K6Ex.Test"}]} =
             Scenario.resolve(InvalidCallback)

    assert {:error, [%{path: [:scenario], message: "scenario/0 raised an exception"}]} =
             Scenario.resolve(RaisingCallback)

    assert {:error, %K6Ex.Error{kind: :invalid_specification, causes: [%{path: [:scenario]}]}} =
             K6Ex.run(InvalidCallback)
  end

  test "unknown declarations identify the source location" do
    assert_raise CompileError, ~r/expected a K6Ex builder call/, fn ->
      Code.compile_string(
        """
        defmodule UnknownWorkloadDeclaration do
          use K6Ex.DSL

          def workload do
            scenario "checkout" do
              fetch "/products"
            end
          end
        end
        """,
        "scenario.example.ex"
      )
    end
  end
end
