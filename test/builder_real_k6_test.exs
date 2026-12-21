defmodule K6Ex.BuilderRealK6Test do
  use ExUnit.Case, async: true

  alias K6Ex.Results

  @moduletag :real_k6

  test "exported and direct builder runs send the same requests and record passing checks" do
    assert System.find_executable("k6"), "k6 must be installed when K6EX_REAL_K6=1"
    root = Path.join(System.tmp_dir!(), "k6ex-builder-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    body = %{"note" => "è \" \x60\n ${literal}", "product_id" => 42}
    token = "local-only-secret"

    test =
      K6Ex.new("local checkout")
      |> K6Ex.constant(vus: 1, duration: "1s")
      |> K6Ex.threshold("checks", "rate==1")
      |> K6Ex.request_defaults(
        headers: %{"X-Token" => K6Ex.env("CHECKOUT_TOKEN"), "Accept" => "application/json"}
      )
      |> K6Ex.get("/products?q=two%20words", name: "products")
      |> K6Ex.check("available", status: 200)
      |> K6Ex.post("checkout",
        json: body,
        name: "checkout",
        headers: %{"accept" => "application/vnd.example+json"}
      )
      |> K6Ex.check("created", status: 201)
      |> K6Ex.sleep(1.05)

    script = Path.join(root, "checkout.js")
    assert :ok = K6Ex.export(test, script)
    assert File.read!(script) =~ "CHECKOUT_TOKEN"
    refute File.read!(script) =~ token

    expected_requests = [
      {"GET", "/api/products?q=two%20words", "application/json", token, nil, ""},
      {"POST", "/api/checkout", "application/vnd.example+json", token, "application/json", body}
    ]

    for input <- [script, test] do
      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, packet: :http_bin])

      {:ok, {_ip, port}} = :inet.sockname(listener)

      server =
        Task.async(fn ->
          try do
            [receive_request(listener, "200 OK"), receive_request(listener, "201 Created")]
          after
            :gen_tcp.close(listener)
          end
        end)

      {:ok, run} =
        K6Ex.run(input,
          base_url: "http://127.0.0.1:#{port}/api/",
          results_dir: Path.join(root, "runs"),
          env: %{"CHECKOUT_TOKEN" => token}
        )

      assert Task.await(server) == expected_requests
      {:ok, reopened} = Results.open(run.path)

      check_samples =
        reopened
        |> Results.samples(metric: "checks")
        |> Enum.map(&{&1.tags["check"], &1.value})

      assert check_samples == [{"available", 1}, {"created", 1}]
    end
  end

  defp receive_request(listener, status) do
    {:ok, socket} = :gen_tcp.accept(listener, 5_000)
    {:ok, {:http_request, method, {:abs_path, path}, _}} = :gen_tcp.recv(socket, 0, 5_000)
    headers = receive_headers(socket, %{})
    size = headers |> Map.get("content-length", "0") |> String.to_integer()
    :ok = :inet.setopts(socket, packet: :raw)

    body =
      if size == 0 do
        ""
      else
        {:ok, payload} = :gen_tcp.recv(socket, size, 5_000)
        JSON.decode!(payload)
      end

    :ok =
      :gen_tcp.send(
        socket,
        "HTTP/1.1 #{status}\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
      )

    :ok = :gen_tcp.close(socket)

    {Atom.to_string(method), path, headers["accept"], headers["x-token"], headers["content-type"],
     body}
  end

  defp receive_headers(socket, headers) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, :http_eoh} ->
        headers

      {:ok, {:http_header, _, key, _, value}} ->
        receive_headers(socket, Map.put(headers, key |> to_string() |> String.downcase(), value))
    end
  end
end
