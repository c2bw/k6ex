defmodule K6Ex.Statistics.Accumulator do
  @moduledoc false
  # Count, extremes, mean and distribution of a stream of numbers.
  #
  #   * `:exact` keeps every value. Its caller limits how many, see `K6Ex.Statistics.Pool`
  #   * `:approximate` keeps a sketch of bounded size
  #   * `:none` keeps no distribution

  alias K6Ex.Statistics.Sketch

  defstruct mode: :exact,
            count: 0,
            min: nil,
            max: nil,
            mean: nil,
            moments?: false,
            sum: {0.0, 0.0},
            m2: 0.0,
            values: [],
            sketch: nil

  @doc """
  Options: `:mode`, the options of `K6Ex.Statistics.Sketch.new/1`, and `:moments` to keep the sum
  and variance too. Those can overflow for values that the rest can handle.
  """
  def new(opts \\ []) do
    mode = Keyword.get(opts, :mode, :exact)

    %__MODULE__{
      mode: mode,
      moments?: Keyword.get(opts, :moments, false),
      sketch: if(mode == :approximate, do: Sketch.new(opts))
    }
  end

  def add(%__MODULE__{count: 0} = acc, value) when is_number(value) do
    keep(%{acc | count: 1, min: value, max: value, mean: value, sum: total(acc, value)}, value)
  end

  def add(%__MODULE__{} = acc, value) when is_number(value) do
    count = acc.count + 1
    mean = running_mean(acc.mean, value, count)
    acc = if acc.moments?, do: moments(acc, mean, value), else: acc

    keep(
      %{acc | count: count, min: min(acc.min, value), max: max(acc.max, value), mean: mean},
      value
    )
  end

  def add(%__MODULE__{}, value),
    do: raise(ArgumentError, "expected a number, got: #{inspect(value)}")

  def merge(%__MODULE__{count: 0}, right), do: right
  def merge(left, %__MODULE__{count: 0}), do: left

  def merge(%__MODULE__{} = left, %__MODULE__{} = right) do
    {left, right} = same_mode(left, right)
    count = left.count + right.count
    delta = right.mean - left.mean
    share = right.count / count

    merged = %{
      left
      | count: count,
        min: min(left.min, right.min),
        max: max(left.max, right.max),
        mean: left.mean * (1 - share) + right.mean * share,
        values: right.values ++ left.values,
        sketch: left.sketch && Sketch.merge(left.sketch, right.sketch)
    }

    if left.moments? and right.moments? do
      {sum, lost} = right.sum

      %{
        merged
        | m2: left.m2 + right.m2 + delta * delta * left.count * share,
          sum: left.sum |> compensate(sum) |> compensate(lost)
      }
    else
      %{merged | moments?: false}
    end
  end

  @doc "Moves the values of an exact accumulator to a sketch."
  def approximate(acc, opts \\ [])

  def approximate(%__MODULE__{mode: :exact} = acc, opts) do
    sketch = Enum.reduce(acc.values, Sketch.new(opts), &Sketch.add(&2, &1))
    %{acc | mode: :approximate, values: [], sketch: sketch}
  end

  def approximate(acc, _opts), do: acc

  def count(acc), do: acc.count
  def min(acc), do: acc.min
  def max(acc), do: acc.max
  def mean(acc), do: acc.mean

  def sum(%{moments?: true, sum: {sum, lost}}), do: sum + lost

  @doc "Standard deviation of a sample (n - 1), or `nil` for fewer than two values."
  def stddev(%{moments?: true, count: count, m2: m2}) when count > 1,
    do: :math.sqrt(m2 / (count - 1))

  def stddev(%{moments?: true}), do: nil

  @doc "Standard deviation of these values as the whole population (n)."
  def stddev_pop(%{moments?: true, count: 0}), do: nil
  def stddev_pop(%{moments?: true, count: count, m2: m2}), do: :math.sqrt(m2 / count)

  def quantile(acc, fraction), do: acc |> quantiles([fraction]) |> hd()

  @doc "Quantiles, interpolated linearly at rank `(count - 1) * fraction`, or `nil` values."
  def quantiles(%{count: 0}, fractions), do: Enum.map(fractions, fn _ -> nil end)
  def quantiles(%{mode: :none}, fractions), do: Enum.map(fractions, fn _ -> nil end)

  def quantiles(%{mode: :exact} = acc, fractions) do
    sorted = acc.values |> Enum.sort() |> List.to_tuple()
    Enum.map(fractions, &K6Ex.Statistics.quantile(sorted, acc.count, &1))
  end

  # The extremes are known, and an estimate beyond them would be further off.
  def quantiles(%{mode: :approximate} = acc, fractions) do
    acc.sketch
    |> Sketch.quantiles(fractions)
    |> Enum.zip_with(fractions, fn
      _, fraction when fraction == 0 -> acc.min
      _, fraction when fraction == 1 -> acc.max
      value, _ -> value |> Kernel.max(acc.min) |> Kernel.min(acc.max)
    end)
  end

  def size(%{sketch: nil, values: values}), do: length(values)
  def size(%{sketch: sketch}), do: Sketch.size(sketch)

  defp keep(%{mode: :exact} = acc, value), do: %{acc | values: [value | acc.values]}

  defp keep(%{mode: :approximate} = acc, value),
    do: %{acc | sketch: Sketch.add(acc.sketch, value)}

  defp keep(acc, _value), do: acc

  # Welford's method. `mean` is the new mean.
  defp moments(acc, mean, value) do
    %{
      acc
      | m2: acc.m2 + (value - acc.mean) * (value - mean),
        sum: compensate(acc.sum, value)
    }
  end

  defp total(%{moments?: true}, value), do: {value * 1.0, 0.0}
  defp total(acc, _value), do: acc.sum

  # Neumaier's summation keeps the digits that a plain sum of many values loses.
  defp compensate({sum, lost}, value) do
    next = sum + value

    lost =
      if abs(sum) >= abs(value),
        do: lost + (sum - next + value),
        else: lost + (value - next + sum)

    {next, lost}
  end

  # The form of the update avoids overflow for values of the same and of different sign.
  defp running_mean(mean, value, count)
       when (mean >= 0 and value >= 0) or (mean <= 0 and value <= 0),
       do: mean + (value - mean) / count

  defp running_mean(mean, value, count), do: mean * ((count - 1) / count) + value / count

  defp same_mode(%{mode: mode} = left, %{mode: mode} = right), do: {left, right}

  defp same_mode(%{mode: :none} = left, right),
    do: {left, %{right | mode: :none, values: [], sketch: nil}}

  defp same_mode(left, %{mode: :none} = right),
    do: {%{left | mode: :none, values: [], sketch: nil}, right}

  defp same_mode(%{mode: :exact} = left, right), do: {approximate(left, options(right)), right}
  defp same_mode(left, right), do: {left, approximate(right, options(left))}

  defp options(%{sketch: sketch}),
    do: [relative_accuracy: sketch.accuracy, max_bins: sketch.max_bins]
end
