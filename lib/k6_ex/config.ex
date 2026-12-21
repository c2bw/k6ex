defmodule K6Ex.Config do
  @moduledoc false
  alias K6Ex.Error

  @defaults ~w(base_url results_dir target_alias timeout grace_period k6_path max_log_bytes retention
               inherit_env)a
  @modes [:minimal, :standard, :debug]

  def results_dir, do: Application.get_env(:k6ex, :results_dir, ".k6ex/runs")

  def resolve(opts) do
    defaults = Keyword.take(Application.get_all_env(:k6ex), @defaults)

    with true <- unique?(opts),
         {:ok, profile} <- profile(opts[:profile]),
         merged =
           defaults |> Keyword.merge(profile) |> Keyword.merge(Keyword.delete(opts, :profile)),
         mode = Keyword.get(merged, :retention, :standard),
         retention when not is_nil(retention) <-
           Enum.find(@modes, &(mode in [&1, Atom.to_string(&1)])) do
      merged = Keyword.put(merged, :retention, retention)

      case retention do
        :minimal -> {:ok, Keyword.merge(merged, retain_script: false, retain_logs: false)}
        :standard -> {:ok, merged}
        :debug -> {:ok, Keyword.merge([retain_script: true, retain_logs: true], merged)}
      end
    else
      false -> invalid("expected unique runner options")
      nil -> invalid("retention must be minimal, standard or debug")
      error -> error
    end
  end

  defp profile(nil), do: {:ok, []}

  defp profile(name) do
    profiles = Application.get_env(:k6ex, :profiles, [])

    opts =
      if unique?(profiles),
        do:
          Enum.find_value(profiles, fn {key, v} ->
            if name in [key, Atom.to_string(key)], do: v
          end)

    if unique?(opts) and Enum.sort(Keyword.keys(opts)) == [:duration, :vus] and
         K6Ex.Validator.valid_vus?(opts[:vus]) and
         K6Ex.Validator.valid_constant_duration?(opts[:duration]) do
      {:ok, opts}
    else
      invalid("Expected a configured profile with vus and duration")
    end
  end

  defp unique?(opts),
    do: Keyword.keyword?(opts) and length(Enum.uniq(Keyword.keys(opts))) == length(opts)

  defp invalid(message), do: {:error, %Error{kind: :invalid_options, message: message}}
end
