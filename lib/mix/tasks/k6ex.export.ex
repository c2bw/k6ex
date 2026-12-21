defmodule Mix.Tasks.K6ex.Export do
  @shortdoc "Exports a workload to portable k6 JavaScript"
  @moduledoc """
  Exports a workload from a trusted local Elixir file.

      mix k6ex.export load/checkout.exs --output tmp/checkout.js

  The input file executes arbitrary Elixir code and must evaluate to a
  `K6Ex.Test` struct or a module implementing `K6Ex.Scenario`. Export does not
  start k6 or the host application.
  """
  use Mix.Task

  alias K6Ex.CLI

  @usage "Usage: mix k6ex.export FILE.exs --output FILE.js"

  @impl Mix.Task
  def run(args) do
    case CLI.parse!(args, [output: :string], @usage) do
      {[output: output], [path]} ->
        with {:error, _} = error <- path |> CLI.load_test!() |> K6Ex.export(output),
             do: CLI.ok!(error)

        Mix.shell().info(CLI.terminal(Path.expand(output)))

      _ ->
        Mix.raise(@usage)
    end
  end
end
