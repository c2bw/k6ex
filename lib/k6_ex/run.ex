defmodule K6Ex.Run do
  @moduledoc """
  A run directory and its versioned manifest.

  `remote` is `nil` for local runs. A run from object storage has its
  `remote.location`, and `path` is the local copy of its small files. `remote.samples` is
  `:local` or `:remote` when samples can be read, and otherwise `:not_downloaded`.
  """

  @enforce_keys [:path, :id, :manifest]
  defstruct [:path, :id, :manifest, :remote]

  @type t :: %__MODULE__{path: Path.t(), id: String.t(), manifest: map(), remote: struct() | nil}
end
