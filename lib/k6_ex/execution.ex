defmodule K6Ex.Execution do
  @moduledoc false

  # Runs a child under a small /bin/sh supervisor. The supervisor forwards
  # signals, stops the child when this VM dies, and confirms that it was reaped.

  @supervisor_path Path.join(__DIR__, "supervise.sh")
  @external_resource @supervisor_path
  @supervisor File.read!(@supervisor_path)

  @type result :: %{
          exit_status: non_neg_integer() | nil,
          signal: atom() | integer() | nil,
          interruption: :timeout | :cancelled | nil,
          failure: :spawn_failure | :cleanup_failure | nil,
          duration_ms: non_neg_integer(),
          tail: binary(),
          truncated: boolean()
        }

  @signals %{1 => :sighup, 2 => :sigint, 6 => :sigabrt, 9 => :sigkill, 15 => :sigterm}

  @spec run([binary()], reference(), map()) :: result()
  def run(argv, caller_monitor, options) do
    started = System.monotonic_time(:millisecond)
    ref = make_ref()
    timer = start_timer({:deadline, ref}, options.timeout)
    marker = Base.encode16(:crypto.strong_rand_bytes(16))

    state = %{
      port: nil,
      ref: ref,
      caller: caller_monitor,
      marker: marker,
      grace: options.grace_period,
      cap: options.max_log_bytes,
      interruption: nil,
      tail: "",
      truncated: false
    }

    result =
      receive do
        {:DOWN, ^caller_monitor, :process, _, _} ->
          finish(%{state | interruption: :cancelled}, nil, nil, nil)
      after
        0 ->
          case launch(argv, marker, options) do
            {:ok, port} -> await(%{state | port: port})
            :error -> finish(state, nil, nil, :spawn_failure)
          end
      end

    if timer, do: Process.cancel_timer(timer, async: true, info: false)
    Map.put(result, :duration_ms, System.monotonic_time(:millisecond) - started)
  end

  defp launch(argv, marker, options) do
    # The shell can only wait for whole seconds.
    grace = Integer.to_string(ceil(options.grace_period / 1_000))
    args = ["-c", @supervisor, "k6ex", marker, grace | argv]

    env =
      Enum.map(options.env, fn {key, value} ->
        {String.to_charlist(key), value && String.to_charlist(value)}
      end)

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        :use_stdio,
        :hide,
        args: args,
        env: env,
        cd: options.cwd
      ])

    {:ok, port}
  rescue
    _ in [ErlangError, ArgumentError] -> :error
  end

  defp start_timer(_message, :infinity), do: nil
  defp start_timer(message, ms), do: Process.send_after(self(), message, ms)

  defp await(%{port: port, ref: ref, caller: caller} = state) do
    receive do
      {^port, {:data, bytes}} ->
        await(append(state, bytes))

      {^port, {:exit_status, _}} ->
        drain(state)

      {:deadline, ^ref} ->
        state |> interrupt(:timeout) |> await()

      {:DOWN, ^caller, :process, _pid, _reason} ->
        state |> interrupt(:cancelled) |> await()

      {:escalate, ^ref} ->
        signal(port, "KILL")
        await(state)
    end
  end

  # The supervisor's last output can arrive just after its exit status.
  defp drain(%{port: port} = state) do
    case outcome(state) do
      {:ok, status, tail} ->
        close(port)
        state = %{state | tail: tail}

        cond do
          status in [126, 127] -> finish(state, nil, nil, :spawn_failure)
          status > 128 -> finish(state, nil, Map.get(@signals, status - 128, status - 128), nil)
          # It finished by itself just before the signal arrived.
          status == 0 -> finish(%{state | interruption: nil}, 0, nil, nil)
          true -> finish(state, status, nil, nil)
        end

      :error ->
        receive do
          {^port, {:data, bytes}} -> state |> append(bytes) |> drain()
        after
          1_000 ->
            close(port)
            finish(state, nil, nil, :cleanup_failure)
        end
    end
  end

  defp outcome(state) do
    case :binary.split(state.tail, "\n" <> state.marker <> " ") do
      [tail, rest] ->
        case Integer.parse(rest) do
          {status, "\n" <> _} -> {:ok, status, tail}
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp finish(state, exit_status, signal, failure) do
    size = byte_size(state.tail)
    over = max(size - state.cap, 0)

    %{
      exit_status: exit_status,
      signal: signal,
      interruption: state.interruption,
      failure: failure,
      tail: :binary.copy(binary_part(state.tail, over, size - over)),
      truncated: state.truncated or over > 0
    }
  end

  defp interrupt(%{interruption: nil} = state, reason) do
    signal(state.port, "TERM")
    Process.send_after(self(), {:escalate, state.ref}, state.grace)
    %{state | interruption: reason}
  end

  defp interrupt(state, _reason), do: state

  defp signal(port, name) do
    Port.command(port, name <> "\n")
  rescue
    ArgumentError -> :ok
  end

  defp close(port) do
    Port.close(port)
  rescue
    ArgumentError -> true
  end

  # Keeps room for the marker line beyond the caller's limit.
  defp append(state, bytes) do
    tail = state.tail <> bytes
    size = byte_size(tail)
    keep = state.cap + 64

    if size > keep,
      do: %{state | tail: :binary.copy(binary_part(tail, size - keep, keep)), truncated: true},
      else: %{state | tail: tail}
  end
end
