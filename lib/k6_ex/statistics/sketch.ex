defmodule K6Ex.Statistics.Sketch do
  @moduledoc false
  # DDSketch (Masson, Rim and Lee, VLDB 2019). Values are counted in bins whose bounds grow by
  # a constant factor, so every estimate is within a fixed share of a value in the same bin.
  #
  # Counts are integers and a value always falls in the same bin. The result therefore does
  # not depend on the order of the values or on how partial sketches are merged.
  #
  # Each sign keeps the `max_bins` bins of the largest magnitudes. Smaller magnitudes share the
  # last of them, which sets `collapsed` and ends the guarantee. By default there are enough bins
  # for values that differ by a factor of 10^35, at any accuracy.

  @enforce_keys [:accuracy, :gamma, :log_gamma, :max_bins]
  defstruct [
    :accuracy,
    :gamma,
    :log_gamma,
    :max_bins,
    count: 0,
    zeros: 0,
    positive: {%{}, nil},
    negative: {%{}, nil},
    collapsed: false
  ]

  @default_accuracy 0.01
  # Bins for a factor of 10^35, times the accuracy.
  @default_range 41
  # The smallest normal double. Anything closer to zero counts as zero.
  @smallest 2.2250738585072014e-308
  # The largest argument that `:math.exp/1` accepts.
  @max_exponent 709.78

  def default_accuracy, do: @default_accuracy

  def new(opts \\ []) do
    accuracy = Keyword.get(opts, :relative_accuracy, @default_accuracy)
    gamma = (1 + accuracy) / (1 - accuracy)

    %__MODULE__{
      accuracy: accuracy,
      gamma: gamma,
      log_gamma: :math.log(gamma),
      max_bins: Keyword.get(opts, :max_bins, ceil(@default_range / accuracy))
    }
  end

  def add(sketch, value, times \\ 1)

  def add(%__MODULE__{} = sketch, value, times) when value >= @smallest do
    {bins, collapsed} = put(sketch.positive, key(sketch, value), times, sketch)
    %{sketch | positive: bins, count: sketch.count + times, collapsed: collapsed}
  end

  def add(%__MODULE__{} = sketch, value, times) when value <= -@smallest do
    {bins, collapsed} = put(sketch.negative, key(sketch, -value), times, sketch)
    %{sketch | negative: bins, count: sketch.count + times, collapsed: collapsed}
  end

  def add(%__MODULE__{} = sketch, value, times) when is_number(value),
    do: %{sketch | zeros: sketch.zeros + times, count: sketch.count + times}

  def merge(%__MODULE__{} = left, %__MODULE__{} = right) do
    if {left.accuracy, left.max_bins} != {right.accuracy, right.max_bins},
      do: raise(ArgumentError, "sketches with different settings cannot be merged")

    collapsed = left.collapsed or right.collapsed
    {positive, a} = join(left.positive, right.positive, %{left | collapsed: collapsed})
    {negative, b} = join(left.negative, right.negative, %{left | collapsed: collapsed})

    %{
      left
      | count: left.count + right.count,
        zeros: left.zeros + right.zeros,
        positive: positive,
        negative: negative,
        collapsed: a or b
    }
  end

  @doc "Number of bins in memory."
  def size(%__MODULE__{positive: {a, _}, negative: {b, _}}), do: map_size(a) + map_size(b)

  @doc """
  Estimates quantiles by the same rank as the exact calculation.

  Both neighbors of the rank are estimates within the relative accuracy, and so is the line
  between them when they have the same sign.
  """
  def quantiles(%__MODULE__{count: 0}, fractions), do: Enum.map(fractions, fn _ -> nil end)

  def quantiles(%__MODULE__{} = sketch, fractions) do
    bins = ordered(sketch)

    Enum.map(fractions, fn fraction ->
      rank = (sketch.count - 1) * fraction
      lower = floor(rank)
      first = at(bins, lower)
      last = if ceil(rank) == lower, do: first, else: at(bins, ceil(rank))
      if first == last, do: first, else: first + (last - first) * (rank - lower)
    end)
  end

  defp key(sketch, value), do: ceil(:math.log(value) / sketch.log_gamma)

  defp put({bins, nil}, key, times, sketch),
    do: {{Map.put(bins, key, times), key}, sketch.collapsed}

  defp put({bins, highest}, key, times, sketch) when key <= highest do
    lowest = highest - sketch.max_bins + 1

    if key < lowest,
      do: {{increase(bins, lowest, times), highest}, true},
      else: {{increase(bins, key, times), highest}, sketch.collapsed}
  end

  # A new highest bin can push the smallest ones out.
  defp put({bins, highest}, key, times, sketch) do
    lowest = key - sketch.max_bins + 1
    bins = Map.put(bins, key, times)

    if highest - sketch.max_bins + 1 < lowest and map_size(bins) > 1 do
      {kept, moved} = Enum.split_with(bins, fn {k, _} -> k >= lowest end)

      if moved == [] do
        {{bins, key}, sketch.collapsed}
      else
        {{increase(Map.new(kept), lowest, Enum.sum_by(moved, &elem(&1, 1))), key}, true}
      end
    else
      {{bins, key}, sketch.collapsed}
    end
  end

  defp increase(bins, key, times) do
    case bins do
      %{^key => count} -> %{bins | key => count + times}
      _ -> Map.put(bins, key, times)
    end
  end

  defp join(left, {bins, _}, sketch) do
    Enum.reduce(bins, {left, sketch.collapsed}, fn {key, times}, {into, collapsed} ->
      put(into, key, times, %{sketch | collapsed: collapsed})
    end)
  end

  # From the smallest value to the largest.
  defp ordered(%{positive: {positive, _}, negative: {negative, _}} = sketch) do
    below = for {key, n} <- Enum.sort(negative, :desc), do: {-estimate(sketch, key), n}
    above = for {key, n} <- Enum.sort(positive), do: {estimate(sketch, key), n}
    below ++ if(sketch.zeros > 0, do: [{0.0, sketch.zeros}], else: []) ++ above
  end

  defp estimate(sketch, key) do
    exponent = key * sketch.log_gamma + :math.log(2 / (1 + sketch.gamma))
    :math.exp(min(exponent, @max_exponent))
  end

  defp at([{value, count} | _], rank) when rank < count, do: value
  defp at([{value, _}], _rank), do: value
  defp at([{_, count} | rest], rank), do: at(rest, rank - count)
end
