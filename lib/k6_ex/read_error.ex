defmodule K6Ex.ReadError do
  @moduledoc "An error reading a k6 output artifact, with its source location when available."

  defexception [:source, :line, :field, :reason]

  @type t :: %__MODULE__{
          source: Path.t(),
          line: pos_integer() | nil,
          field: String.t() | nil,
          reason: term()
        }

  @impl true
  def message(%__MODULE__{} = error) do
    location = if error.line, do: "#{error.source}:#{error.line}", else: error.source
    field = if error.field, do: " (#{error.field})", else: ""
    "#{location}#{field}: #{describe(error.reason)}"
  end

  defp describe({:vortex, %{code: code}}), do: "Vortex read failed (#{code})"
  defp describe({:vortex, _}), do: "invalid or unreadable Vortex samples"
  defp describe(:artifact_unavailable), do: "sample artifact is unavailable"

  defp describe(:not_downloaded),
    do: "samples are JSON in object storage and need a download. Open the run with download: true"

  defp describe(:unsafe_artifact), do: "sample artifact path is invalid"

  defp describe(:empty_output), do: "missing k6 output (empty file)"
  defp describe(:invalid_json), do: "invalid JSON"
  defp describe(:expected_object), do: "expected a JSON object"
  defp describe(:expected_string), do: "expected a string"
  defp describe(:expected_number), do: "expected a finite number"
  defp describe(:expected_tags), do: "expected a JSON object or null"

  defp describe(:invalid_timestamp),
    do: "expected an RFC3339 timestamp with up to 9 fractional digits"

  defp describe(:timestamp_out_of_range),
    do: "timestamp is outside the signed 64-bit nanosecond range"

  defp describe(:conflicting_metric), do: "conflicting metric declaration"
  defp describe(:unsupported_record_type), do: "unsupported k6 record type"
  defp describe({:line_too_large, limit}), do: "record exceeds the #{limit}-byte limit"
  defp describe({:batch_too_large, limit}), do: "point exceeds the #{limit}-byte batch limit"
  defp describe({:too_many_metrics, limit}), do: "stream exceeds the #{limit}-metric limit"

  defp describe({:file, action, reason}) do
    "could not #{action} input (#{:file.format_error(reason)})"
  end

  defp describe(reason) when is_atom(reason),
    do: "could not read artifact (#{:file.format_error(reason)})"

  defp describe(_reason), do: "could not read artifact"
end
