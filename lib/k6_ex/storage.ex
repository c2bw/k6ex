defmodule K6Ex.Storage do
  @moduledoc false

  alias K6Ex.Sample

  @type artifact :: Path.t()
  @type writer :: term()
  @type batch :: [Sample.t()]

  @callback open_writer(Path.t(), map(), keyword()) :: {:ok, writer()} | {:error, term()}
  @callback append(writer(), batch()) :: {:ok, writer()} | {:error, term()}
  @callback finish(writer()) :: {:ok, [artifact()]} | {:error, term()}
  @callback abort(writer()) :: :ok
  @callback stream_batches(artifact() | [artifact()], keyword()) :: Enumerable.t()

  @optional_callbacks open_writer: 3, append: 2, finish: 1, abort: 1
end
