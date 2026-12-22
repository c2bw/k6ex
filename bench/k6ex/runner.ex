defmodule K6Ex.Bench.Runner do
  @moduledoc false
  @compile {:no_warn_undefined, Vortex}
  alias K6Ex.Bench.{Cases, Dataset, Report, Worker}

  @formats ~w(raw json vortex)

  @doc "Runs a benchmark, writes its reports to a new directory and returns the results."
  def run(opts) do
    config = Dataset.config(opts[:dataset])
    log = Keyword.get(opts, :log, fn _ -> :ok end)

    id =
      "#{Calendar.strftime(DateTime.utc_now(), "%Y%m%dT%H%M%S")}-#{config.profile}-#{config.samples}"

    work = Path.join(opts[:work_dir] || System.tmp_dir!(), "k6ex-bench-" <> token())
    File.mkdir_p!(work)

    try do
      check_space!(work, config)
      source = Path.join(work, "source.ndjson")
      log.("Generating #{config.samples} samples (#{config.profile})")
      {us, dataset} = :timer.tc(fn -> Dataset.write!(source, config) end)
      dataset = Map.merge(dataset, %{generation_us: us, samples: config.samples})

      settings = %{
        dataset: config,
        formats: opts[:formats] || @formats,
        cases: opts[:cases] || Enum.map(Cases.all(), &elem(&1, 0)),
        repeat: opts[:repeat] || 5,
        warmup: opts[:warmup] || 1,
        cache: opts[:cache] || "warm",
        import_repeat: opts[:import_repeat] || 3,
        parallel: opts[:parallel] || 1
      }

      measurements = measure(settings, source, work, log)

      results = %{
        id: id,
        environment: environment(),
        configuration: Map.put(settings, :source, dataset),
        measurements: measurements
      }

      # Written and read back as JSON, so later comparisons see the same data.
      results = results |> JSON.encode!() |> JSON.decode!()
      Report.write(results, Path.join(opts[:output] || "benchmarks/results", id))
      results
    after
      File.rm_rf!(work)
    end
  end

  # Raw input, the private copy of an import and the result can exist at the same time.
  defp check_space!(work, config) do
    needed = config.samples * 260 * 2 + div(config.samples * 260, 4)

    with {text, 0} <- System.cmd("df", ["-Pk", work], stderr_to_stdout: true),
         [_, free] <- Regex.run(~r/\s(\d+)\s+\d+%/, text),
         free = String.to_integer(free) * 1024,
         true <- free < needed do
      raise "#{config.samples} samples need about #{gb(needed)} GB in #{work}, and #{gb(free)} GB are free"
    end
  end

  defp gb(bytes), do: Float.round(bytes / 1.0e9, 1)

  defp measure(settings, source, work, log) do
    stored =
      for format <- settings.formats do
        dir = Path.join(work, format)
        log.("Import #{format}")

        # Trials alternate with nothing else running. Only the last run is kept.
        trials =
          for n <- 1..settings.import_repeat do
            File.rm_rf!(dir)
            File.mkdir_p!(dir)

            job(work, %{case: "import", format: format, source: source, dir: dir, trial: n})
          end

        {format, combine(trials)}
      end

    ready =
      for {format, %{"status" => "completed"} = m} <- stored, do: {format, m["value"]["path"]}

    log.("Checking that all formats hold the same samples")

    digests =
      ready
      |> Task.async_stream(
        fn {format, path} ->
          {format, job(work, %{case: "content", format: format, path: path})}
        end,
        timeout: :infinity
      )
      |> Map.new(fn {:ok, result} -> result end)

    values = digests |> Map.values() |> Enum.map(&{&1["status"], &1["value"]}) |> Enum.uniq()

    unless match?([{"completed", _}], values) do
      raise "the formats do not hold the same samples: #{inspect(digests)}"
    end

    imports = for {format, m} <- stored, do: row("import", "import", format, m)

    groups = Map.new(Cases.all())

    log.("Running #{length(settings.cases)} cases")

    # One at a time, except in smoke runs, whose times mean nothing.
    results =
      for(name <- settings.cases, {format, path} <- ready, do: {name, format, path})
      |> Task.async_stream(
        fn {name, format, path} ->
          job = %{
            case: name,
            format: format,
            path: path,
            config: settings.dataset,
            repeat: settings.repeat,
            warmup: settings.warmup,
            cache: settings.cache
          }

          row(name, groups[name], format, job(work, job))
        end,
        max_concurrency: settings.parallel,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, row} -> row end)

    results |> Enum.group_by(& &1.case) |> Enum.each(fn {name, rows} -> verify!(name, rows) end)
    imports ++ results
  end

  # A fast wrong answer is worse than none, so a difference stops the benchmark.
  defp verify!(name, rows) do
    values = for %{status: "completed", value: value} <- rows, do: value

    unless Enum.all?(values, &close?(&1, hd(values))) do
      raise "formats disagree on #{name}: #{inspect(values)}"
    end
  end

  # Sums of the same floats may differ in the last digits.
  defp close?(a, b) when is_number(a) and is_number(b),
    do: a == b or abs(a - b) <= 1.0e-9 * max(abs(a), abs(b))

  defp close?(a, b) when is_map(a) and is_map(b),
    do: Map.keys(a) == Map.keys(b) and Enum.all?(a, fn {k, v} -> close?(v, b[k]) end)

  defp close?(a, b) when is_list(a) and is_list(b),
    do: length(a) == length(b) and Enum.all?(Enum.zip(a, b), fn {x, y} -> close?(x, y) end)

  defp close?(a, b), do: a === b

  defp combine(trials) do
    case Enum.find(trials, &(&1["status"] != "completed")) do
      nil ->
        last = List.last(trials)

        peak =
          Map.new(last["peak"], fn {key, _} ->
            {key, trials |> Enum.map(& &1["peak"][key]) |> Enum.max()}
          end)

        %{last | "times_us" => Enum.flat_map(trials, & &1["times_us"]), "peak" => peak}

      failed ->
        failed
    end
  end

  defp row(name, group, format, result) do
    times = result["times_us"]

    base = %{
      case: name,
      group: group,
      format: format,
      status: result["status"],
      error: result["error"],
      value: result["value"]
    }

    if times do
      Map.merge(base, %{
        times_us: times,
        median_us: median(times),
        min_us: Enum.min(times),
        max_us: Enum.max(times),
        # Median absolute deviation, which one slow trial does not distort.
        mad_us: median(Enum.map(times, &abs(&1 - median(times)))),
        baseline: result["baseline"],
        peak: result["peak"]
      })
    else
      base
    end
  end

  def median(values) do
    sorted = Enum.sort(values)
    n = length(sorted)
    (Enum.at(sorted, div(n - 1, 2)) + Enum.at(sorted, div(n, 2))) / 2
  end

  # A process per case keeps the memory of one case out of the next.
  defp job(work, job) do
    input = Path.join(work, "job-" <> token())
    output = input <> ".json"
    File.write!(input, :erlang.term_to_binary(job))
    paths = Enum.flat_map(:code.get_path(), &path_args/1)
    start = "Application.ensure_all_started(:crypto); K6Ex.Bench.Worker.main(System.argv())"

    {text, status} =
      System.cmd("elixir", paths ++ ["-e", start, "--", input, output], stderr_to_stdout: true)

    result =
      case File.read(output) do
        {:ok, json} when status == 0 ->
          JSON.decode!(json)

        _ ->
          %{"status" => "failed", "error" => "exit #{status}: " <> String.slice(text, -400, 400)}
      end

    File.rm(input)
    File.rm(output)
    result
  end

  defp path_args(path) do
    path = to_string(path)
    if String.starts_with?(path, Mix.Project.build_path()), do: ["-pa", path], else: []
  end

  defp token, do: Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)

  def environment do
    {os, name} = :os.type()

    %{
      os: "#{os}/#{name} #{:os.version() |> Tuple.to_list() |> Enum.join(".")}",
      architecture: to_string(:erlang.system_info(:system_architecture)),
      cpu: cpu(),
      memory_bytes: total_memory(),
      schedulers: System.schedulers_online(),
      elixir: System.version(),
      otp: System.otp_release(),
      k6ex: to_string(Mix.Project.config()[:version]),
      revision: git(["rev-parse", "HEAD"]),
      dirty: git(["status", "--porcelain"]) not in [nil, ""],
      vortex: vortex(),
      vortex_native: vortex_native(),
      mix_env: to_string(Mix.env()),
      recorded_at: DateTime.to_iso8601(DateTime.utc_now())
    }
  end

  defp cpu do
    with {:ok, text} <- File.read("/proc/cpuinfo"),
         [_, model] <- Regex.run(~r/model name\s*:\s*(.+)/, text) do
      model
    else
      _ -> command("sysctl", ["-n", "machdep.cpu.brand_string"])
    end
  end

  defp total_memory do
    with {:ok, text} <- File.read("/proc/meminfo"),
         [_, kb] <- Regex.run(~r/MemTotal:\s+(\d+)/, text) do
      String.to_integer(kb) * 1024
    else
      _ ->
        with text when is_binary(text) <- command("sysctl", ["-n", "hw.memsize"]),
             do: String.to_integer(text)
    end
  end

  defp vortex, do: if(vsn = Application.spec(:vortex, :vsn), do: to_string(vsn))

  defp vortex_native do
    module = Vortex
    if Code.ensure_loaded?(module), do: module.capabilities()["upstream"]
  end

  defp git(args), do: command("git", args)

  defp command(name, args) do
    if System.find_executable(name) do
      case System.cmd(name, args, stderr_to_stdout: true) do
        {text, 0} -> String.trim(text)
        _ -> nil
      end
    end
  end

  # Used by the tests.
  def directory_size(path), do: Worker.size(path)
end
