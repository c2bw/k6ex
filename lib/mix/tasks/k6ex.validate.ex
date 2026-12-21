defmodule Mix.Tasks.K6ex.Validate do
  @shortdoc "Checks a trusted Elixir workload without running k6"
  @moduledoc """
  Evaluates a trusted .exs file, checks the workload and compiles the JavaScript.
  Reports missing env/1 references by name. Use --skip-env to defer that check.
  With the project default `inherit_env: false`, only the documented system variables
  and those named with `--env NAME` count, because k6 does not get any others. Give
  the same `--env` options as to `mix k6ex.run`.
  Threshold expressions are interpreted by k6 at execution time.

      mix k6ex.validate load/home.exs
  """
  use Mix.Task
  alias K6Ex.{CLI, Error, Scenario, Test}

  @usage "Usage: mix k6ex.validate FILE.exs [--env NAME] [--skip-env]"

  @impl true
  def run(args) do
    case CLI.parse!(args, [skip_env: :boolean, env: [:string, :keep]], @usage) do
      {opts, [path]} ->
        {_, info} = prepare(path)
        if info["steps"] == [], do: Mix.raise("Expected at least one iteration step")

        unless opts[:skip_env] do
          given = opts |> CLI.env!() |> Keyword.get(:env, %{}) |> Map.keys()
          missing = missing(info["environment"] -- given)

          if missing != [],
            do: Mix.raise("Missing environment variables: " <> Enum.join(missing, ", "))
        end

        Mix.shell().info("Valid workload " <> CLI.terminal(info["name"]))

      _ ->
        Mix.raise("Expected one .exs workload")
    end
  end

  defp missing(names) do
    {:ok, defaults} = K6Ex.Config.resolve([])
    inherit? = Keyword.get(defaults, :inherit_env, true)

    Enum.reject(names, fn name ->
      System.get_env(name) != nil and
        (inherit? or name in K6Ex.Execution.system_variables())
    end)
  end

  @doc false
  def prepare(path) do
    test =
      case CLI.load_test!(path) do
        %Test{} = test ->
          test

        module ->
          case Scenario.resolve(module) do
            {:ok, test} -> test
            {:error, errors} -> Mix.raise(Error.specification(errors).message)
          end
      end

    js = CLI.ok!(K6Ex.compile(test))
    {:ok, info} = K6Ex.Compiler.JS.describe(test)
    {js, info}
  end
end
