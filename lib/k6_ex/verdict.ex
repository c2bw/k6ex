defmodule K6Ex.Verdict do
  @moduledoc false

  # Preserve the engine result separately from stricter ExUnit and CI decisions.
  def describe(summary) do
    checks = summary["checks"]

    %{
      "execution" => summary["engine_status"],
      "data" => summary["data_state"],
      "thresholds" => summary["threshold_verdict"],
      "checks" =>
        cond do
          checks["failed"] > 0 -> "failed"
          checks["passed"] > 0 -> "passed"
          true -> "unavailable"
        end,
      "status" => status(summary)
    }
  end

  @doc "Works for summaries and manifests."
  def status(m) do
    cond do
      m["engine_status"] in ["unknown", "preparing", "running"] -> "inconclusive"
      not successful?(m) -> "failed"
      m["data_state"] not in ["complete", "summary_only"] -> "inconclusive"
      true -> "passed"
    end
  end

  def successful?(m),
    do:
      m["engine_status"] == "succeeded" and m["threshold_verdict"] != "failed" and
        m["failed_thresholds"] in [nil, []]

  def checks(summary, allow_failed) do
    count = summary["checks"]["failed"]
    if count > 0 and not allow_failed, do: "#{count} checks failed"
  end

  def gate(incompatible, failures, insufficient) do
    cond do
      incompatible != [] -> {"incompatible", incompatible ++ failures}
      failures != [] -> {"failed", failures}
      insufficient != [] -> {"insufficient", insufficient}
      true -> {"passed", []}
    end
  end
end
