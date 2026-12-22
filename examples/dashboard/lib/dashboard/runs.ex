defmodule Dashboard.Runs do
  @moduledoc """
  Finds runs. A source is a results directory or an object storage prefix from the
  configuration. Pages name it by its position, so a URL never contains a path.
  """

  alias K6Ex.{Error, Results}

  def sources, do: Application.get_env(:dashboard, :sources, [])

  def list(index) do
    with {:ok, source} <- source(index), do: Results.list(source)
  end

  @doc "The part of a location that identifies a run within its source."
  def id(%{"location" => location}), do: Path.basename(location)

  @doc "Opens `INDEX/ID`."
  def open(reference, opts \\ []) do
    with [index, id] <- String.split(reference || "", "/"),
         # No separators or dots that lead elsewhere.
         true <- id =~ ~r/\A[A-Za-z0-9_-][A-Za-z0-9._-]*\z/,
         {:ok, source} <- source(index) do
      if remote?(source) do
        cache = Application.get_env(:dashboard, :cache_dir, ".k6ex/remote")
        Results.open("#{String.trim_trailing(source, "/")}/#{id}", [cache_dir: cache] ++ opts)
      else
        Results.open(Path.join(source, id))
      end
    else
      {:error, _} = error -> error
      _ -> {:error, %Error{kind: :not_found, message: "This address names no run"}}
    end
  end

  @doc "Whether the samples can be read without a download that the user did not ask for."
  def readable?(run), do: run.remote == nil or run.remote.samples != :not_downloaded

  def remote?(source), do: String.starts_with?(source, "s3://")

  defp source(index) do
    with {n, ""} when n >= 0 <- Integer.parse(to_string(index)),
         source when is_binary(source) <- Enum.at(sources(), n) do
      {:ok, source}
    else
      _ -> {:error, %Error{kind: :not_found, message: "This source is not configured"}}
    end
  end
end
