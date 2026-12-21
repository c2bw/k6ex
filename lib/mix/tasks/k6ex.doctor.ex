defmodule Mix.Tasks.K6ex.Doctor do
  @shortdoc "Checks that load tests can run here"
  @moduledoc """
  Checks the k6 installation and the results directory.

      mix k6ex.doctor
      mix k6ex.doctor --k6-path /opt/k6 --base-url http://127.0.0.1:4000

  With `--base-url` it also opens a TCP connection to the target. It sends no
  requests. Exits nonzero when a check fails. Warnings do not fail.
  """
  use Mix.Task

  alias K6Ex.{CLI, Runner, Validator}

  @usage "Usage: mix k6ex.doctor [--k6-path FILE] [--results-dir DIR] [--base-url URL]"

  @impl Mix.Task
  def run(args) do
    switches = [k6_path: :string, results_dir: :string, base_url: :string]

    opts =
      case CLI.parse!(args, switches, @usage) do
        {opts, []} -> opts
        _ -> Mix.raise(@usage)
      end

    checks =
      [
        k6(opts[:k6_path] || Application.get_env(:k6ex, :k6_path)),
        results(opts[:results_dir] || K6Ex.Config.results_dir()),
        ignored()
      ] ++
        if(opts[:base_url], do: [target(opts[:base_url])], else: [])

    Enum.each(checks, fn {status, text} ->
      label = %{ok: "ok   ", warning: "warn ", error: "error"}[status]
      Mix.shell().info(label <> " " <> CLI.terminal(text))
    end)

    failed = Enum.count(checks, &(elem(&1, 0) == :error))
    if failed > 0, do: Mix.raise("#{failed} of #{length(checks)} checks failed")
  end

  defp k6(path) do
    tested = Enum.join(Runner.tested_versions(), " and ")

    case Runner.probe(path) do
      {:ok, executable, version} ->
        if Runner.supported?(version),
          do: {:ok, "k6 #{version} at #{executable}"},
          else:
            {:warning,
             "k6 #{version} at #{executable}. k6ex is tested with #{tested}. With this version, " <>
               "threshold failures are reported as an unclassified failure"}

      {:error, %{kind: :missing_executable}} ->
        {:error, "k6 was not found. Install it with mix k6ex.install"}

      {:error, error} ->
        {:error, error.message}
    end
  end

  defp results(dir) do
    probe = Path.join(dir, ".doctor-#{System.unique_integer([:positive])}")

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(probe, "", [:exclusive]),
         :ok <- File.rm(probe) do
      {:ok, "results can be written to #{dir}"}
    else
      {:error, reason} -> {:error, "cannot write to #{dir}: #{:file.format_error(reason)}"}
    end
  end

  defp ignored do
    case System.cmd("git", ["check-ignore", "-q", ".k6ex/runs/example"], stderr_to_stdout: true) do
      {_, 0} -> {:ok, "Git ignores .k6ex"}
      {_, 1} -> {:warning, "add /.k6ex/ to .gitignore, recorded runs can hold sensitive data"}
      _ -> {:ok, "not a Git repository"}
    end
  rescue
    ErlangError -> {:ok, "Git is not installed"}
  end

  defp target(url) do
    with :ok <- Validator.validate_base_url(url),
         %URI{host: host, port: port} = URI.parse(url),
         host = host |> String.trim_leading("[") |> String.trim_trailing("]"),
         {:ok, socket} <- connect(String.to_charlist(host), port) do
      :gen_tcp.close(socket)
      {:ok, "#{url} accepts connections"}
    else
      {:error, [%{message: message}]} -> {:error, "base URL: #{message}"}
      {:error, reason} -> {:error, "cannot connect to #{url}: #{:inet.format_error(reason)}"}
    end
  end

  defp connect(host, port) do
    with {:error, _} <- :gen_tcp.connect(host, port, [:binary], 3_000),
         do: :gen_tcp.connect(host, port, [:binary, :inet6], 3_000)
  end
end
