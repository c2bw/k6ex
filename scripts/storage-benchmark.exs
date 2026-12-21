# Synthetic scale-up of the pinned success fixture. No HTTP traffic.
defmodule StorageBenchmark do
  alias K6Ex.{Import, Query, Results}
  @metric "http_req_duration"
  @epoch 1_767_230_598_000_000_000
  @queries [
    full: [],
    metric: [metric: @metric, fields: [:seq, :value]],
    slice: [
      metric: @metric,
      tags: %{"name" => "page-2"},
      from_ns: @epoch + 250_000_000,
      until_ns: @epoch + 750_000_000,
      fields: [:seq, :value]
    ]
  ]

  def run(count, repeats) when count > 0 and repeats > 0 do
    root =
      Path.join(
        System.tmp_dir!(),
        "k6ex-storage-" <> Base.url_encode64(:crypto.strong_rand_bytes(12))
      )

    File.mkdir!(root)

    try do
      input = Path.join(root, "input.ndjson")
      generate(input, count)

      hash =
        File.stream!(input, 65536)
        |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
        |> :crypto.hash_final()
        |> Base.encode16(case: :lower)

      for trial <- 1..repeats do
        rows =
          for backend <- [:raw, :json, :vortex] do
            dir = Path.join(root, to_string(backend))
            File.mkdir!(dir)

            try do
              {conversion, source} =
                measure(dir, fn ->
                  if backend == :raw do
                    {:ok, %{count: ^count}} = Import.validate(input)
                    input
                  else
                    {:ok, run} = Results.import(input, results_dir: dir, storage: backend)
                    {:ok, reopened} = Results.open(run.path)
                    ^count = reopened.manifest["sample_count"]
                    reopened
                  end
                end)

              queries =
                Map.new(@queries, fn {name, opts} ->
                  {measurement, aggregate} = measure(dir, fn -> aggregate(source, opts) end)
                  {name, Map.put(measurement, :aggregate, aggregate)}
                end)

              %{
                backend: backend,
                trial: trial,
                count: count,
                sha256: hash,
                bytes: if(backend == :raw, do: File.stat!(input).size, else: size(dir)),
                points_per_second: round(count * 1_000_000 / conversion.us),
                conversion: conversion,
                queries: queries
              }
            after
              File.rm_rf!(dir)
            end
          end

        [same] =
          Enum.uniq_by(rows, fn row ->
            Map.new(row.queries, fn {key, m} -> {key, m.aggregate} end)
          end)

        ^count = same.queries.full.aggregate.count
        if count >= 100_000, do: true = same.queries.slice.aggregate.count > 0
        Enum.each(rows, &IO.puts(JSON.encode!(&1)))
      end
    after
      File.rm_rf!(root)
    end
  end

  defp generate(path, count) do
    {metrics, points} =
      File.stream!("test/fixtures/k6/success.ndjson")
      |> Enum.map(&JSON.decode!/1)
      |> Enum.split_with(&(&1["type"] == "Metric"))

    points = List.to_tuple(points)

    File.open!(path, [:write, :delayed_write], fn f ->
      Enum.each(metrics, &IO.puts(f, JSON.encode!(&1)))

      for i <- 0..(count - 1), reduce: :ok do
        :ok ->
          p = elem(points, rem(i, tuple_size(points)))
          # Permute timestamps within one second and retain repeated and unique tags.
          time =
            "2026-01-01T01:23:18." <>
              String.pad_leading(to_string(rem(i * 7919, 1_000_000_000)), 9, "0") <> "Z"

          tags =
            Map.merge(p["data"]["tags"] || %{}, %{
              "url" => "/products/#{i}",
              "name" => "page-#{rem(i, 8)}"
            })

          IO.puts(
            f,
            JSON.encode!(%{p | "data" => Map.merge(p["data"], %{"time" => time, "tags" => tags})})
          )
      end
    end)
  end

  defp aggregate(source, opts) do
    stream =
      if is_binary(source) do
        {:ok, q} = Query.new(opts)
        Import.samples(source) |> Stream.filter(&Query.matches?(q, &1))
      else
        Results.samples(source, opts)
      end

    {n, sum, seq} =
      Enum.reduce(stream, {0, 0, 0}, fn s, {n, sum, seq} ->
        {n + 1, sum + s.value, seq + s.seq}
      end)

    %{count: n, sum: sum, seq_sum: seq}
  end

  defp size(dir) do
    File.ls!(dir)
    |> Enum.sum_by(fn name ->
      path = Path.join(dir, name)

      case File.stat(path) do
        {:ok, %{type: :directory}} -> size(path)
        {:ok, stat} -> stat.size
        _ -> 0
      end
    end)
  end

  defp measure(dir, fun) do
    :erlang.garbage_collect()
    task = Task.async(fn -> peak(dir, %{rss: 0, beam: 0, disk: 0}) end)
    {us, value} = :timer.tc(fun)
    send(task.pid, :done)
    {Map.put(Task.await(task), :us, us), value}
  end

  defp peak(dir, prev) do
    rss =
      case File.read("/proc/self/status") do
        {:ok, body} ->
          [_, kb] = Regex.run(~r/VmRSS:\s+(\d+)/, body)
          String.to_integer(kb) * 1024

        _ ->
          0
      end

    m = %{
      rss: max(prev.rss, rss),
      beam: max(prev.beam, :erlang.memory(:total)),
      disk: max(prev.disk, size(dir))
    }

    receive do
      :done -> m
    after
      50 -> peak(dir, m)
    end
  end
end

[n, r] = System.argv()
StorageBenchmark.run(String.to_integer(n), String.to_integer(r))
