defmodule K6Ex.RecordedRun do
  @moduledoc false

  alias K6Ex.{Manifest, Results}

  @epoch 1_767_225_600_000_000_000

  @doc "Records a run from `{endpoint, durations, failures}` tuples without starting k6."
  def create(root, endpoints, attrs \\ %{}) do
    declarations =
      for {name, type, contains} <- [
            {"http_req_duration", "trend", "time"},
            {"http_req_failed", "rate", "default"},
            {"checks", "rate", "default"}
          ] do
        %{
          "type" => "Metric",
          "metric" => name,
          "data" => %{"type" => type, "contains" => contains}
        }
      end

    points =
      for {name, durations, failures} <- endpoints,
          {duration, index} <- Enum.with_index(durations),
          failed = if(index < failures, do: 1, else: 0),
          {metric, value, tags} <- [
            {"http_req_duration", duration, %{"name" => name}},
            {"http_req_failed", failed, %{"name" => name}},
            {"checks", 1 - failed, %{"check" => name <> " ok"}}
          ] do
        time = @epoch |> DateTime.from_unix!(:nanosecond) |> DateTime.to_iso8601()
        data = %{"value" => value, "time" => time, "tags" => tags}
        %{"type" => "Point", "metric" => metric, "data" => data}
      end

    source = Path.join(root, "source-#{System.unique_integer([:positive])}.ndjson")
    File.write!(source, Enum.map(declarations ++ points, &[JSON.encode!(&1), ?\n]))
    {:ok, run} = Results.import(source, results_dir: Path.join(root, "runs"))

    defaults = %{
      "engine_status" => "succeeded",
      "threshold_verdict" => "passed",
      "target_alias" => "local",
      "k6_version" => "1.6.1",
      "declared_workload" => %{"profile" => %{"vus" => 1, "duration" => "1s"}}
    }

    {:ok, run} = Manifest.update(run, Map.merge(defaults, attrs))
    run
  end
end
