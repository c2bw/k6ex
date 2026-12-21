defmodule K6Ex.Baseline do
  @moduledoc """
  Named copies of runs to compare later runs with.

  A baseline is an ordinary run directory with the samples, metric definitions
  and k6 summary, without logs or scripts. The default location is
  `.k6ex/baselines/NAME`. It can be cached between CI jobs.
  """

  alias K6Ex.{Error, Manifest, Results, Run}

  @default_dir ".k6ex/baselines"
  @kept ~w(metrics samples summary analysis application)

  @doc "Saves a complete, successful run as a baseline, replacing one with the same name."
  @spec save(Run.t(), String.t(), Path.t()) :: {:ok, Run.t()} | {:error, Error.t()}
  def save(%Run{} = run, name, dir \\ @default_dir) do
    with :ok <- check_name(name),
         :ok <- check_run(run) do
      suffix = Base.url_encode64(:crypto.strong_rand_bytes(6), padding: false)
      target = Path.expand(name, dir)
      staged = Path.expand(".#{name}.#{suffix}.new", dir)
      old = Path.expand(".#{name}.#{suffix}.old", dir)

      with :ok <- File.mkdir_p(Path.expand(dir)),
           :ok <- copy(run, staged, name),
           :ok <- swap(staged, target, old) do
        File.rm_rf(old)
        Results.open(target)
      else
        {:error, reason} ->
          File.rm_rf(staged)

          {:error,
           %Error{
             kind: :storage_failure,
             message: "Could not save the baseline",
             causes: [reason]
           }}
      end
    end
  end

  @doc "Opens a baseline by name."
  @spec open(String.t(), Path.t()) :: {:ok, Run.t()} | {:error, Error.t()}
  def open(name, dir \\ @default_dir) do
    with :ok <- check_name(name) do
      path = Path.expand(name, dir)

      if File.dir?(path),
        do: Results.open(path),
        else: {:error, %Error{kind: :missing_baseline, message: "No baseline named #{name}"}}
    end
  end

  defp check_name(name) do
    if is_binary(name) and Regex.match?(~r/\A[A-Za-z0-9_][A-Za-z0-9._-]{0,99}\z/, name),
      do: :ok,
      else: invalid("Baseline names use letters, digits, dots, dashes and underscores")
  end

  defp check_run(%Run{manifest: manifest}) do
    if manifest["data_state"] == "complete" and
         K6Ex.Verdict.successful?(manifest),
       do: :ok,
       else: invalid("Only a complete, successful run can become a baseline")
  end

  defp invalid(message), do: {:error, %Error{kind: :invalid_options, message: message}}

  defp copy(run, staged, name) do
    artifacts = Map.take(run.manifest["artifacts"], @kept)

    with :ok <- File.mkdir(staged),
         :ok <- File.chmod(staged, 0o700),
         :ok <- copy_artifacts(run, artifacts, staged) do
      manifest =
        run.manifest |> Map.put("artifacts", artifacts) |> Map.put("baseline_name", name)

      Manifest.write_json(Path.join(staged, "manifest.json"), manifest)
    end
  end

  defp copy_artifacts(run, artifacts, staged) do
    Enum.reduce_while(artifacts, :ok, fn {_, relative}, :ok ->
      with {:ok, source} <- Manifest.artifact_path(run.path, relative),
           :ok <- File.cp(source, Path.join(staged, relative)) do
        {:cont, :ok}
      else
        error -> {:halt, error}
      end
    end)
  end

  # Moves the old baseline aside first, and back again if the new one cannot take its place.
  defp swap(staged, target, old) do
    case File.rename(target, old) do
      :ok ->
        with {:error, reason} <- File.rename(staged, target) do
          File.rename(old, target)
          {:error, reason}
        end

      {:error, :enoent} ->
        File.rename(staged, target)

      error ->
        error
    end
  end
end
