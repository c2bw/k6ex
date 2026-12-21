defmodule K6Ex.Storage.JSON do
  @moduledoc false

  @behaviour K6Ex.Storage

  alias K6Ex.Import

  @chunk 262_144

  @spec compress(Path.t(), Path.t()) :: :ok | {:error, term()}
  def compress(source, destination) do
    partial = destination <> ".partial"
    modes = [:read, :raw, :binary]

    result =
      with {:ok, input} <- File.open(source, modes) do
        try do
          with {:ok, output} <- File.open(partial, [:write, :raw, :binary]) do
            try do
              with :ok <- File.chmod(partial, 0o600), do: store(input, output)
            after
              File.close(output)
            end
          end
        after
          File.close(input)
        end
      end

    with :ok <- result, :ok <- File.rename(partial, destination) do
      :ok
    else
      error ->
        File.rm(partial)
        error
    end
  end

  # An import can already be compressed. Its bytes are kept.
  defp store(input, output) do
    magic = :file.read(input, 2)

    with {:ok, 0} <- :file.position(input, 0) do
      if magic == {:ok, <<0x1F, 0x8B>>},
        do: with({:ok, _} <- :file.copy(input, output), do: :ok),
        else: deflate(input, output)
    end
  end

  defp deflate(input, output) do
    z = :zlib.open()

    try do
      # A low level is several times faster and still shrinks k6 output about 20 times.
      :ok = :zlib.deflateInit(z, 2, :deflated, 31, 8, :default)
      copy(z, input, output)
    after
      :zlib.close(z)
    end
  end

  defp copy(z, input, output) do
    case :file.read(input, @chunk) do
      {:ok, bytes} ->
        with :ok <- :file.write(output, :zlib.deflate(z, bytes)), do: copy(z, input, output)

      :eof ->
        :file.write(output, :zlib.deflate(z, "", :finish))

      error ->
        error
    end
  end

  @spec validate(Path.t(), keyword()) ::
          {:ok, Import.report()} | {:error, K6Ex.ReadError.t() | {:invalid_option, atom()}}
  defdelegate validate(path, opts \\ []), to: Import

  @spec samples(Path.t(), keyword()) :: Enumerable.t()
  defdelegate samples(path, opts \\ []), to: Import

  @impl true
  def stream_batches([artifact], opts), do: stream_batches(artifact, opts)
  def stream_batches(path, opts), do: Import.batches(path, opts)
end
