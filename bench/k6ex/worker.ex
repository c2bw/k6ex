defmodule K6Ex.Bench.Worker do
  @moduledoc false
  # Runs one case in an operating system process of its own and writes a JSON result.

  alias K6Ex.{Import, Results}
  alias K6Ex.Bench.Cases

  def main([input, output]) do
    job = input |> File.read!() |> :erlang.binary_to_term()

    result =
      try do
        run(job)
      rescue
        error -> %{status: "failed", error: Exception.message(error)}
      catch
        kind, reason -> %{status: "failed", error: inspect({kind, reason}, limit: 5)}
      end

    File.write!(output, JSON.encode!(result))
  end

  defp run(%{case: "import"} = job) do
    warm_start(job.format)
    baseline = memory()

    {us, measured, value} =
      measure(job.dir, fn ->
        case job.format do
          "raw" ->
            {:ok, report} = Import.validate(job.source)
            %{samples: report.count, path: job.source, bytes: File.stat!(job.source).size}

          format ->
            {:ok, run} =
              Results.import(job.source,
                results_dir: job.dir,
                storage: String.to_existing_atom(format)
              )

            samples = Path.join(run.path, run.manifest["artifacts"]["samples"])

            %{
              samples: run.manifest["sample_count"],
              path: run.path,
              sample_bytes: File.stat!(samples).size,
              bytes: size(run.path)
            }
        end
      end)

    %{status: "completed", times_us: [us], baseline: baseline, peak: measured, value: value}
  end

  defp run(%{case: "content"} = job),
    do: %{status: "completed", value: Cases.content(source(job))}

  defp run(job) do
    warm_start(job.format)
    source = source(job)
    baseline = memory()
    fun = fn -> Cases.run(job.case, source, job.config) end

    if job.cache == "warm", do: for(_ <- 1..job.warmup//1, do: fun.())

    trials =
      for _ <- 1..job.repeat do
        if job.cache == "cold", do: evict!(job)
        measure(nil, fun)
      end

    [value] = trials |> Enum.map(&elem(&1, 2)) |> Enum.uniq()

    if value == :unsupported do
      %{status: "unsupported"}
    else
      peaks = Enum.map(trials, &elem(&1, 1))
      keys = peaks |> hd() |> Map.keys()

      %{
        status: "completed",
        times_us: Enum.map(trials, &elem(&1, 0)),
        baseline: baseline,
        peak: Map.new(keys, fn key -> {key, peaks |> Enum.map(& &1[key]) |> Enum.max()} end),
        value: value
      }
    end
  end

  # Loading the native library is part of the baseline, not of the first measurement.
  defp warm_start("vortex"), do: true = K6Ex.Storage.Vortex.available?()
  defp warm_start(_), do: :ok

  defp source(%{format: "raw", path: path}), do: path

  defp source(%{path: path}) do
    {:ok, run} = Results.open(path)
    run
  end

  defp measure(dir, fun) do
    :erlang.garbage_collect()
    reset_peak()
    parent = self()
    sampler = spawn_link(fn -> sample(parent, dir, Map.merge(memory(), %{disk_bytes: 0})) end)
    started = System.monotonic_time()
    value = fun.()
    us = System.convert_time_unit(System.monotonic_time() - started, :native, :microsecond)
    send(sampler, :stop)

    receive do
      {^sampler, peak} -> {us, %{peak | rss_bytes: peak_rss(peak.rss_bytes)}, value}
    end
  end

  # BEAM memory has no high-water mark, so it is sampled. Short peaks can be missed.
  defp sample(parent, dir, high) do
    now = Map.put(memory(), :disk_bytes, if(dir, do: size(dir), else: 0))
    high = Map.merge(high, now, fn _, a, b -> max(a, b) end)

    receive do
      :stop -> send(parent, {self(), high})
    after
      if(dir, do: 50, else: 10) -> sample(parent, dir, high)
    end
  end

  defp memory do
    memory = :erlang.memory([:total, :binary, :processes])

    %{
      rss_bytes: rss("VmRSS"),
      beam_bytes: memory[:total],
      binary_bytes: memory[:binary],
      process_bytes: memory[:processes]
    }
  end

  defp rss(field) do
    with {:ok, status} <- File.read("/proc/self/status"),
         [_, kb] <- Regex.run(~r/#{field}:\s+(\d+)/, status) do
      String.to_integer(kb) * 1024
    else
      _ -> ps_rss()
    end
  end

  defp ps_rss do
    {kb, 0} = System.cmd("ps", ["-o", "rss=", "-p", System.pid()])
    (kb |> String.trim() |> String.to_integer()) * 1024
  end

  # Linux keeps an exact peak, which can be reset between measurements.
  defp reset_peak, do: File.write("/proc/self/clear_refs", "5")

  defp peak_rss(sampled) do
    if File.exists?("/proc/self/status"), do: max(rss("VmHWM"), sampled), else: sampled
  end

  # Asks the kernel to drop the pages of the stored files, and checks that it did.
  defp evict!(job) do
    files = if File.dir?(job.path), do: Path.wildcard(job.path <> "/*"), else: [job.path]

    for file <- files do
      {_, 0} =
        System.cmd("dd", ["if=" <> file, "iflag=nocache", "count=0", "status=none"],
          stderr_to_stdout: true
        )

      {pages, 0} = System.cmd("fincore", ["-n", "-b", "-o", "PAGES", file])

      if String.trim(pages) not in ["", "0"],
        do: raise("could not drop #{Path.basename(file)} from the page cache")
    end
  end

  def size(dir) do
    case File.ls(dir) do
      {:ok, names} -> Enum.sum_by(names, &entry_size(Path.join(dir, &1)))
      _ -> 0
    end
  end

  defp entry_size(path) do
    case File.lstat(path) do
      {:ok, %{type: :directory}} -> size(path)
      {:ok, %{size: size}} -> size
      _ -> 0
    end
  end
end
