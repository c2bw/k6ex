defmodule K6Ex.Sample do
  @moduledoc """
  One point in the k6 output, with its source order and UTC epoch nanoseconds.

  Tags retain their JSON values and string keys. For both a missing `tags` field
  and an explicit JSON null, `tags` is `nil`. Use `tags_present?` to tell them
  apart. Extra fields are kept under `"record"` and `"data"` in `metadata`.
  """

  @enforce_keys [:seq, :timestamp_ns, :metric, :value]
  defstruct [:seq, :timestamp_ns, :metric, :value, :tags, tags_present?: false, metadata: %{}]

  @type t :: %__MODULE__{
          seq: non_neg_integer(),
          timestamp_ns: integer(),
          metric: String.t(),
          value: number(),
          tags: map() | nil,
          tags_present?: boolean(),
          metadata: map()
        }
end
