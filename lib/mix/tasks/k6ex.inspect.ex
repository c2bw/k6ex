defmodule Mix.Tasks.K6ex.Inspect do
  @shortdoc "Inspects the manifest of a saved run"
  @moduledoc """
  Summarizes a recorded run without starting k6 or the host application.

      mix k6ex.inspect tmp/runs/RUN_ID
      mix k6ex.inspect latest
      mix k6ex.inspect tmp/runs/RUN_ID --json

  `latest` is the newest run in `--results-dir`, `.k6ex/runs` by default.
  """
  use Mix.Task

  alias K6Ex.CLI

  @usage "Usage: mix k6ex.inspect RUN_DIR|latest [--results-dir DIR] [--json]"

  @impl Mix.Task
  def run(args) do
    case CLI.parse!(args, [json: :boolean, results_dir: :string], @usage) do
      {opts, [path]} ->
        run = CLI.open_run!(path, opts[:results_dir])
        CLI.report({:ok, run}, opts[:json])

        if run.manifest["sample_count"] && !opts[:json],
          do: Mix.shell().info("Samples: #{run.manifest["sample_count"]}")

      _ ->
        Mix.raise(@usage)
    end
  end
end
