defmodule K6Ex.Retention do
  @moduledoc false
  alias K6Ex.{Manifest, Error, Run}

  # Only remove files owned by this runner. A script may write its own files.
  @temporary ~w(scenario.js execution.log raw.ndjson summary.json samples.ndjson.gz samples.vortex metrics.json)

  def finish({:ok, run}), do: clean(run, nil)
  def finish({:error, %Error{run: %Run{} = run} = error}), do: clean(run, error)
  def finish(result), do: result

  defp clean(run, error) do
    artifacts = Map.reject(run.manifest["artifacts"], fn {_, path} -> path in @temporary end)

    state =
      if run.manifest["data_state"] == "complete",
        do: "summary_only",
        else: run.manifest["data_state"]

    failed =
      Enum.reject(@temporary, &(File.rm(Path.join(run.path, &1)) in [:ok, {:error, :enoent}]))

    case Manifest.update(run, %{
           "artifacts" => artifacts,
           "data_state" => state,
           "storage" => %{"id" => "json", "version" => 2}
         }) do
      {:ok, next} when failed == [] ->
        if error, do: {:error, %{error | run: next}}, else: {:ok, next}

      _ ->
        {:error,
         %Error{
           kind: :storage_failure,
           run: run,
           message: "Minimal retention cleanup failed. Inspect the run directory.",
           causes: [failed, error]
         }}
    end
  end
end
