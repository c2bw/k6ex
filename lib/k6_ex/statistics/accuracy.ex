defmodule K6Ex.Statistics.Accuracy do
  @moduledoc false
  # What approximate quantiles allow a comparison to conclude.

  @doc "The largest relative error of a described quantile, or `nil` when it is unknown."
  def error(%{"method" => "exact"}), do: 0

  def error(%{
        "method" => "approximate",
        "accuracy" => %{"guaranteed" => true, "relative_error" => error}
      })
      when is_number(error) and error > 0 and error < 1,
      do: error

  def error(_), do: nil

  @doc "The difference between two methods for a list of comparison differences, or `nil`."
  def difference(left, right, strict?) do
    {first, last} = {method(left), method(right)}

    cond do
      is_nil(left) or is_nil(right) ->
        nil

      is_nil(error(left)) or is_nil(error(right)) ->
        entry(first, last, "insufficient", true)

      first != last ->
        entry(first, last, "different", strict?)

      true ->
        nil
    end
  end

  defp entry(first, last, status, blocking) do
    %{
      "dimension" => "quantile_method",
      "baseline" => first,
      "candidate" => last,
      "status" => status,
      "blocks_policy" => blocking
    }
  end

  defp method(%{"method" => "approximate"} = q),
    do: "#{q["algorithm"]} #{q["accuracy"]["relative_error"]}"

  defp method(%{"method" => method}), do: method
  defp method(_), do: nil

  @doc """
  The smallest and largest changes, absolute and in percent, that two estimates allow.

  Exact values give the same number twice.
  """
  def changes(base, base_error, next, next_error) do
    pairs = for b <- range(base, base_error), n <- range(next, next_error), do: {b, n}
    absolute = Enum.map(pairs, fn {b, n} -> n - b end)
    percent = for {b, n} <- pairs, b != 0, do: (n - b) / abs(b) * 100
    {Enum.min_max(absolute), if(percent != [], do: Enum.min_max(percent))}
  end

  defp range(value, error) when error == 0, do: [value]
  defp range(value, error), do: [value / (1 + error), value / (1 - error)]
end
