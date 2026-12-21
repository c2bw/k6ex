defmodule K6Ex.Run do
  @moduledoc "A local run directory and its versioned manifest."

  @enforce_keys [:path, :id, :manifest]
  defstruct [:path, :id, :manifest]

  @type t :: %__MODULE__{path: Path.t(), id: String.t(), manifest: map()}
end
