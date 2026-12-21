defmodule Mix.Tasks.K6ex.Limit do
  @shortdoc "Finds the highest load a workload can take"
  @moduledoc """
  Use `--storage vortex` for optional columnar storage. JSON is the default.

  Raises the load in short runs until a threshold or check fails.

      mix k6ex.limit load/checkout.exs --base-url http://127.0.0.1:4000
      mix k6ex.limit load/checkout.exs --start-rate 50 --step-duration 20s

  Options: `--start-rate`, `--max-rate`, `--step-duration`, `--max-vus` and
  `--precision`, described in `K6Ex.Limit`, and `--base-url`, `--results-dir`,
  `--k6-path` and `--json`. `--env NAME` passes a variable to k6, as in
  `mix k6ex.run`.

  Point it only at a system that you may overload.
  """
  use Mix.Task

  alias K6Ex.{CLI, Limit, Summary}

  @usage "Usage: mix k6ex.limit FILE.exs [--base-url URL] [--env NAME] [--start-rate N] [--max-rate N] [--step-duration TIME] [--max-vus N] [--storage json|vortex] [--json]"

  @impl Mix.Task
  def run(args) do
    switches = [
      storage: :string,
      retention: :string,
      base_url: :string,
      env: [:string, :keep],
      results_dir: :string,
      k6_path: :string,
      start_rate: :integer,
      max_rate: :integer,
      step_duration: :string,
      max_vus: :integer,
      precision: :integer,
      json: :boolean
    ]

    case CLI.parse!(args, switches, @usage) do
      {opts, [path]} -> find(CLI.load_test!(path), opts |> CLI.storage!() |> CLI.env!())
      _ -> Mix.raise(@usage)
    end
  end

  defp find(test, opts) do
    {json?, opts} = Keyword.pop(opts, :json, false)

    case Limit.find(test, [on_step: &IO.puts(:stderr, step(&1))] ++ opts) do
      {:ok, limit} ->
        Mix.shell().info(
          if json?, do: JSON.encode!(to_map(limit)), else: CLI.terminal(Limit.text(limit))
        )

      {:error, _} = error ->
        CLI.report(error, false)
    end
  end

  defp step(step) do
    result = if step.passed, do: "ok", else: "failed, #{step.reason}"

    CLI.terminal("#{step.rate}/s: p95 #{Summary.ms(step.p95_ms)}, #{result}")
  end

  defp to_map(limit) do
    limit
    |> Map.from_struct()
    |> Map.merge(%{schema_version: 1, kind: "limit"})
    |> Map.update!(:steps, fn steps ->
      Enum.map(steps, &(&1 |> Map.delete(:run) |> Map.put(:run_path, &1.run.path)))
    end)
  end
end
