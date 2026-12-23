defmodule K6Ex.Remote do
  @moduledoc false
  # Finished runs in S3-compatible storage. `K6Ex.Results` has the public functions.
  #
  # A run is the objects below PREFIX/runs/ID/. Its manifest is written last and names every other
  # object with its size and SHA-256, so a run without a manifest was never published.

  alias K6Ex.{Error, Manifest, Run}
  alias K6Ex.Remote.S3

  @derive {Inspect, only: [:location, :samples]}
  @enforce_keys [:location, :samples]
  # `samples` is `:remote`, `:local` or `:not_downloaded`, and `source` what Vortex reads from.
  defstruct [:location, :samples, :source]

  # Scripts and logs are never published.
  @artifacts ~w(samples metrics analysis summary application)
  @required ~w(samples metrics)

  # Everything else in a manifest stays here, such as the host and process that recorded it.
  @manifest ~w(kind schema_version id k6ex_version k6_version created_at started_at finished_at
               duration_ms time_convention storage decoder engine_status engine_error exit_status
               termination_signal threshold_verdict failed_thresholds requests_per_second
               data_state sample_count min_timestamp_ns max_timestamp_ns unresolved_metrics
               skipped_records label provenance target_alias source_revision script_sha256
               declared_workload load_override retention cleanup_confirmed)

  @connection [:endpoint, :region, :credentials, :allow_http, :timeout]
  @manifest_limit 1_048_576

  def url?(location), do: is_binary(location) and location =~ ~r/\A[a-zA-Z][a-zA-Z0-9+.-]*:\/\//

  def publish(%Run{} = run, opts) do
    with {:ok, opts} <- options(opts, [:destination, exclude: []] ++ @connection),
         :ok <- finished(run),
         {:ok, bucket, prefix} <- parse(opts[:destination]),
         {:ok, names} <- selected(run, opts[:exclude]),
         {:ok, s3} <- S3.new(bucket, opts),
         {:ok, files} <- describe(run, names),
         root = root(prefix, run.id),
         :ok <- write(s3, root, files, manifest(run, files)) do
      {:ok, location(bucket, prefix, run.id)}
    else
      {:error, %Error{} = error} -> {:error, %{error | run: run}}
    end
  end

  def open(url, opts) do
    with {:ok, opts} <-
           options(opts, [download: false, cache_dir: ".k6ex/remote"] ++ @connection),
         {:ok, bucket, path} <- parse(url),
         {:ok, prefix, id} <- run_path(path),
         {:ok, s3} <- S3.new(bucket, opts),
         root = root(prefix, id),
         {:ok, manifest} <- fetch_manifest(s3, root, id),
         directory = cache(opts[:cache_dir], s3, root, id),
         :ok <- make_directory(directory),
         vortex? = manifest["storage"]["id"] == "vortex",
         {small, samples} =
           Enum.split_with(manifest["publication"]["files"], &(elem(&1, 0) != "samples")),
         wanted = if(opts[:download] == true, do: small ++ samples, else: small),
         :ok <- download_all(s3, root, directory, wanted),
         # After its files, so that an interrupted copy does not look finished.
         :ok <- save(directory, manifest),
         {:ok, source} <- source(s3, root, samples, vortex? and opts[:download] != true) do
      state =
        cond do
          opts[:download] == true -> :local
          vortex? -> :remote
          # An earlier complete copy is as good as a new one.
          valid_copy?(directory, samples) -> :local
          true -> :not_downloaded
        end

      {:ok,
       %Run{
         path: directory,
         id: id,
         manifest: manifest,
         remote: %__MODULE__{
           location: location(bucket, prefix, id),
           samples: state,
           source: source
         }
       }}
    end
  end

  def list(url, opts) do
    with {:ok, opts} <- options(opts, [max_runs: 10_000] ++ @connection),
         {:ok, bucket, prefix} <- parse(url),
         {:ok, s3} <- S3.new(bucket, opts),
         {:ok, ids} <- run_ids(s3, prefix, opts[:max_runs]) do
      ids
      |> Task.async_stream(&{&1, fetch_manifest(s3, root(prefix, &1), &1)},
        max_concurrency: 8,
        ordered: false,
        timeout: :infinity
      )
      |> Enum.reduce_while({:ok, []}, fn {:ok, {id, result}}, {:ok, found} ->
        location = location(bucket, prefix, id)

        case result do
          {:ok, manifest} -> {:cont, {:ok, [{location, id, {:ok, manifest}} | found]}}
          # One bad run does not hide the others, but no answer is no list.
          {:error, %{kind: :remote_failure} = error} -> {:halt, {:error, error}}
          {:error, error} -> {:cont, {:ok, [{location, id, {:error, error.kind}} | found]}}
        end
      end)
    end
  end

  @doc "Deletes the local copy of a remote run, and nothing else."
  def forget(%Run{remote: %__MODULE__{}, path: path}) do
    case File.rm_rf(path) do
      {:ok, _} -> :ok
      {:error, reason, _} -> error(:storage_failure, "Could not delete the copy", [reason])
    end
  end

  def forget(_),
    do: error(:invalid_options, "Only the copy of a run from object storage can be forgotten")

  # Publishing

  defp write(s3, root, files, manifest) do
    case published(s3, root, manifest) do
      :published ->
        :ok

      :missing ->
        with :ok <- upload_all(s3, root, files), do: finish(s3, root, manifest)

      error ->
        error
    end
  end

  # Later changes would make the published copy wrong.
  defp finished(%Run{remote: %__MODULE__{}}),
    do: error(:invalid_options, "The run is already in object storage")

  defp finished(%Run{manifest: manifest}) do
    if manifest["data_state"] == "complete" and
         manifest["engine_status"] not in ["preparing", "running"],
       do: :ok,
       else:
         error(
           :invalid_options,
           "Only finished runs with complete samples can be published. This one is " <>
             "#{manifest["engine_status"]}, with #{manifest["data_state"]} samples"
         )
  end

  defp selected(run, exclude) do
    optional = @artifacts -- @required
    exclude = if is_list(exclude), do: Enum.map(exclude, &to_string/1), else: [nil]

    if exclude -- optional == [],
      do: {:ok, Enum.filter(@artifacts -- exclude, &run.manifest["artifacts"][&1])},
      else: error(:invalid_options, "exclude can contain #{Enum.join(optional, ", ")}")
  end

  defp describe(run, names) do
    Enum.reduce_while(names, {:ok, []}, fn name, {:ok, files} ->
      file = run.manifest["artifacts"][name]

      with {:ok, path} <- Manifest.artifact_path(run.path, file),
           {:ok, body} <- body(name, path),
           {:ok, %{bytes: bytes} = sums} <- sums(body),
           true <- bytes <= S3.max_object() || :too_large do
        {:cont, {:ok, files ++ [Map.merge(sums, %{name: name, file: file, body: body})]}}
      else
        {:unchecked, reason} ->
          message =
            "Could not check #{file} for values that setup returned. Publish without it, " <>
              "with exclude: [\"summary\"]"

          {:halt, error(:invalid_output, message, [reason])}

        :too_large ->
          {:halt, error(:remote_failure, "#{file} is larger than 5 GiB, the limit of one upload")}

        {:error, reason} ->
          {:halt, error(:storage_failure, "Could not read #{file} of the run", [reason])}
      end
    end)
  end

  # Runs of k6ex 0.2.0 and older kept what `setup` returned, which can be a token.
  defp body("summary", path) do
    case Manifest.public_summary(path) do
      :unchanged -> {:ok, {:file, path}}
      {:ok, summary} -> {:ok, summary}
      {:error, reason} -> {:unchecked, reason}
    end
  end

  defp body(_, path), do: {:ok, {:file, path}}

  defp sums(body) when is_binary(body),
    do: {:ok, sums(:crypto.hash(:sha256, body), :crypto.hash(:md5, body), byte_size(body))}

  defp sums({:file, path}) do
    start = {:crypto.hash_init(:sha256), :crypto.hash_init(:md5), 0}

    {sha256, md5, bytes} =
      path
      |> File.stream!(262_144)
      |> Enum.reduce(start, fn chunk, {sha256, md5, bytes} ->
        {:crypto.hash_update(sha256, chunk), :crypto.hash_update(md5, chunk),
         bytes + byte_size(chunk)}
      end)

    {:ok, sums(:crypto.hash_final(sha256), :crypto.hash_final(md5), bytes)}
  rescue
    error in File.Error -> {:error, error.reason}
  end

  defp sums(sha256, md5, bytes),
    do: %{sha256: Base.encode16(sha256, case: :lower), md5: Base.encode64(md5), bytes: bytes}

  # Depends only on the run, so publishing again gives the same bytes.
  defp manifest(run, files) do
    run.manifest
    |> Map.take(@manifest)
    |> Map.put("artifacts", Map.new(files, &{&1.name, &1.file}))
    |> Map.put("publication", %{
      "version" => 1,
      "files" =>
        Map.new(
          files,
          &{&1.name, %{"file" => &1.file, "bytes" => &1.bytes, "sha256" => &1.sha256}}
        )
    })
  end

  defp published(s3, root, manifest) do
    case fetch_manifest(s3, root, manifest["id"]) do
      {:ok, found} ->
        if same?(found, manifest), do: :published, else: conflict(root)

      {:error, %{kind: kind}} when kind in [:not_found, :incomplete_publication] ->
        :missing

      error ->
        error
    end
  end

  # Another selection of artifacts would leave objects that no manifest names.
  defp same?(a, b), do: a["publication"]["files"] == b["publication"]["files"]

  defp upload_all(s3, root, files) do
    Enum.reduce_while(files, :ok, fn file, :ok ->
      case upload(s3, root, file) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp upload(s3, root, file) do
    key = root <> file.file

    with :missing <- S3.head(s3, key),
         result when result in [:ok, :exists] <- S3.create(s3, key, file.body, file),
         {:ok, found} <- S3.head(s3, key) do
      check(found, file, root)
    else
      # An earlier attempt got this far.
      {:ok, found} -> check(found, file, root)
      :missing -> error(:remote_failure, "#{key} is missing after its upload")
      error -> error
    end
  end

  defp check(found, file, root) do
    if found.bytes == file.bytes and found.sha256 == file.sha256, do: :ok, else: conflict(root)
  end

  defp finish(s3, root, manifest) do
    body = JSON.encode!(manifest)
    {:ok, sums} = sums(body)

    with result when result in [:ok, :exists] <-
           S3.create(s3, root <> "manifest.json", body, sums),
         :published <- published(s3, root, manifest) do
      :ok
    else
      :missing -> error(:remote_failure, "The manifest is missing after its upload")
      error -> error
    end
  end

  defp conflict(root) do
    error(
      :remote_conflict,
      "#{root} already has other data for this run. Nothing was replaced. Publish to another " <>
        "destination, or delete these objects first"
    )
  end

  # Opening

  defp fetch_manifest(s3, root, id) do
    case S3.get(s3, root <> "manifest.json") do
      {:ok, body} when byte_size(body) <= @manifest_limit ->
        with {:ok, manifest} when is_map(manifest) <- JSON.decode(body),
             :ok <- Manifest.validate(manifest),
             true <- manifest["id"] == id and publication?(manifest) do
          {:ok, manifest}
        else
          {:error, :incompatible_schema} ->
            error(:incompatible_schema, "#{root} has an unsupported manifest")

          _ ->
            error(:invalid_output, "#{root} has an invalid manifest")
        end

      {:ok, _} ->
        error(:invalid_output, "#{root} has an invalid manifest")

      :missing ->
        missing(s3, root)

      error ->
        error
    end
  end

  # Tell a run that never was from one whose upload stopped.
  defp missing(s3, root) do
    case S3.head(s3, root <> "metrics.json") do
      {:ok, _} -> incomplete(root)
      :missing -> any_samples(s3, root)
      error -> error
    end
  end

  defp any_samples(s3, root) do
    ["samples.vortex", "samples.ndjson.gz", "samples.ndjson"]
    |> Enum.reduce_while(:missing, fn file, _ ->
      case S3.head(s3, root <> file) do
        :missing -> {:cont, :missing}
        found -> {:halt, found}
      end
    end)
    |> case do
      :missing -> error(:not_found, "No run at #{root}")
      {:ok, _} -> incomplete(root)
      error -> error
    end
  end

  defp incomplete(root) do
    error(
      :incomplete_publication,
      "The upload of #{root} was not finished. Publish the run again to complete it"
    )
  end

  # Names and sizes come from outside, so they must not lead out of the copy.
  defp publication?(%{
         "publication" => %{"version" => 1, "files" => files},
         "artifacts" => artifacts
       })
       when is_map(files) do
    @required -- Map.keys(files) == [] and Map.keys(files) -- @artifacts == [] and
      Map.keys(files) -- Map.keys(artifacts) == [] and
      Map.keys(artifacts) -- Map.keys(files) == [] and
      Enum.all?(files, fn {name, file} ->
        match?(
          %{"file" => f, "bytes" => b, "sha256" => s}
          when is_binary(f) and is_integer(b) and b >= 0 and is_binary(s),
          file
        ) and
          file["file"] == artifacts[name] and file["file"] =~ ~r/\A[a-z][a-z0-9_.]{0,63}\z/ and
          file["file"] != "manifest.json"
      end)
  end

  defp publication?(_), do: false

  defp download_all(s3, root, directory, files) do
    Enum.reduce_while(files, :ok, fn {_, file}, :ok ->
      case download(s3, root, directory, file) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp download(s3, root, directory, file) do
    path = Path.join(directory, file["file"])
    temporary = "#{path}.#{Base.url_encode64(:crypto.strong_rand_bytes(6))}.partial"

    if valid_file?(path, file) do
      :ok
    else
      try do
        with :ok <- S3.get(s3, root <> file["file"], into: temporary),
             true <- valid_file?(temporary, file) || :damaged,
             :ok <- File.chmod(temporary, 0o600),
             :ok <- File.rename(temporary, path) do
          :ok
        else
          :missing -> error(:invalid_output, "#{root}#{file["file"]} is missing")
          :damaged -> error(:invalid_output, "#{root}#{file["file"]} does not match its manifest")
          {:error, %Error{}} = error -> error
          {:error, reason} -> error(:storage_failure, "Could not write #{path}", [reason])
        end
      rescue
        error in File.Error -> error(:storage_failure, "Could not write #{path}", [error.reason])
      after
        File.rm(temporary)
      end
    end
  end

  defp valid_file?(path, file) do
    with {:ok, %{type: :regular, size: size}} <- File.lstat(path),
         true <- size == file["bytes"],
         {:ok, sums} <- sums({:file, path}),
         do: sums.sha256 == file["sha256"],
         else: (_ -> false)
  end

  defp valid_copy?(directory, files) do
    Enum.all?(files, fn {_, file} -> valid_file?(Path.join(directory, file["file"]), file) end)
  end

  defp save(directory, manifest) do
    with {:error, reason} <- Manifest.write_json(Path.join(directory, "manifest.json"), manifest),
         do: error(:storage_failure, "Could not write the manifest", [reason])
  end

  defp make_directory(directory) do
    with :ok <- File.mkdir_p(directory), :ok <- File.chmod(directory, 0o700) do
      :ok
    else
      {:error, reason} -> error(:storage_failure, "Could not create #{directory}", [reason])
    end
  end

  # What range reads need. The size tells a replaced object from the published one.
  defp source(_, _, _, false), do: {:ok, nil}

  defp source(s3, root, [{_, file}], true) do
    key = root <> file["file"]

    case S3.head(s3, key) do
      {:ok, found} ->
        if found.bytes == file["bytes"] and found.sha256 in [nil, file["sha256"]],
          do: K6Ex.Storage.Vortex.remote(s3, key),
          else: error(:invalid_output, "#{key} does not match its manifest")

      :missing ->
        error(:invalid_output, "#{key} is missing")

      error ->
        error
    end
  end

  defp run_ids(s3, prefix, max) when is_integer(max) and max > 0 do
    with {:error, :too_many} <- S3.directories(s3, runs(prefix), max),
         do: error(:invalid_options, "More than #{max} runs. Raise :max_runs, or use prefixes")
  end

  defp run_ids(_, _, _), do: error(:invalid_options, "max_runs must be a positive integer")

  # Locations

  defp parse("s3://" <> rest) do
    [bucket | path] = String.split(rest, "/")
    path = path |> Enum.reject(&(&1 == "")) |> Enum.join("/")

    if bucket =~ ~r/\A[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]\z/ and String.printable?(path) and
         not String.contains?(path, ["?", "#", "\\"]) and
         Enum.all?(String.split(path, "/"), &(&1 not in [".", ".."])),
       do: {:ok, bucket, path},
       else: bad_location()
  end

  defp parse(_), do: bad_location()

  defp bad_location do
    error(
      :invalid_options,
      "The location must be s3://BUCKET/PREFIX. For Cloudflare R2 also set :endpoint"
    )
  end

  # Accepts PREFIX/ID and PREFIX/runs/ID.
  defp run_path(path) do
    {parents, [id]} = path |> String.split("/") |> Enum.split(-1)
    parents = if List.last(parents) == "runs", do: Enum.drop(parents, -1), else: parents

    if id =~ ~r/\A[A-Za-z0-9_-]{1,128}\z/,
      do: {:ok, Enum.join(parents, "/"), id},
      else: error(:invalid_options, "The location must end with the ID of a run")
  end

  defp runs(""), do: "runs/"
  defp runs(prefix), do: prefix <> "/runs/"
  defp root(prefix, id), do: runs(prefix) <> id <> "/"

  defp location(bucket, prefix, id),
    do: "s3://#{bucket}/#{root(prefix, id)}" |> String.trim_trailing("/")

  defp cache(parent, s3, root, id) do
    place = :crypto.hash(:sha256, [s3.endpoint, 0, s3.bucket, 0, root])
    Path.join([Path.expand(parent), Base.url_encode64(binary_part(place, 0, 9)), id])
  end

  defp options(opts, known) do
    with true <- Keyword.keyword?(opts), {:ok, opts} <- Keyword.validate(opts, known) do
      {:ok, opts}
    else
      false -> error(:invalid_options, "Options must be a keyword list")
      # Names only, because a value may be a secret.
      {:error, names} -> error(:invalid_options, "Unknown options: #{Enum.join(names, ", ")}")
    end
  end

  defp error(kind, message, causes \\ []),
    do: {:error, %Error{kind: kind, message: message, causes: causes}}
end
