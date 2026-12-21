defmodule K6Ex.Test do
  @moduledoc """
  A workload as plain data. Build it with the functions of `K6Ex` or with
  `K6Ex.DSL`.

  Only `name` is meant to be read. The other fields can change in any release.
  """

  defmodule Env do
    @moduledoc false
    @enforce_keys [:name]
    defstruct [:name]
  end

  defmodule Var do
    @moduledoc false
    @enforce_keys [:name]
    defstruct [:name]
  end

  defmodule Field do
    @moduledoc false
    @enforce_keys [:data, :name]
    defstruct [:data, :name]
  end

  defmodule Template do
    @moduledoc false
    @enforce_keys [:parts]
    defstruct [:parts]
  end

  @typedoc "A value that k6 looks up while it runs, made by `K6Ex.var/1`, `K6Ex.field/2` or `K6Ex.env/1`."
  @type reference_value :: %Env{} | %Var{} | %Field{}

  @typedoc "Text with references in it, made by `K6Ex.template/1`."
  @type template :: %Template{}

  @type t :: %__MODULE__{
          name: String.t(),
          locations: map(),
          profiles: list(),
          thresholds: list(),
          request_defaults: keyword(),
          data: list(),
          setup: list(),
          steps: list()
        }

  @enforce_keys [:name]
  defstruct [
    :name,
    locations: %{},
    profiles: [],
    thresholds: [],
    request_defaults: [],
    data: [],
    setup: [],
    steps: []
  ]
end
