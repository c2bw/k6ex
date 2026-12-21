defmodule K6Ex.Metric do
  @moduledoc """
  A metric declaration emitted by k6.

  Metric identifiers, types and units use binaries from the source. Thresholds
  and submetrics retain their source representation. Extra fields are kept
  under `"record"` and `"data"` in `metadata`.
  """

  @enforce_keys [:name, :type]
  defstruct [:name, :type, :contains, :thresholds, :submetrics, metadata: %{}]

  @type t :: %__MODULE__{
          name: String.t(),
          type: String.t(),
          contains: String.t() | nil,
          thresholds: term(),
          submetrics: term(),
          metadata: map()
        }
end
