defmodule K6Ex.Progress do
  @moduledoc false

  # Follows the NDJSON file k6 is writing. It only counts byte patterns, so it
  # stays cheap at high load. The numbers are for display and are never stored.

  @interval 1_000
  @chunk 1_048_576

  @doc "Calls `fun` about every second until `stop/1`. A failing callback only ends the updates."
  def start(_path, nil), do: nil

  def start(path, fun) do
    owner = self()

    spawn(fn ->
      monitor = Process.monitor(owner)

      loop(%{
        path: path,
        fun: fun,
        monitor: monitor,
        started: System.monotonic_time(:millisecond),
        offset: 0,
        rest: "",
        requests: 0,
        failed: 0,
        iterations: 0,
        vus: nil
      })
    end)
  end

  def stop(nil), do: :ok

  def stop(pid) do
    monitor = Process.monitor(pid)
    send(pid, :stop)

    receive do
      {:DOWN, ^monitor, :process, _, _} -> :ok
    after
      1_000 ->
        Process.demonitor(monitor, [:flush])
        Process.exit(pid, :kill)
        :ok
    end
  end

  defp loop(%{monitor: monitor} = state) do
    receive do
      :stop -> :ok
      {:DOWN, ^monitor, :process, _, _} -> :ok
    after
      @interval ->
        state = read(state)

        state.fun.(%{
          elapsed_ms: System.monotonic_time(:millisecond) - state.started,
          requests: state.requests,
          failed_requests: state.failed,
          iterations: state.iterations,
          vus: state.vus
        })

        loop(state)
    end
  end

  defp read(state) do
    case :file.open(state.path, [:read, :raw, :binary]) do
      {:ok, file} ->
        try do
          read(file, state)
        after
          :file.close(file)
        end

      _ ->
        state
    end
  end

  defp read(file, state) do
    case :file.pread(file, state.offset, @chunk) do
      {:ok, bytes} ->
        state = count(%{state | offset: state.offset + byte_size(bytes)}, bytes)
        if byte_size(bytes) == @chunk, do: read(file, state), else: state

      _ ->
        state
    end
  end

  @doc false
  def count(state, bytes) do
    data = state.rest <> bytes

    case :binary.matches(data, "\n") do
      [] ->
        %{state | rest: data}

      matches ->
        {last, 1} = List.last(matches)
        {lines, rest} = :erlang.split_binary(data, last + 1)
        point = fn name -> :binary.matches(lines, ~s({"metric":"#{name}","type":"Point")) end

        failed =
          Enum.count(point.("http_req_failed"), fn {start, _} -> value(lines, start) != "0" end)

        vus =
          case point.("vus") do
            [] -> state.vus
            found -> lines |> value(found |> List.last() |> elem(0)) |> integer()
          end

        %{
          state
          | rest: :binary.copy(rest),
            requests: state.requests + length(point.("http_reqs")),
            iterations: state.iterations + length(point.("iterations")),
            failed: state.failed + failed,
            vus: vus
        }
    end
  end

  # k6 writes every value as a float, so a large one can have an exponent.
  defp integer(value) do
    {number, _} = Float.parse(value)
    trunc(number)
  end

  # `value` follows the timestamp, close to the start of the record.
  defp value(lines, start) do
    part = binary_part(lines, start, min(200, byte_size(lines) - start))

    case Regex.run(~r/"value":([0-9.e+-]+)/, part) do
      [_, value] -> value
      _ -> "0"
    end
  end
end
