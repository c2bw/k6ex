defmodule K6Ex.Handle do
  @moduledoc """
  A run started with `K6Ex.start/2`, for `K6Ex.stop/1` and `K6Ex.await/2`.

  Its fields are internal. The process that started the run owns it, and k6 stops
  when that process ends.
  """

  alias K6Ex.Error

  @enforce_keys [:owner, :pid, :ref, :delivered]
  defstruct [:owner, :pid, :ref, :delivered]

  @opaque t :: %__MODULE__{
            owner: pid(),
            pid: pid(),
            ref: reference(),
            delivered: :atomics.atomics_ref()
          }

  # The run process keeps the result until its owner asks for it, so an owner that
  # never awaits gets no message. It ends once the owner confirms the result.

  @doc false
  @spec start((K6Ex.Execution.cancel() -> result)) :: t() when result: term()
  def start(fun) do
    owner = self()
    ref = make_ref()

    pid =
      spawn(fn ->
        result = fun.({Process.monitor(owner), ref})
        # The run may have used up the message of the first monitor.
        deliver(result, Process.monitor(owner), ref)
      end)

    %__MODULE__{owner: owner, pid: pid, ref: ref, delivered: :atomics.new(1, [])}
  end

  @doc false
  @spec stop(t()) :: :ok
  def stop(%__MODULE__{pid: pid, ref: ref}) do
    send(pid, {:stop, ref})
    :ok
  end

  @doc false
  @spec await(t(), timeout()) :: term()
  def await(%__MODULE__{owner: owner}, _timeout) when owner != self() do
    raise ArgumentError,
          "only the process that started a run can await it, " <>
            "expected #{inspect(owner)}, got #{inspect(self())}"
  end

  def await(%__MODULE__{} = handle, timeout) do
    if :atomics.get(handle.delivered, 1) == 1 do
      message = "the result of this run was already returned by an earlier await"
      {:error, %Error{kind: :already_awaited, message: message}}
    else
      request(handle, timeout)
    end
  end

  defp request(%{pid: pid, ref: ref} = handle, timeout) do
    # Replies go to an alias that ends with the monitor. A late one is dropped.
    reply = Process.monitor(pid, alias: :demonitor)
    send(pid, {:await, ref, reply})

    receive do
      {^reply, result} ->
        Process.demonitor(reply, [:flush])
        accept(handle, result)

      {:DOWN, ^reply, :process, _, _} ->
        message = "k6 execution owner stopped unexpectedly"
        {:error, %Error{kind: :spawn_failure, message: message}}
    after
      timeout ->
        Process.demonitor(reply, [:flush])

        receive do
          {^reply, result} -> accept(handle, result)
        after
          0 -> exit({:timeout, {K6Ex, :await, [handle, timeout]}})
        end
    end
  end

  defp accept(handle, result) do
    :atomics.put(handle.delivered, 1, 1)
    send(handle.pid, {:delivered, handle.ref})
    result
  end

  defp deliver(result, monitor, ref) do
    receive do
      {:await, ^ref, reply} ->
        send(reply, {reply, result})
        deliver(result, monitor, ref)

      {:delivered, ^ref} ->
        :ok

      {:DOWN, ^monitor, :process, _, _} ->
        :ok

      # Such as a stop that came too late.
      _ ->
        deliver(result, monitor, ref)
    end
  end
end
