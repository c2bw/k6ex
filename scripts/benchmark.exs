defmodule K6Ex.Benchmark do
  alias K6Ex.{Results, Statistics, Summary}

  def run(count) when count > 0 do
    root =
      Path.join(
        System.tmp_dir!(),
        "k6ex-bench-" <> Base.url_encode64(:crypto.strong_rand_bytes(12))
      )

    File.mkdir!(root)

    try do
      input = Path.join(root, "points.ndjson")
      write(input, count)

      IO.puts(
        JSON.encode!(%{
          samples: count,
          elixir: System.version(),
          otp: System.otp_release(),
          architecture: to_string(:erlang.system_info(:system_architecture)),
          schedulers: System.schedulers_online(),
          input_bytes: File.stat!(input).size
        })
      )

      {:ok, run} = measure("import", fn -> Results.import(input, results_dir: root) end)
      ^count = run.manifest["sample_count"]

      IO.puts(
        JSON.encode!(%{
          stored_bytes: Enum.sum_by(File.ls!(run.path), &File.stat!(Path.join(run.path, &1)).size)
        })
      )

      {:ok, _} = measure("cached_summary", fn -> Summary.build(run) end)
      [_] = measure("first_sample", fn -> Enum.take(Results.samples(run), 1) end)

      {:ok, _} =
        measure("grouped_stream", fn ->
          Statistics.calculate(run, "http_req_duration", group_by: "name", quantiles: [])
        end)

      {:ok, _} =
        measure("filtered_p95", fn ->
          Statistics.calculate(run, "http_req_duration",
            tags: %{"name" => "page-0"},
            max_exact_samples: count,
            quantiles: [0.95]
          )
        end)

      measure("socket_summary", fn ->
        Enum.reduce(1..count, Summary.initial(), fn n, t ->
          Summary.add(
            %{
              metric: "liveview_event_duration",
              value: rem(n, 500),
              tags: %{"name" => "cart", "event" => "update"}
            },
            t
          )
        end)
        |> Summary.analyze()
      end)
    after
      File.rm_rf!(root)
    end
  end

  defp write(path, count) do
    File.open!(path, [:write, :delayed_write], fn file ->
      IO.puts(
        file,
        ~s({"type":"Metric","metric":"http_req_duration","data":{"type":"trend","contains":"time"}})
      )

      for n <- 0..(count - 1), reduce: :ok do
        :ok ->
          IO.puts(
            file,
            JSON.encode!(%{
              type: "Point",
              metric: "http_req_duration",
              data: %{
                time: "2026-01-01T00:00:00Z",
                value: rem(n * 37, 997),
                tags: %{name: "page-#{rem(n, 100)}"}
              }
            })
          )
      end
    end)
  end

  defp measure(name, fun) do
    :erlang.garbage_collect()
    task = Task.async(fn -> peak(:erlang.memory(:total)) end)
    {before, _} = :erlang.statistics(:reductions)
    {us, result} = :timer.tc(fun)
    {after_count, _} = :erlang.statistics(:reductions)
    send(task.pid, :done)

    IO.puts(
      JSON.encode!(%{
        operation: name,
        elapsed_us: us,
        reductions: after_count - before,
        sampled_peak_beam_bytes: Task.await(task)
      })
    )

    result
  end

  defp peak(high) do
    receive do
      :done -> max(high, :erlang.memory(:total))
    after
      20 -> peak(max(high, :erlang.memory(:total)))
    end
  end
end

System.argv() |> List.first("100000") |> String.to_integer() |> K6Ex.Benchmark.run()
