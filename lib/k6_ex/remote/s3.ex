defmodule K6Ex.Remote.S3 do
  @moduledoc false
  # The few requests of the S3 protocol that publication needs, with the optional `req` package.
  # Credentials never appear in errors or when this is inspected.

  @compile {:no_warn_undefined, [Req, Req.Response]}

  alias K6Ex.Error

  @derive {Inspect, only: [:endpoint, :bucket, :region]}
  @enforce_keys [:endpoint, :bucket, :region, :credentials]
  defstruct [:endpoint, :bucket, :region, :credentials, timeout: 60_000]

  # What one PUT can store. Larger objects need multipart uploads.
  @max_object 5 * 1024 * 1024 * 1024

  def max_object, do: @max_object

  def new(bucket, opts) do
    region = opts[:region] || env("AWS_REGION") || env("AWS_DEFAULT_REGION") || "us-east-1"

    endpoint =
      opts[:endpoint] || env("AWS_ENDPOINT_URL_S3") || env("AWS_ENDPOINT_URL") ||
        "https://s3.#{region}.amazonaws.com"

    timeout = Keyword.get(opts, :timeout, 60_000)

    with :ok <- loaded(),
         :ok <- endpoint(endpoint, opts[:allow_http] == true),
         true <- (is_binary(region) and is_integer(timeout) and timeout > 0) || :options,
         {:ok, credentials} <- credentials(Keyword.get(opts, :credentials, :env)) do
      {:ok,
       %__MODULE__{
         endpoint: String.trim_trailing(endpoint, "/"),
         bucket: bucket,
         region: region,
         credentials: credentials,
         timeout: timeout
       }}
    else
      :options -> invalid("The region must be a string and the timeout positive milliseconds")
      error -> error
    end
  end

  @doc "Whether an endpoint is on this computer, where plain HTTP is safe."
  def local?(endpoint), do: URI.parse(endpoint).host in ["localhost", "127.0.0.1", "::1"]

  @doc "Metadata of an object, or `:missing`."
  def head(s3, key) do
    with {:ok, response} <- request(s3, :head, key, []) do
      case response.status do
        200 ->
          {:ok,
           %{
             bytes: response |> header("content-length") |> integer(),
             sha256: header(response, "x-amz-meta-sha256")
           }}

        404 ->
          :missing

        _ ->
          refused(response, "read", key)
      end
    end
  end

  @doc "Reads a small object, or streams it to the file `:into`."
  def get(s3, key, opts \\ []) do
    into = if path = opts[:into], do: [into: File.stream!(path)], else: []

    with {:ok, response} <- request(s3, :get, key, into) do
      case response.status do
        200 when into != [] -> :ok
        200 -> {:ok, response.body}
        404 -> :missing
        _ -> refused(response, "read", key)
      end
    end
  end

  @doc """
  Creates an object, and never replaces one. A retry after a lost response finds
  its own object and gets `:exists`, so the caller has to compare it.
  """
  def create(s3, key, body, %{bytes: bytes, sha256: sha256, md5: md5}) do
    body = if match?({:file, _}, body), do: File.stream!(elem(body, 1), 65_536), else: body

    headers = [
      {"content-length", Integer.to_string(bytes)},
      {"content-md5", md5},
      {"if-none-match", "*"},
      {"x-amz-meta-sha256", sha256}
    ]

    with {:ok, response} <- request(s3, :put, key, body: body, headers: headers) do
      cond do
        response.status in 200..299 -> :ok
        # 409 is a write of the same key at the same time.
        response.status in [409, 412] -> :exists
        true -> refused(response, "write", key)
      end
    end
  end

  @doc "Names one level below a prefix that ends with a slash."
  def directories(s3, prefix, max, token \\ nil, found \\ []) do
    params =
      [{"delimiter", "/"}, {"encoding-type", "url"}, {"list-type", "2"}, {"prefix", prefix}] ++
        if(token, do: [{"continuation-token", token}], else: [])

    with {:ok, response} <- request(s3, :get, "", params: params) do
      if response.status == 200 do
        body = to_string(response.body)
        encoded? = body =~ "<EncodingType>url</EncodingType>"

        names =
          for [_, text] <- Regex.scan(~r{<CommonPrefixes>.*?<Prefix>(.*?)</Prefix>}s, body) do
            text = if encoded?, do: URI.decode(text), else: unescape(text)
            text |> String.replace_prefix(prefix, "") |> String.trim_trailing("/")
          end

        found = names ++ found
        next = Regex.run(~r{<NextContinuationToken>(.*?)</NextContinuationToken>}s, body)

        cond do
          length(found) > max ->
            {:error, :too_many}

          body =~ "<IsTruncated>true" and next ->
            directories(s3, prefix, max, unescape(List.last(next)), found)

          true ->
            {:ok, found}
        end
      else
        refused(response, "list", prefix)
      end
    end
  end

  defp request(s3, method, key, opts) do
    credentials = s3.credentials.()

    signature =
      [service: :s3, region: s3.region] ++
        [access_key_id: elem(credentials, 0), secret_access_key: elem(credentials, 1)] ++
        if(tuple_size(credentials) == 3 and elem(credentials, 2),
          do: [token: elem(credentials, 2)],
          else: []
        )

    path =
      Enum.map_join(
        String.split(key, "/"),
        "/",
        &URI.encode(&1, fn c -> URI.char_unreserved?(c) end)
      )

    options =
      [
        method: method,
        url: "#{s3.endpoint}/#{s3.bucket}" <> if(path == "", do: "", else: "/" <> path),
        aws_sigv4: signature,
        # Bytes as they are stored. Compressed samples stay compressed.
        raw: true,
        compressed: false,
        redirect: false,
        # Every request here can be repeated. Creating twice is refused by the server.
        retry: &retry?/2,
        max_retries: 3,
        retry_log_level: false,
        receive_timeout: s3.timeout
      ] ++ opts

    case Req.request(options) do
      {:ok, response} -> {:ok, response}
      {:error, error} -> failure("Object storage did not answer: #{reason(error)}", [error])
    end
  end

  defp retry?(_, %{status: status}), do: status in [408, 429, 500, 502, 503, 504]
  defp retry?(_, _), do: true

  defp reason(%{reason: reason}) when is_atom(reason), do: Atom.to_string(reason)
  defp reason(error), do: error.__struct__ |> Module.split() |> List.last()

  # Bodies of errors can repeat the key ID, so only the code is shown.
  defp refused(response, action, key) do
    code =
      case Regex.run(~r|<Code>([A-Za-z0-9]{1,64})</Code>|, body(response)) do
        [_, code] -> ", #{code}"
        _ -> ""
      end

    failure("Could not #{action} #{key}: status #{response.status}#{code}", [
      {:status, response.status}
    ])
  end

  defp body(%{body: body}) when is_binary(body), do: body
  defp body(_), do: ""

  defp header(response, name) do
    case Req.Response.get_header(response, name) do
      [value | _] -> value
      [] -> nil
    end
  end

  defp integer(nil), do: nil
  defp integer(text), do: String.to_integer(text)

  defp unescape(text) do
    Enum.reduce(
      [
        {"&lt;", "<"},
        {"&gt;", ">"},
        {"&quot;", "\""},
        {"&apos;", "'"},
        {"&#39;", "'"},
        {"&amp;", "&"}
      ],
      text,
      fn {entity, character}, text -> String.replace(text, entity, character) end
    )
  end

  defp loaded do
    if Code.ensure_loaded?(Req) and match?({:ok, _}, Application.ensure_all_started(:req)),
      do: :ok,
      else: failure("Object storage needs the optional package {:req, \"~> 0.5\"}", [])
  end

  defp endpoint(endpoint, allow_http?) do
    case is_binary(endpoint) && URI.parse(endpoint) do
      %URI{host: host, userinfo: nil, query: nil} = uri when is_binary(host) and host != "" ->
        cond do
          uri.scheme == "https" ->
            :ok

          uri.scheme == "http" and (allow_http? or local?(endpoint)) ->
            :ok

          true ->
            invalid("The endpoint must use https. For a trusted network set allow_http: true")
        end

      _ ->
        invalid("The endpoint must be a URL such as https://ACCOUNT.r2.cloudflarestorage.com")
    end
  end

  # A function, so that short-lived credentials are renewed, and nothing prints them.
  defp credentials(:env) do
    key = env("AWS_ACCESS_KEY_ID")
    secret = env("AWS_SECRET_ACCESS_KEY")

    if key && secret,
      do: credentials({key, secret, env("AWS_SESSION_TOKEN")}),
      else:
        invalid(
          "No credentials. Set AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY, or pass :credentials"
        )
  end

  defp credentials({key, secret} = pair) when is_binary(key) and is_binary(secret),
    do: {:ok, fn -> pair end}

  defp credentials({key, secret, token} = triple)
       when is_binary(key) and is_binary(secret) and (is_nil(token) or is_binary(token)),
       do: {:ok, fn -> triple end}

  defp credentials(function) when is_function(function, 0) do
    with {:ok, _} <- credentials(function.()), do: {:ok, function}
  end

  defp credentials(_) do
    invalid(
      "credentials is :env, {access_key_id, secret_access_key}, the same with a session token, " <>
        "or a function that returns one of these tuples"
    )
  end

  defp env(name), do: with("" <- System.get_env(name), do: nil)

  defp invalid(message), do: {:error, %Error{kind: :invalid_options, message: message}}

  defp failure(message, causes),
    do: {:error, %Error{kind: :remote_failure, message: message, causes: causes}}
end
