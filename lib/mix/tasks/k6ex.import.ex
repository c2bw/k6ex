defmodule Mix.Tasks.K6ex.Import do
  @shortdoc "Imports saved k6 granular JSON output"
  @moduledoc """
  Use `--storage vortex` for optional columnar storage. JSON is the default.

  Imports k6 NDJSON into a new local run.

      mix k6ex.import samples.ndjson --label baseline --results-dir tmp/runs
      mix k6ex.import samples.ndjson --salvage --json

  Salvage skips invalid records and marks the result partial. JSON output goes
  to stdout. Usage and operation errors go to stderr.
  """
  use Mix.Task

  alias K6Ex.CLI

  @usage "Usage: mix k6ex.import FILE [--label LABEL] [--results-dir DIR] [--salvage] [--storage json|vortex] [--json]"

  @impl Mix.Task
  def run(args) do
    switches = [
      label: :string,
      results_dir: :string,
      storage: :string,
      salvage: :boolean,
      json: :boolean
    ]

    case CLI.parse!(args, switches, @usage) do
      {opts, [path]} ->
        import_opts = [
          storage: CLI.storage!(opts)[:storage] || :json,
          mode: if(opts[:salvage], do: :salvage, else: :strict)
        ]

        result =
          K6Ex.Results.import(path, import_opts ++ Keyword.take(opts, [:label, :results_dir]))

        CLI.report(result, opts[:json])

      _ ->
        Mix.raise(@usage)
    end
  end
end
