defmodule K6Ex.Bench.Report do
  @moduledoc false
  # Benchmark results as JSON files and Markdown tables.

  def write(results, dir) do
    File.mkdir_p!(dir)

    for key <- ~w(environment configuration measurements) do
      File.write!(Path.join(dir, key <> ".json"), [JSON.encode!(results[key]), ?\n])
    end

    File.write!(Path.join(dir, "report.md"), markdown(results))
    dir
  end

  def read(dir) do
    results =
      Map.new(~w(environment configuration measurements), fn key ->
        {key, dir |> Path.join(key <> ".json") |> File.read!() |> JSON.decode!()}
      end)

    Map.put(results, "id", Path.basename(dir))
  end

  def markdown(results) do
    %{"environment" => env, "configuration" => config, "measurements" => rows} = results
    source = config["source"]
    raw = source["bytes"]
    imports = Enum.filter(rows, &(&1["case"] == "import"))
    queries = rows |> Enum.reject(&(&1["case"] == "import"))

    """
    # Benchmark #{results["id"]}

    #{count(source["samples"])} samples, profile `#{config["dataset"]["profile"]}`, seed #{config["dataset"]["seed"]}.
    Source SHA-256 `#{source["sha256"]}`.

    #{env["cpu"]}, #{env["schedulers"]} schedulers, #{env["os"]}, Elixir #{env["elixir"]}, OTP #{env["otp"]},
    Vortex #{env["vortex"] || "absent"}. k6ex #{env["k6ex"]} at `#{env["revision"]}`#{if env["dirty"], do: " with local changes"}.

    #{cache(config["cache"])} Times are medians of #{config["repeat"]} runs after #{config["warmup"]} warm-up,
    imports of #{config["import_repeat"]} runs. `±` is the median absolute deviation.
    Results were equal across formats before they were accepted.
    #{if (config["parallel"] || 1) > 1, do: "**#{config["parallel"]} cases ran at the same time. This checks that they work. Do not use the times.**"}

    ## Size

    | Format | Stored | Samples file | Compression |
    | --- | ---: | ---: | ---: |
    #{lines(imports, fn m ->
      v = m["value"]
      [m["format"], mb(v["bytes"]), mb(v["sample_bytes"] || v["bytes"]), "#{decimal(raw / v["bytes"])}x"]
    end)}

    ## Import

    | Format | Time | Samples/s | Source MB/s | Written MB/s | Peak temporary disk |
    | --- | ---: | ---: | ---: | ---: | ---: |
    #{lines(imports, fn m ->
      s = m["median_us"] / 1.0e6
      stored = if m["format"] == "raw", do: "-", else: decimal(m["value"]["bytes"] / s / 1.0e6)
      [m["format"], time(m), count(round(source["samples"] / s)), decimal(raw / s / 1.0e6), stored, mb(m["peak"]["disk_bytes"])]
    end)}

    ## Queries

    Speedup compares Vortex with gzip JSON. Below 1 means that Vortex was slower.

    #{query_table(queries, config["formats"])}

    Full scan throughput: #{throughput(queries, source["samples"])}.

    ## Peak memory

    Resident memory of the process and memory managed by the BEAM, in MB, with the
    values before the case in parentheses. Their difference includes the runtime, mapped
    files and allocator caches. It is not a measurement of native allocations.

    | Case | Format | RSS | BEAM | Binaries | Processes |
    | --- | --- | ---: | ---: | ---: | ---: |
    #{lines(rows, fn m -> [m["case"], m["format"] | for(k <- ~w(rss_bytes beam_bytes binary_bytes process_bytes), do: "#{mega(m["peak"][k])} (#{mega(m["baseline"][k])})")] end)}
    #{problems(rows)}
    """
  end

  defp cache("cold"),
    do: "Cold cache: the files were dropped from the page cache, and checked, before every run."

  defp cache(_), do: "Warm cache: files were read before measuring."

  defp query_table(rows, formats) do
    header = ["Case" | formats] ++ ["Speedup"]

    body =
      rows
      |> Enum.chunk_by(& &1["case"])
      |> Enum.map(fn group ->
        by_format = Map.new(group, &{&1["format"], &1})
        [hd(group)["case"] | Enum.map(formats, &time(by_format[&1]))] ++ [speedup(by_format)]
      end)

    [
      row(header),
      row(["---" | List.duplicate("---:", length(formats) + 1)]) | Enum.map(body, &row/1)
    ]
    |> Enum.join("\n")
  end

  defp speedup(%{"json" => %{"median_us" => a}, "vortex" => %{"median_us" => b}}) when b > 0,
    do: "#{decimal(a / b)}x"

  defp speedup(_), do: "-"

  defp throughput(rows, samples) do
    for(
      %{"case" => "full_scan", "median_us" => us} = m <- rows,
      do: "#{m["format"]} #{count(round(samples / us * 1.0e6))} samples/s"
    )
    |> Enum.join(", ")
  end

  defp problems(rows) do
    case Enum.reject(rows, &(&1["status"] == "completed")) do
      [] ->
        ""

      rows ->
        "\n## Not measured\n\n" <>
          Enum.map_join(rows, "\n", fn m ->
            "- #{m["case"]} on #{m["format"]}: #{m["status"]}#{if m["error"], do: " (" <> String.replace(m["error"], "\n", " ") <> ")"}"
          end)
    end
  end

  @doc "Compares two results of the same dataset, for example from two revisions."
  def compare(old, new) do
    [a, b] = for r <- [old, new], do: r["configuration"]

    if a["source"]["sha256"] != b["source"]["sha256"],
      do: raise(ArgumentError, "the results are from different datasets")

    notes =
      for key <- ~w(cpu schedulers elixir otp vortex),
          old["environment"][key] != new["environment"][key],
          do: "- #{key} differs: #{old["environment"][key]} and #{new["environment"][key]}"

    notes = if a["cache"] != b["cache"], do: ["- cache state differs" | notes], else: notes
    previous = Map.new(old["measurements"], &{{&1["case"], &1["format"]}, &1})

    table =
      for %{"median_us" => now} = m <- new["measurements"],
          %{"median_us" => before} = was <- [previous[{m["case"], m["format"]}]] do
        noise = max(spread(m), spread(was))
        change = (now / before - 1) * 100
        note = if abs(now - before) <= noise, do: "within the spread", else: ""
        row([m["case"], m["format"], time(was), time(m), "#{decimal(change)}%", note])
      end

    """
    # #{old["id"]} and #{new["id"]}

    `#{old["environment"]["revision"]}` and `#{new["environment"]["revision"]}`.
    #{Enum.join(notes, "\n")}

    | Case | Format | Before | After | Change | |
    | --- | --- | ---: | ---: | ---: | --- |
    #{Enum.join(table, "\n")}
    """
  end

  defp spread(m), do: m["max_us"] - m["min_us"]

  defp lines(rows, fun) do
    for(%{"status" => "completed"} = m <- rows, do: row(fun.(m))) |> Enum.join("\n")
  end

  defp row(cells), do: "| " <> Enum.join(cells, " | ") <> " |"

  defp time(%{"median_us" => us} = m), do: "#{ms(us)} ±#{ms(m["mad_us"])}"
  defp time(%{"status" => status}), do: status
  defp time(nil), do: "skipped"

  defp ms(us) when us >= 10_000_000, do: "#{decimal(us / 1.0e6)} s"
  defp ms(us), do: "#{decimal(us / 1000)} ms"
  defp mb(bytes), do: "#{decimal(bytes / 1.0e6)} MB"
  defp mega(bytes), do: round(bytes / 1.0e6)

  defp decimal(value) when abs(value) >= 100, do: Integer.to_string(round(value))
  defp decimal(value), do: :erlang.float_to_binary(value * 1.0, decimals: 2)

  defp count(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end
end
