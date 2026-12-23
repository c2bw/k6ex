defmodule K6Ex.Manifest do
  @moduledoc false

  alias K6Ex.{Owner, Run}

  @schema_version 1
  @manifest_limit 1_048_576
  @summary_limit 16_777_216
  @engine_statuses ~w(unknown preparing running succeeded failed threshold_failed timed_out cancelled interrupted)
  @data_states ~w(pending complete summary_only partial absent failed)
  @verdicts ~w(unknown none passed failed)

  @spec create(Path.t(), map()) :: {:ok, Run.t()} | {:error, term()}
  def create(parent, attrs) do
    id = 16 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
    path = Path.expand(id, parent)

    manifest =
      Map.merge(
        %{
          "kind" => "run",
          "schema_version" => @schema_version,
          "id" => id,
          "k6ex_version" => to_string(Application.spec(:k6ex, :vsn)),
          "created_at" => DateTime.to_iso8601(DateTime.utc_now()),
          "time_convention" => "utc_epoch_nanoseconds",
          "storage" => %{"id" => "json", "version" => 2},
          "engine_status" => "unknown",
          "threshold_verdict" => "unknown",
          "data_state" => "pending",
          "owner" => Owner.current(),
          "artifacts" => %{}
        },
        Map.drop(attrs, ["schema_version", "id"])
      )

    with :ok <- File.mkdir_p(parent),
         :ok <- File.mkdir(path) do
      run = %Run{path: path, id: id, manifest: manifest}

      with :ok <- File.chmod(path, 0o700),
           :ok <- write_manifest(run) do
        {:ok, run}
      else
        {:error, reason} -> {:error, {:preparing, run, reason}}
      end
    end
  end

  @spec update(Run.t(), map()) :: {:ok, Run.t()} | {:error, term()}
  def update(%Run{} = run, attrs) do
    next = %{run | manifest: Map.merge(run.manifest, Map.drop(attrs, ["id", "schema_version"]))}

    with :ok <- write_manifest(next), do: {:ok, next}
  end

  @spec open(Path.t()) :: {:ok, Run.t()} | {:error, term()}
  def open(path) when is_binary(path) do
    root = Path.expand(path)

    with {:ok, manifest} <- read_manifest(root),
         {:ok, manifest} <- settle(root, manifest),
         :ok <- validate_artifacts(root, manifest["artifacts"]) do
      {:ok, %Run{path: root, id: manifest["id"], manifest: manifest}}
    end
  end

  @doc "The manifest of a run as `open/1` reports it, without looking at other files."
  def describe(root) do
    root = Path.expand(root)
    with {:ok, manifest} <- read_manifest(root), do: settle(root, manifest)
  end

  # Select by metadata first. A missing backend or damaged artifact in the
  # newest run must not silently switch a CI gate to an older run.
  def created_at(root) do
    with {:ok, manifest} <- read_manifest(Path.expand(root)) do
      {:ok, manifest["created_at"] || ""}
    end
  end

  defp read_manifest(root) do
    with {:ok, manifest_path} <- artifact_path(root, "manifest.json"),
         {:ok, manifest} <- read_json(manifest_path, @manifest_limit),
         :ok <- validate(manifest),
         do: {:ok, manifest}
  end

  # A run left unfinished by a dead writer is reported as interrupted. This only
  # changes what the reader sees. The manifest on disk stays as the writer left it.
  defp settle(root, manifest) do
    if unfinished?(manifest) and Owner.status(manifest["owner"]) == :dead do
      # The writer may have finished between our first read and its exit.
      with {:ok, latest} <- read_manifest(root) do
        {:ok, if(unfinished?(latest), do: interrupted(root, latest), else: latest)}
      end
    else
      {:ok, manifest}
    end
  end

  defp unfinished?(manifest),
    do: manifest["engine_status"] in ~w(preparing running) or manifest["data_state"] == "pending"

  defp interrupted(root, manifest) do
    # The writer may have died after moving the raw file but before recording it.
    raw =
      Enum.find(["raw.ndjson", "samples.ndjson.gz"], &match?({:ok, _}, artifact_path(root, &1)))

    artifacts = Map.delete(manifest["artifacts"], "raw")

    engine =
      if manifest["engine_status"] in ~w(preparing running),
        do: "interrupted",
        else: manifest["engine_status"]

    Map.merge(manifest, %{
      "engine_status" => engine,
      "data_state" => if(raw, do: "partial", else: "absent"),
      "artifacts" => if(raw, do: Map.put(artifacts, "raw", raw), else: artifacts)
    })
  end

  @spec artifact_path(Path.t(), Path.t()) :: {:ok, Path.t()} | {:error, term()}
  def artifact_path(root, relative) when is_binary(relative) do
    if String.valid?(relative) and Path.type(relative) == :relative and
         not String.contains?(relative, ["\\", ":", <<0>>]) do
      parts = String.split(relative, "/")

      if Enum.all?(parts, &(&1 not in ["", ".", ".."])),
        do: walk(root, parts),
        else: {:error, :unsafe_artifact}
    else
      {:error, :unsafe_artifact}
    end
  end

  def artifact_path(_, _), do: {:error, :unsafe_artifact}

  @doc false
  @spec read_json(Path.t(), pos_integer()) :: {:ok, term()} | {:error, term()}
  def read_json(path, limit) do
    case File.open(path, [:read, :binary], fn device -> IO.binread(device, limit + 1) end) do
      {:ok, content} when is_binary(content) and byte_size(content) <= limit ->
        case JSON.decode(content) do
          {:ok, value} -> {:ok, value}
          {:error, _} -> {:error, :invalid_json}
        end

      {:ok, content} when is_binary(content) ->
        {:error, :metadata_too_large}

      {:ok, :eof} ->
        {:error, :invalid_json}

      {:ok, error} ->
        error

      {:error, _} = error ->
        error
    end
  end

  @doc false
  @spec write_json(Path.t(), term()) :: :ok | {:error, term()}
  def write_json(path, data), do: write_file(path, [JSON.encode_to_iodata!(data), ?\n])

  @doc """
  Reads k6's end-of-test summary, or returns `nil` when it is missing or unreadable.
  """
  @spec engine_summary(Run.t()) :: map() | nil
  def engine_summary(run) do
    with {:ok, path} <- artifact_path(run.path, "summary.json"),
         {:ok, %{"metrics" => metrics}} when is_map(metrics) <- read_json(path, @summary_limit) do
      metrics
    else
      _ -> nil
    end
  end

  @doc """
  The bytes of a k6 summary without what `setup` returned, which can be a token.

  Returns `:unchanged` when the summary has nothing to remove.
  """
  @spec public_summary(Path.t()) :: :unchanged | {:ok, binary()} | {:error, term()}
  def public_summary(path) do
    case read_json(path, @summary_limit) do
      {:ok, %{"setup_data" => _} = summary} ->
        {:ok, summary |> Map.delete("setup_data") |> JSON.encode!()}

      {:ok, summary} when is_map(summary) ->
        :unchanged

      {:ok, _} ->
        {:error, :invalid_json}

      {:error, _} = error ->
        error
    end
  end

  @doc false
  @spec write_file(Path.t(), iodata()) :: :ok | {:error, term()}
  def write_file(path, data) do
    temp =
      path <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false) <> ".partial"

    result =
      with :ok <- File.write(temp, data, [:binary, :exclusive]),
           :ok <- File.chmod(temp, 0o600),
           :ok <- File.rename(temp, path) do
        :ok
      end

    if result != :ok, do: File.rm(temp)
    result
  end

  defp write_manifest(run) do
    with :ok <- validate(run.manifest) do
      data = JSON.encode_to_iodata!(run.manifest)

      if IO.iodata_length(data) < @manifest_limit,
        do: write_file(Path.join(run.path, "manifest.json"), [data, ?\n]),
        else: {:error, :metadata_too_large}
    end
  end

  defp walk(root, [part | rest]) do
    path = Path.join(root, part)

    case File.lstat(path) do
      {:ok, %{type: :regular}} when rest == [] -> {:ok, path}
      {:ok, %{type: :directory}} when rest != [] -> walk(path, rest)
      {:ok, _} -> {:error, :unsafe_artifact}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc false
  def validate(%{"schema_version" => version}) when version != @schema_version,
    do: {:error, :incompatible_schema}

  def validate(%{
        "schema_version" => @schema_version,
        "id" => id,
        "engine_status" => engine,
        "data_state" => state,
        "threshold_verdict" => verdict,
        "storage" => %{"id" => storage_id, "version" => storage_version},
        "artifacts" => artifacts
      })
      when is_binary(id) and byte_size(id) > 0 and engine in @engine_statuses and
             state in @data_states and verdict in @verdicts and is_binary(storage_id) and
             is_integer(storage_version) and is_map(artifacts) do
    if state == "complete" and
         (not Map.has_key?(artifacts, "metrics") or not Map.has_key?(artifacts, "samples")),
       do: {:error, :incomplete_manifest},
       else: :ok
  end

  def validate(_), do: {:error, :invalid_manifest}

  defp validate_artifacts(root, artifacts) do
    Enum.reduce_while(artifacts, :ok, fn {_kind, path}, :ok ->
      case artifact_path(root, path) do
        {:ok, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:artifact, reason}}}
      end
    end)
  end
end
