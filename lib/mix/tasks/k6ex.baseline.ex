defmodule Mix.Tasks.K6ex.Baseline do
  @shortdoc "Saves a run as a named baseline"
  @moduledoc """
  Saves a complete, successful run for later comparisons.

      mix k6ex.baseline main
      mix k6ex.baseline main tmp/runs/RUN_ID

  Without a run directory it takes the newest run in `--results-dir`,
  `.k6ex/runs` by default. A baseline with the same name is replaced.
  """
  use Mix.Task

  alias K6Ex.{Baseline, CLI}

  @usage "Usage: mix k6ex.baseline NAME [RUN_DIR|latest] [--results-dir DIR]"

  @impl Mix.Task
  def run(args) do
    {opts, name, path} =
      case CLI.parse!(args, [results_dir: :string], @usage) do
        {opts, [name]} -> {opts, name, "latest"}
        {opts, [name, path]} -> {opts, name, path}
        _ -> Mix.raise(@usage)
      end

    saved = path |> CLI.open_run!(opts[:results_dir]) |> Baseline.save(name) |> CLI.ok!()
    Mix.shell().info("Saved run #{saved.id} as baseline #{name} in #{CLI.terminal(saved.path)}")
  end
end
