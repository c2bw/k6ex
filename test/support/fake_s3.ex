defmodule K6Ex.FakeS3 do
  @moduledoc false
  # The parts of S3 that publication uses, in memory. Unlike a real server it can fail on purpose,
  # and it records every request.

  @behaviour Plug
  import Plug.Conn

  @key "test-key"
  @secret "test-secret-that-must-not-leak"

  def start! do
    {:ok, state} =
      Agent.start_link(fn -> %{objects: %{}, requests: [], fault: fn _, _ -> nil end} end)

    {:ok, server} =
      Bandit.start_link(plug: {__MODULE__, state}, ip: :loopback, port: 0, startup_log: false)

    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    %{
      state: state,
      options: [
        endpoint: "http://127.0.0.1:#{port}",
        region: "test",
        credentials: {@key, @secret},
        timeout: 5_000
      ]
    }
  end

  def secret, do: @secret
  def objects(s3), do: Agent.get(s3.state, & &1.objects)
  def keys(s3), do: s3 |> objects() |> Map.keys() |> Enum.sort()
  def put(s3, key, object), do: Agent.update(s3.state, &put_in(&1.objects[key], object))

  def delete(s3, key),
    do: Agent.update(s3.state, &update_in(&1.objects, fn o -> Map.delete(o, key) end))

  @doc "Requests since the last call, oldest first, as `{method, key, bytes sent back}`."
  def requests(s3),
    do: Agent.get_and_update(s3.state, &{Enum.reverse(&1.requests), %{&1 | requests: []}})

  @doc "`fun` gets the method and key, and returns a status, `:drop`, `:lose_response` or nil."
  def fault(s3, fun), do: Agent.update(s3.state, &%{&1 | fault: fun})

  @impl true
  def init(state), do: state

  @impl true
  def call(conn, state) do
    [_bucket | path] = conn.path_info
    key = Enum.map_join(path, "/", &URI.decode/1)
    fault = Agent.get(state, & &1.fault).(conn.method, key)

    signed? =
      match?(["AWS4-HMAC-SHA256 Credential=" <> @key <> _], get_req_header(conn, "authorization"))

    conn =
      cond do
        not signed? -> error(conn, 403, "AccessDenied")
        is_integer(fault) -> error(conn, fault, "InternalError")
        fault == :drop -> exit(:shutdown)
        true -> answer(conn.method, key, conn, state)
      end

    if fault == :lose_response, do: exit(:shutdown)
    Agent.update(state, &%{&1 | requests: [{conn.method, key, size(conn)} | &1.requests]})
    if conn.state == :unset, do: raise("no answer")
    send_resp(conn)
  end

  defp size(conn), do: if(conn.method == "GET", do: IO.iodata_length(conn.resp_body), else: 0)

  defp answer("PUT", key, conn, state) do
    {body, conn} = read(conn, [])

    object = %{
      body: body,
      sha256: conn |> get_req_header("x-amz-meta-sha256") |> List.first()
    }

    [length] = get_req_header(conn, "content-length")

    cond do
      String.to_integer(length) != byte_size(body) ->
        error(conn, 400, "IncompleteBody")

      get_req_header(conn, "content-md5") != [Base.encode64(:crypto.hash(:md5, body))] ->
        error(conn, 400, "BadDigest")

      get_req_header(conn, "if-none-match") != ["*"] ->
        error(conn, 400, "Unconditional")

      true ->
        # One step, as conditional writes are atomic.
        Agent.get_and_update(state, fn s ->
          if is_map_key(s.objects, key),
            do: {false, s},
            else: {true, put_in(s.objects[key], object)}
        end)
        |> if(do: resp(conn, 200, ""), else: error(conn, 412, "PreconditionFailed"))
    end
  end

  defp answer("GET", "", conn, state) do
    %{"prefix" => prefix} = params = fetch_query_params(conn).query_params
    delimiter = params["delimiter"]
    objects = Agent.get(state, & &1.objects)
    # Small pages, so that every test with a few runs also tests continuation.
    start = String.to_integer(params["continuation-token"] || "0")

    names =
      for {key, object} <- Enum.sort(objects), String.starts_with?(key, prefix), uniq: true do
        rest = String.replace_prefix(key, prefix, "")

        case delimiter && String.split(rest, delimiter, parts: 2) do
          [directory, _] -> {:prefix, prefix <> directory <> delimiter}
          _ -> {:object, key, byte_size(object.body)}
        end
      end

    page = Enum.slice(names, start, 2)
    more? = length(names) > start + 2

    entries =
      Enum.map(page, fn
        {:prefix, name} ->
          "<CommonPrefixes><Prefix>#{URI.encode_www_form(name) |> String.replace("+", "%20")}</Prefix></CommonPrefixes>"

        {:object, key, size} ->
          "<Contents><Key>#{key}</Key><Size>#{size}</Size></Contents>"
      end)

    resp(conn, 200, [
      "<ListBucketResult><EncodingType>url</EncodingType><IsTruncated>#{more?}</IsTruncated>",
      if(more?, do: "<NextContinuationToken>#{start + 2}</NextContinuationToken>", else: ""),
      entries,
      "</ListBucketResult>"
    ])
  end

  defp answer(method, key, conn, state) when method in ["GET", "HEAD"] do
    case Agent.get(state, & &1.objects[key]) do
      nil ->
        error(conn, 404, "NoSuchKey")

      object ->
        etag = ~s("#{Base.encode16(:crypto.hash(:md5, object.body), case: :lower)}")

        conn =
          conn
          |> put_resp_header("etag", etag)
          |> put_resp_header("accept-ranges", "bytes")
          |> then(
            &if(object.sha256,
              do: put_resp_header(&1, "x-amz-meta-sha256", object.sha256),
              else: &1
            )
          )

        size = byte_size(object.body)

        case get_req_header(conn, "range") do
          ["bytes=" <> range] ->
            {first, last} = range(String.split(range, "-"), size)

            conn
            |> put_resp_header("content-range", "bytes #{first}-#{last}/#{size}")
            |> resp(206, binary_part(object.body, first, last - first + 1))

          [] ->
            resp(conn, 200, object.body)
        end
    end
  end

  defp range(["", last], size), do: {max(size - String.to_integer(last), 0), size - 1}
  defp range([first, ""], size), do: {String.to_integer(first), size - 1}

  defp range([first, last], size),
    do: {String.to_integer(first), min(String.to_integer(last), size - 1)}

  # Real servers repeat the key ID in some errors.
  defp error(conn, status, code),
    do:
      resp(
        conn,
        status,
        "<Error><Code>#{code}</Code><AWSAccessKeyId>#{@key}</AWSAccessKeyId></Error>"
      )

  defp read(conn, found) do
    case read_body(conn) do
      {:ok, body, conn} -> {IO.iodata_to_binary([found, body]), conn}
      {:more, body, conn} -> read(conn, [found, body])
    end
  end
end
