defmodule Mix.Tasks.K6ex.Preview do
  @shortdoc "Shows the declared load, operations and thresholds"
  @moduledoc """
  Evaluates a trusted workload without launching k6. The default outline omits
  payloads. The --js output includes literal data and can contain secrets.

      mix k6ex.preview load/home.exs [--json | --js]
  """
  use Mix.Task
  alias K6Ex.CLI
  @usage "Usage: mix k6ex.preview FILE.exs [--json | --js]"
  @impl true
  def run(args) do
    case CLI.parse!(args, [js: :boolean, json: :boolean], @usage) do
      {opts, [path]} when length(opts) <= 1 ->
        {js, info} = Mix.Tasks.K6ex.Validate.prepare(path)

        cond do
          opts[:js] ->
            IO.write(js)

          opts[:json] ->
            IO.puts(JSON.encode!(info))

          true ->
            Mix.shell().info(CLI.terminal(info["name"]))

            for key <- ~w(profile setup steps thresholds environment) do
              Mix.shell().info("#{key}  #{JSON.encode!(info[key])}")
            end
        end

      _ ->
        Mix.raise(@usage)
    end
  end
end
