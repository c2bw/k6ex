defmodule K6Ex.Error do
  @moduledoc """
  The error of every function in this library that can fail.

    * `kind` - what went wrong, for matching. See `t:kind/0`
    * `field` - offending option when identified, without its value
    * `message` - the same for people
    * `run` - the run, when a directory was created. Its samples and log are often
      still readable
    * `exit_status` - the exit code of k6, when it exited by itself
    * `causes` - details. For `:invalid_specification` these are maps with the `:path`
      of a field and a `:message`. DSL errors may include a `:source` with file and line

  Reading samples lazily can also raise `K6Ex.ReadError`.
  """

  defexception [:field, :kind, :message, :run, :exit_status, causes: []]

  @typedoc """
  New kinds can appear in any release, so match with a fallback.

    * `:invalid_specification` - the workload has mistakes
    * `:invalid_options` - an option is unknown or has a wrong value
    * `:missing_executable`, `:spawn_failure` - k6 was not found, or did not start or
      stop as it should
    * `:threshold_failed` - k6 finished, and a threshold was crossed
    * `:nonzero_exit` - k6 failed for another reason. See the log of the run
    * `:timeout`, `:cancelled` - the run was stopped by the `:timeout` option, or by
      `K6Ex.stop/1`
    * `:already_awaited` - an earlier `K6Ex.await/2` has returned the result
    * `:invalid_output` - samples are missing or damaged
    * `:storage_failure` - a file could not be written
    * `:incompatible_schema` - the run was saved in an unknown format
    * `:remote_failure` - object storage refused a request or did not answer
    * `:remote_conflict` - the destination has other data for the run
    * `:not_found`, `:incomplete_publication` - object storage has no such run, or only a
      part of it
    * `:late_sample` - a stream of windows needs a higher `:max_lateness`
    * `:missing_baseline` - no baseline has this name
    * `:unknown_metric`, `:unsupported_metric` - the run has no such metric, or one
      that cannot be analyzed
    * `:analysis_limit`, `:analysis_overflow` - too many samples or groups for the
      given limits, or numbers that are too large
  """
  @type kind :: atom()

  @type t :: %__MODULE__{
          field: atom() | nil,
          kind: kind(),
          message: String.t(),
          run: K6Ex.Run.t() | nil,
          exit_status: non_neg_integer() | nil,
          causes: [term()]
        }

  @doc false
  def specification(errors) do
    message =
      Enum.map_join(errors, "\n", fn %{path: path, message: message} = cause ->
        field = if path == [], do: "workload", else: Enum.map_join(path, ".", &to_string/1)

        location =
          case cause[:source] do
            %{file: file, line: line} -> "#{Path.relative_to_cwd(file)}:#{line}: "
            _ -> ""
          end

        K6Ex.CLI.terminal("#{location}#{field}: #{message}")
      end)

    %__MODULE__{kind: :invalid_specification, message: message, causes: errors}
  end
end
