defmodule K6Ex.Bench.Dataset do
  @moduledoc false
  # Deterministic k6 NDJSON of any size. Every chunk has its own random state, derived
  # from the seed and the chunk number, so chunks are made in parallel and only a few are
  # in memory. The same options always give the same bytes.

  @epoch 1_767_225_600_000_000_000
  @chunk 5_000

  @defaults %{
    profile: :http,
    samples: 10_000,
    seed: 1,
    endpoints: 20,
    scenarios: 3,
    duration_s: 600,
    vus: 50,
    cardinality: 1_000,
    failure_rate: 0.01,
    latency: :lognormal,
    timestamps: :uniform,
    order: :source,
    metadata: false
  }

  @profiles %{
    http: %{},
    cardinality: %{endpoints: 5_000, cardinality: 1_000_000, metadata: true},
    metrics: %{endpoints: 10},
    phoenix: %{endpoints: 12}
  }

  @choices %{
    profile: Map.keys(@profiles),
    latency: [:lognormal, :normal, :uniform, :pareto],
    timestamps: [:uniform, :ramp, :burst],
    order: [:source, :sorted, :random]
  }

  @http ~w(http_req_blocked http_req_connecting http_req_tls_handshaking http_req_sending
           http_req_waiting http_req_receiving)

  @declarations [
    {"http_reqs", "counter", "default"},
    {"http_req_duration", "trend", "time"},
    {"http_req_blocked", "trend", "time"},
    {"http_req_connecting", "trend", "time"},
    {"http_req_tls_handshaking", "trend", "time"},
    {"http_req_sending", "trend", "time"},
    {"http_req_waiting", "trend", "time"},
    {"http_req_receiving", "trend", "time"},
    {"http_req_failed", "rate", "default"},
    {"checks", "rate", "default"},
    {"iterations", "counter", "default"},
    {"iteration_duration", "trend", "time"},
    {"data_sent", "counter", "data"},
    {"data_received", "counter", "data"},
    {"vus", "gauge", "default"},
    {"vus_max", "gauge", "default"},
    {"orders", "counter", "default"},
    {"cart_value", "trend", "default"},
    {"queue_depth", "gauge", "default"},
    {"cache_hit", "rate", "default"},
    {"channel_join_duration", "trend", "time"},
    {"channel_push_duration", "trend", "time"},
    {"liveview_join_duration", "trend", "time"},
    {"liveview_event_duration", "trend", "time"}
  ]

  def epoch, do: @epoch
  def profiles, do: Map.keys(@profiles)

  @doc "The option value with this name. Does not depend on which atoms already exist."
  def choice!(key, name) do
    allowed = Map.fetch!(@choices, key)

    Enum.find(allowed, &(Atom.to_string(&1) == name)) ||
      raise ArgumentError, "#{key} must be one of #{Enum.join(allowed, ", ")}"
  end

  @doc "Checks options and fills in the defaults of the profile."
  def config(opts) do
    opts = Map.new(opts)
    profile = Map.get(opts, :profile, :http)
    unknown = Map.keys(opts) -- Map.keys(@defaults)
    if unknown != [], do: raise(ArgumentError, "unknown dataset options #{inspect(unknown)}")

    config = @defaults |> Map.merge(Map.get(@profiles, profile, %{})) |> Map.merge(opts)

    for {key, allowed} <- @choices, config[key] not in allowed do
      raise ArgumentError, "#{key} must be one of #{inspect(allowed)}"
    end

    for key <- ~w(samples endpoints scenarios duration_s vus cardinality)a,
        not (is_integer(config[key]) and config[key] > 0) do
      raise ArgumentError, "#{key} must be a positive integer"
    end

    if not (is_integer(config.seed) and is_number(config.failure_rate) and
              config.failure_rate >= 0 and config.failure_rate <= 1 and
              is_boolean(config.metadata)) do
      raise ArgumentError, "invalid seed, failure rate or metadata option"
    end

    config
  end

  @doc "Streams the file as iodata, one chunk of samples at a time."
  def stream(opts) do
    config = config(opts)
    chunks = div(config.samples + @chunk - 1, @chunk)

    points =
      0..(chunks - 1)
      |> Task.async_stream(&chunk(&1, chunks, config),
        max_concurrency: min(System.schedulers_online(), 8),
        timeout: :infinity
      )
      |> Stream.map(fn {:ok, data} -> data end)

    Stream.concat([declarations()], points)
  end

  @doc "Writes the file and returns its size and SHA-256 digest."
  def write!(path, opts) do
    {hash, bytes} =
      File.open!(path, [:write, :raw, :binary], fn file ->
        Enum.reduce(stream(opts), {:crypto.hash_init(:sha256), 0}, fn data, {hash, bytes} ->
          :ok = :file.write(file, data)
          {:crypto.hash_update(hash, data), bytes + IO.iodata_length(data)}
        end)
      end)

    %{bytes: bytes, sha256: hash |> :crypto.hash_final() |> Base.encode16(case: :lower)}
  end

  defp declarations do
    IO.iodata_to_binary(
      for {name, type, contains} <- @declarations do
        ~s({"type":"Metric","data":{"name":"#{name}","type":"#{type}","contains":"#{contains}",) <>
          ~s("thresholds":[],"submetrics":null},"metric":"#{name}"}\n)
      end
    )
  end

  defp chunk(index, chunks, config) do
    wanted = min(@chunk, config.samples - index * @chunk)
    # Small numbers in a seed tuple only swap the chunks of one seed with those of the next.
    random = :rand.seed_s(:exsss, :erlang.phash2({config.seed, index}, 4_294_967_296))
    span = config.duration_s * 1.0e9 / chunks

    {_, points} =
      Stream.iterate(0, &(&1 + 1))
      |> Enum.reduce_while({random, {0, []}}, fn n, {random, {count, points}} ->
        if count >= wanted do
          {:halt, {random, Enum.drop(points, count - wanted)}}
        else
          # Position in the run, from 0 to 1.
          at = (index + min(n * 13 / @chunk, 0.999)) / chunks
          {time, random} = time(at, span, config, random)
          {new, random} = iteration(config, time, n + index * @chunk, random)
          {:cont, {random, {count + length(new), Enum.reverse(new, points)}}}
        end
      end)

    points = Enum.reverse(points)
    points = if config.order == :sorted, do: Enum.sort_by(points, &elem(&1, 1)), else: points
    IO.iodata_to_binary(Enum.map(points, &line(&1, config)))
  end

  # k6 writes groups of samples as requests end, so times are only nearly ordered.
  defp time(_at, _span, %{order: :random} = config, random) do
    {u, random} = :rand.uniform_s(random)
    {@epoch + trunc(u * (config.duration_s * 1.0e9 - 1)), random}
  end

  defp time(at, span, config, random) do
    {u, random} = :rand.uniform_s(random)
    at = shape(config.timestamps, at)
    jitter = if config.order == :sorted, do: 0, else: u * min(span / 50, 5.0e7)

    {@epoch + trunc(min(at * config.duration_s * 1.0e9 + jitter, config.duration_s * 1.0e9 - 1)),
     random}
  end

  defp shape(:uniform, at), do: at
  # More samples per second towards the end.
  defp shape(:ramp, at), do: :math.sqrt(at)
  # Ten short bursts.
  defp shape(:burst, at) do
    step = trunc(at * 10)
    (step + (at * 10 - step) * 0.2) / 10
  end

  defp iteration(%{profile: :phoenix} = config, time, n, random) do
    {http, random} = http(config, time, n, random)
    {page, random} = pick(config.endpoints, random)
    {join, random} = latency(config, 12.0, random)
    {event, random} = latency(config, 6.0, random)
    {push, random} = latency(config, 3.0, random)
    {which, random} = pick(4, random)
    base = [{"group", ""}, {"scenario", scenario(config, n)}]
    live = [{"name", "live-#{page}"} | base]
    room = [{"name", "room:#{page}"} | base]

    {http ++
       [
         {"liveview_join_duration", time, join, live},
         {"liveview_event_duration", time, event,
          [{"event", elem({"search", "save", "validate", "delete"}, which)} | live]},
         {"channel_join_duration", time, join / 2, room},
         {"channel_push_duration", time, push, [{"event", "new_message"} | room]}
       ], random}
  end

  defp iteration(%{profile: :metrics} = config, time, n, random) do
    {http, random} = http(config, time, n, random)
    {region, random} = pick(5, random)
    {value, random} = latency(config, 40.0, random)
    {depth, random} = pick(200, random)
    {hit, random} = :rand.uniform_s(random)
    tags = [{"scenario", scenario(config, n)}, {"region", "region-#{region}"}]
    # A sparse tag, and samples without tags.
    sparse = if rem(n, 7) == 0, do: [{"experiment", "b"} | tags], else: tags

    {http ++
       [
         {"orders", time, rem(n, 3) + 1, sparse},
         {"cart_value", time, value, sparse},
         {"queue_depth", time, depth, nil},
         {"cache_hit", time, if(hit < 0.8, do: 1, else: 0), tags}
       ], random}
  end

  defp iteration(config, time, n, random), do: http(config, time, n, random)

  defp http(config, time, n, random) do
    {endpoint, random} = pick(config.endpoints, random)
    # Each endpoint has its own typical latency.
    {duration, random} = latency(config, 20.0 + rem(endpoint * 37, 200), random)
    {u, random} = :rand.uniform_s(random)
    {share, random} = :rand.uniform_s(random)
    failed? = u < config.failure_rate
    status = if failed?, do: elem({"500", "503", "429"}, rem(n, 3)), else: "200"
    method = if rem(endpoint, 4) == 3, do: "POST", else: "GET"
    scenario = scenario(config, n)
    {extra, url, random} = extra(config, endpoint, n, random)

    tags =
      [
        {"expected_response", if(failed?, do: "false", else: "true")},
        {"group", ""},
        {"method", method},
        {"name", "endpoint-#{endpoint}"},
        {"proto", "HTTP/1.1"},
        {"scenario", scenario},
        {"status", status},
        {"url", url}
      ] ++ extra

    {sending, receiving} = {0.02 + share / 20, 0.05 + share / 5}
    fresh = if rem(n, 40) == 0, do: 0.5 + share, else: 0
    waiting = max(duration - sending - receiving, 0.001)
    parts = Enum.zip(@http, [fresh, fresh, 0, sending, waiting, receiving])
    own = [{"group", ""}, {"scenario", scenario}]

    points =
      [
        {"http_reqs", time, 1, tags},
        {"http_req_duration", time, duration, tags}
        | Enum.map(parts, fn {name, value} -> {name, time, value, tags} end)
      ] ++
        [
          {"http_req_failed", time, if(failed?, do: 1, else: 0), tags},
          {"checks", time, if(failed?, do: 0, else: 1), [{"check", "status is 200"} | own]},
          {"data_sent", time, 120 + rem(n, 40), own},
          {"data_received", time, 900 + trunc(share * 5_000), own},
          {"iteration_duration", time, duration + 1.5, own},
          {"iterations", time, 1, own}
        ]

    load = [
      {"vus", time, 1 + rem(n, config.vus), nil},
      {"vus_max", time, config.vus, nil}
    ]

    {if(rem(n, 25) == 0, do: points ++ load, else: points), random}
  end

  defp extra(%{profile: :cardinality} = config, endpoint, n, random) do
    {user, random} = pick(config.cardinality, random)
    {id, random} = :rand.uniform_s(0xFFFFFFFF, random)
    request = Integer.to_string(id, 16) <> "-" <> Integer.to_string(n)

    {[{"request_id", request}, {"user", "user-#{user}"}], "/items/#{endpoint}/#{n}", random}
  end

  defp extra(_config, endpoint, _n, random), do: {[], "/endpoint/#{endpoint}", random}

  defp scenario(config, n), do: "scenario-#{rem(n, config.scenarios)}"

  defp pick(size, random) do
    {n, random} = :rand.uniform_s(size, random)
    {n - 1, random}
  end

  defp latency(config, typical, random) do
    {value, random} =
      case config.latency do
        :lognormal ->
          {z, random} = :rand.normal_s(random)
          {typical * :math.exp(0.5 * z), random}

        :normal ->
          {z, random} = :rand.normal_s(random)
          {max(typical * (1 + 0.2 * z), 0.01), random}

        :uniform ->
          {u, random} = :rand.uniform_s(random)
          {typical * 2 * u, random}

        :pareto ->
          {u, random} = :rand.uniform_s(random)
          {typical * :math.pow(1 - u, -1 / 2.5), random}
      end

    {round(value * 1.0e6) / 1.0e6, random}
  end

  defp line({metric, time, value, tags}, config) do
    [
      ~s({"metric":"),
      metric,
      ~s(","type":"Point","data":{"time":"),
      time(time),
      ~s(","value":),
      number(value),
      ~s(,"tags":),
      tags(tags),
      if(config.metadata, do: ~s(,"trace":{"sampled":true,"flags":1}}}\n), else: "}}\n")
    ]
  end

  # Names and values are made here and need no escaping.
  defp tags(nil), do: "null"

  defp tags(tags) do
    pairs = tags |> Enum.map(fn {k, v} -> [?", k, ~s(":"), v, ?"] end) |> Enum.intersperse(?,)
    [?{, pairs, ?}]
  end

  defp number(value) when is_integer(value), do: Integer.to_string(value)
  defp number(value), do: Float.to_string(value)

  defp time(ns) do
    {seconds, fraction} = {div(ns, 1_000_000_000), rem(ns, 1_000_000_000)}
    {{y, mo, d}, {h, mi, s}} = :calendar.system_time_to_universal_time(seconds, :second)

    [
      Integer.to_string(y),
      ?-,
      two(mo),
      ?-,
      two(d),
      ?T,
      two(h),
      ?:,
      two(mi),
      ?:,
      two(s),
      ?.,
      fraction |> Integer.to_string() |> String.pad_leading(9, "0"),
      ?Z
    ]
  end

  defp two(n) when n < 10, do: [?0, ?0 + n]
  defp two(n), do: Integer.to_string(n)
end
