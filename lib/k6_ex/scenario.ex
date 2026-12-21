defmodule K6Ex.Scenario do
  @moduledoc """
  A callback for modules that provide a workload.

  Implement `scenario/0` with the builder or `K6Ex.DSL`. The callback is
  invoked when the module is compiled, exported or run through `K6Ex`, so
  supply a trusted local module.
  """

  alias K6Ex.{Test, Validator}

  @callback scenario() :: Test.t()

  @doc false
  @spec resolve(term()) :: {:ok, Test.t()} | {:error, [Validator.error()]}
  def resolve(module) when is_atom(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :scenario, 0) do
      call(module)
    else
      error("expected a loaded module exporting scenario/0")
    end
  end

  def resolve(_), do: error("expected a module exporting scenario/0")

  defp call(module) do
    case module.scenario() do
      %Test{} = test -> {:ok, test}
      _ -> error("scenario/0 must return a K6Ex.Test")
    end
  rescue
    _ -> error("scenario/0 raised an exception")
  catch
    :throw, _ -> error("scenario/0 threw a value")
    :exit, _ -> error("scenario/0 exited")
  end

  defp error(message), do: {:error, [%{path: [:scenario], message: message}]}
end
