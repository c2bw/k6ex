defmodule Demo do
  @moduledoc """
  Makes recorded k6 runs for the notebooks, without k6 or a server. The numbers are simulated.

  The same options always give the same samples. The shop has six endpoints. Its load ramps up,
  holds and ramps down, latency rises with the number of users, and above 80 users some
  iterations cannot start.
  """

  @epoch 1_767_225_600_000_000_000
  # Name, method, share of requests, typical latency in ms, share of failures.
  @endpoints [
    {"home", "GET", 30, 12.0, 0.001},
    {"search", "GET", 25, 45.0, 0.004},
    {"product", "GET", 25, 20.0, 0.001},
    {"cart", "POST", 10, 35.0, 0.002},
    {"checkout", "POST", 6, 110.0, 0.01},
    {"orders", "GET", 4, 60.0, 0.002}
  ]
  @metrics [
    {"http_reqs", "counter", "default"},
    {"http_req_duration", "trend", "time"},
    {"http_req_failed", "rate", "default"},
    {"vus", "gauge", "default"},
    {"dropped_iterations", "counter", "default"}
  ]

  def root, do: Path.join(System.tmp_dir!(), "k6ex-notebooks")

  @doc """
  Returns an imported run.

    * `:requests` - every request has three samples (20,000)
    * `:minutes` - length of the run (10)
    * `:seed` - another seed is another run of the same system (1)
    * `:slower` - factors by endpoint, such as `%{"checkout" => 1.5}`
    * `:slower_after` - the minute from which `:slower` applies (0)
    * `:failing` - extra share of failures by endpoint
    * `:storage` - `:json` (default) or `:vortex`
  """
  def run(opts \\ []) do
    File.mkdir_p!(root())
    path = Path.join(root(), "input-#{System.unique_integer([:positive])}.ndjson")

    try do
      write!(path, opts)

      {:ok, run} =
        K6Ex.Results.import(path,
          results_dir: Path.join(root(), "runs"),
          storage: opts[:storage] || :json
        )

      run
    after
      File.rm(path)
    end
  end

  def write!(path, opts) do
    requests = opts[:requests] || 20_000
    seconds = (opts[:minutes] || 10) * 60
    # Requests per second follow the users, so space them by the area under the load curve.
    weights = for second <- 0..(seconds - 1), do: users(second, seconds)
    total = Enum.sum(weights)

    declarations =
      for {name, type, contains} <- @metrics,
          do: line(%{type: "Metric", metric: name, data: %{type: type, contains: contains}})

    weights
    |> Enum.with_index()
    |> Stream.transform({0, 0}, fn {users, second}, {area, done} ->
      upto = div((area + users) * requests, total)
      {[{second, users, upto - done}], {area + users, upto}}
    end)
    |> Task.async_stream(&second(&1, opts), ordered: true, timeout: :infinity)
    |> Stream.map(&elem(&1, 1))
    |> then(&Stream.concat(declarations, &1))
    |> Stream.into(File.stream!(path))
    |> Stream.run()
  end

  defp users(second, seconds) do
    round(
      100 * min(1.0, min((second + 1) / (0.3 * seconds), (seconds - second) / (0.2 * seconds)))
    )
    |> max(1)
  end

  defp second({second, users, count}, opts) do
    :rand.seed(:exsss, :erlang.phash2({opts[:seed] || 1, second}, 4_294_967_296))
    dropped = if users > 80, do: :rand.uniform(div(users - 80, 4) + 1) - 1, else: 0

    [point("vus", second * 1_000_000_000, users, %{})] ++
      if(dropped > 0,
        do: [
          point("dropped_iterations", second * 1_000_000_000, dropped, %{"scenario" => "shop"})
        ],
        else: []
      ) ++
      for _ <- 1..count//1 do
        {name, method, _, typical, failing} = pick(:rand.uniform(100), @endpoints)
        time = second * 1_000_000_000 + :rand.uniform(999_999) * 1_000
        slow? = second >= 60 * (opts[:slower_after] || 0)
        factor = if slow?, do: opts[:slower][name] || 1.0, else: 1.0
        load = 1 + (users / 100) ** 3
        latency = typical * factor * load * :math.exp(0.45 * :rand.normal())
        failed? = :rand.uniform() < failing + (opts[:failing][name] || 0)

        tags = %{
          "name" => name,
          "method" => method,
          "scenario" => "shop",
          "status" => if(failed?, do: "500", else: "200"),
          "expected_response" => to_string(not failed?)
        }

        [
          point("http_reqs", time, 1, tags),
          point("http_req_duration", time, Float.round(latency, 4), tags),
          point("http_req_failed", time, if(failed?, do: 1, else: 0), tags)
        ]
      end
  end

  defp pick(n, [{_, _, share, _, _} = endpoint | _]) when n <= share, do: endpoint
  defp pick(n, [{_, _, share, _, _} | rest]), do: pick(n - share, rest)

  defp point(metric, time, value, tags) do
    time = (@epoch + time) |> DateTime.from_unix!(:nanosecond) |> DateTime.to_iso8601()
    line(%{type: "Point", metric: metric, data: %{time: time, value: value, tags: tags}})
  end

  defp line(map), do: [JSON.encode!(map), ?\n]
end
