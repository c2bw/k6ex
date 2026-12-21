defmodule K6Ex.Step do
  @moduledoc false

  @type t :: %__MODULE__{
          kind:
            :get
            | :post
            | :put
            | :patch
            | :delete
            | :check
            | :extract
            | :live
            | :channel
            | :one_of
            | :sleep,
          value: term(),
          options: term()
        }
  @enforce_keys [:kind, :value]
  defstruct [:source, :kind, :value, options: []]
end
