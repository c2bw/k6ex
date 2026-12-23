defmodule K6Ex.Execution do
  @moduledoc false

  # Runs a child under a small /bin/sh supervisor. The supervisor forwards
  # signals, stops the child when this VM dies, and confirms that it was reaped.

  @typedoc """
  What cancels a child: the monitor of the process that owns the run, and the
  reference in a `{:stop, reference}` message.
  """
  @type cancel :: {owner_monitor :: reference(), stop :: reference()}

  @supervisor_path Path.join(__DIR__, "supervise.sh")
  @external_resource @supervisor_path
  @supervisor File.read!(@supervisor_path)

  @type result :: %{
          exit_status: non_neg_integer() | nil,
          signal: atom() | integer() | nil,
          interruption: :timeout | :cancelled | nil,
          cancelled: boolean(),
          failure: :spawn_failure | :cleanup_failure | nil,
          duration_ms: non_neg_integer(),
          tail: binary(),
          truncated: boolean()
        }

  # What a child gets of this VM's environment with `inherit_env: false`. The shell
  # needs PATH. The proxy variables are those that Go, and so k6, reads.
  @system_variables ~w(PATH HOME TMPDIR TZ LANG LC_ALL SSL_CERT_FILE SSL_CERT_DIR
                       HTTP_PROXY HTTPS_PROXY NO_PROXY http_proxy https_proxy no_proxy)

  @signals %{1 => :sighup, 2 => :sigint, 6 => :sigabrt, 9 => :sigkill, 15 => :sigterm}

  @spec run([binary()], cancel(), map()) :: result()
  def run(argv, cancel, options) do
    started = System.monotonic_time(:millisecond)
    ref = make_ref()
    timer = start_timer({:deadline, ref}, options.timeout)
    marker = Base.encode16(:crypto.strong_rand_bytes(16))

    state = %{
      port: nil,
      ref: ref,
      cancel: cancel,
      cancelled: false,
      marker: marker,
      grace: options.grace_period,
      cap: options.max_log_bytes,
      interruption: nil,
      tail: "",
      truncated: false
    }

    result =
      if cancelled?(cancel) do
        finish(%{state | interruption: :cancelled, cancelled: true}, nil, nil, nil)
      else
        case launch(argv, marker, options) do
          {:ok, port} -> await(%{state | port: port})
          :error -> finish(state, nil, nil, :spawn_failure)
        end
      end

    if timer, do: Process.cancel_timer(timer, async: true, info: false)
    Map.put(result, :duration_ms, System.monotonic_time(:millisecond) - started)
  end

  @doc "Whether a cancellation is waiting. It takes the message, so act on the answer."
  @spec cancelled?(cancel()) :: boolean()
  def cancelled?({monitor, stop}) do
    receive do
      {:DOWN, ^monitor, :process, _, _} -> true
      {:stop, ^stop} -> true
    after
      0 -> false
    end
  end

  defp launch(argv, marker, options) do
    # The shell can only wait for whole seconds.
    grace = Integer.to_string(ceil(options.grace_period / 1_000))
    args = ["-c", @supervisor, "k6ex", marker, grace | argv]

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        :use_stdio,
        :hide,
        args: args,
        env: environment(options),
        cd: options.cwd
      ])

    {:ok, port}
  rescue
    _ in [ErlangError, ArgumentError] -> :error
  end

  @doc "The variables a child gets from this VM with `inherit_env: false`."
  @spec system_variables() :: [String.t()]
  def system_variables, do: @system_variables

  # A port always inherits the environment, so the other variables are unset one by
  # one. This reads the names at each launch, to include those set since the last.
  defp environment(options) do
    unset =
      if options.inherit_env do
        %{}
      else
        kept = Enum.map(@system_variables, &String.to_charlist/1)
        for {key, _} <- :os.env(), key not in kept, into: %{}, do: {key, false}
      end

    explicit =
      Map.new(options.env, fn {key, value} ->
        {String.to_charlist(key), value && String.to_charlist(value)}
      end)

    unset |> Map.merge(explicit) |> Map.to_list()
  end

  defp start_timer(_message, :infinity), do: nil
  defp start_timer(message, ms), do: Process.send_after(self(), message, ms)

  defp await(%{port: port, ref: ref, cancel: {monitor, stop}} = state) do
    receive do
      {^port, {:data, bytes}} ->
        state = append(state, bytes)
        # The supervisor waits for the port to close after its last line.
        if String.ends_with?(bytes, "\n") and outcome(state) != :error,
          do: drain(state),
          else: await(state)

      # The supervisor itself was killed.
      {^port, {:exit_status, _}} ->
        drain(state)

      {:deadline, ^ref} ->
        state |> interrupt(:timeout) |> await()

      {:DOWN, ^monitor, :process, _pid, _reason} ->
        state |> cancel() |> await()

      {:stop, ^stop} ->
        state |> cancel() |> await()

      {:escalate, ^ref} ->
        signal(port, "KILL")
        await(state)
    end
  end

  # The last output can arrive just after an exit status.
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
      cancelled: state.cancelled,
      failure: failure,
      tail: :binary.copy(binary_part(state.tail, over, size - over)),
      truncated: state.truncated or over > 0
    }
  end

  # `cancelled` records the request even if the child then exits normally.
  defp cancel(state), do: interrupt(%{state | cancelled: true}, :cancelled)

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
