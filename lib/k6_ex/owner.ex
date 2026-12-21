defmodule K6Ex.Owner do
  @moduledoc false

  # Identifies the process writing a run, so a reader can tell a live run from
  # one whose writer died. Linux only: elsewhere, and for runs from another
  # machine or PID namespace, the answer is :unknown.

  @type status :: :alive | :dead | :unknown

  @spec current() :: map() | nil
  def current do
    pid = System.pid()

    with {:ok, boot} <- boot_id(),
         {:ok, namespace} <- File.read_link("/proc/self/ns/pid"),
         {:ok, started} <- start_time(pid) do
      %{
        "host" => host(),
        "boot_id" => boot,
        "pid_namespace" => namespace,
        "os_pid" => pid,
        "os_started" => started,
        "process" => self() |> :erlang.pid_to_list() |> List.to_string()
      }
    else
      _ -> nil
    end
  end

  @spec status(term()) :: status()
  def status(%{
        "host" => host,
        "boot_id" => boot,
        "pid_namespace" => namespace,
        "os_pid" => pid,
        "os_started" => started,
        "process" => process
      })
      when is_binary(pid) and is_binary(process) do
    with true <- Regex.match?(~r/\A[0-9]{1,10}\z/, pid),
         true <- host == host(),
         {:ok, current_boot} <- boot_id(),
         {:ok, current_namespace} <- File.read_link("/proc/self/ns/pid") do
      cond do
        boot != current_boot -> :dead
        namespace != current_namespace -> :unknown
        true -> process_status(pid, started, process)
      end
    else
      _ -> :unknown
    end
  end

  def status(_), do: :unknown

  defp process_status(pid, started, process) do
    case start_time(pid) do
      {:ok, ^started} -> if pid == System.pid(), do: local_status(process), else: :alive
      # The PID now belongs to a later process.
      {:ok, _} -> :dead
      {:error, reason} when reason in [:enoent, :esrch, :exited] -> :dead
      {:error, _} -> :unknown
    end
  end

  defp local_status(process) do
    if process |> String.to_charlist() |> :erlang.list_to_pid() |> Process.alive?(),
      do: :alive,
      else: :dead
  rescue
    ArgumentError -> :unknown
  end

  # The command name in field 2 may contain spaces and parentheses. Field 3 is
  # the state and field 22 is the start time in clock ticks since boot.
  defp start_time(pid) do
    with {:ok, stat} <- File.read("/proc/#{pid}/stat") do
      case stat |> String.split(") ") |> List.last() |> String.split() do
        [state | _] when state in ["Z", "X"] -> {:error, :exited}
        fields when length(fields) > 19 -> {:ok, Enum.at(fields, 19)}
        _ -> {:error, :invalid_stat}
      end
    end
  end

  defp boot_id do
    with {:ok, id} <- File.read("/proc/sys/kernel/random/boot_id"), do: {:ok, String.trim(id)}
  end

  # A digest is enough to compare hosts without recording the machine's name.
  defp host do
    {:ok, name} = :inet.gethostname()

    machine =
      case File.read("/etc/machine-id") do
        {:ok, id} -> id
        _ -> ""
      end

    :crypto.hash(:sha256, ["k6ex", 0, name, 0, machine])
    |> binary_part(0, 8)
    |> Base.encode16(case: :lower)
  end
end
