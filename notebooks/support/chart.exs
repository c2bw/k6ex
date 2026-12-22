defmodule Chart do
  @moduledoc """
  Small Vega-Lite charts of rows from `K6Ex.Analytics.table/1`. Copy and change them.

  They draw one mark for each row, so aggregate before calling them. `:max_rows` guards the
  browser. Point at a mark to see its numbers.
  """

  # Distinct for readers with colour vision deficiencies, in this order. More series than this
  # need another chart, such as a ranking.
  @colors ~w(#257de0 #f47230 #00b894 #f2a600 #ee7fac #008a17 #6a4ce2 #ec4647)

  @doc "Lines over time. `:by` names the column that separates the lines."
  def line(rows, opts),
    do: over_time(rows, opts, type: :line, stroke_width: 2, color: hd(@colors), tooltip: true)

  @doc "Bars over time, for amounts such as dropped iterations."
  def columns(rows, opts),
    do: over_time(rows, opts, type: :bar, color: hd(@colors), tooltip: true)

  @doc "Horizontal bars, longest first."
  def ranking(rows, opts) do
    label = opts[:label] || "name"

    rows
    |> new(opts, height: length(Enum.uniq_by(rows, & &1[label])) * 28)
    |> VegaLite.mark(:bar, tooltip: true, corner_radius_end: 4, color: hd(@colors))
    |> VegaLite.encode_field(:y, label, type: :nominal, sort: "-x", title: nil)
    |> VegaLite.encode_field(:x, opts[:y], type: :quantitative, title: opts[:unit])
  end

  @doc """
  Bars side by side for each `:label`, coloured by `:by`. With `scale: :log` they are points,
  because the length of a bar means nothing without a zero.
  """
  def grouped(rows, opts) do
    graph = new(rows, opts, height: 240)

    graph =
      if opts[:scale] == :log,
        do: VegaLite.mark(graph, :point, tooltip: true, filled: true, size: 100, opacity: 1),
        else: VegaLite.mark(graph, :bar, tooltip: true, corner_radius_end: 4)

    graph
    |> VegaLite.encode_field(:x, opts[:label], type: :nominal, title: nil, axis: [label_angle: 0])
    |> VegaLite.encode_field(:x_offset, opts[:by],
      type: :nominal,
      scale: [domain: series(rows, opts[:by]), padding_inner: 0.08]
    )
    |> VegaLite.encode_field(:y, opts[:y],
      type: :quantitative,
      title: opts[:unit],
      scale: [type: opts[:scale] || :linear]
    )
    |> colors(rows, opts[:by])
  end

  @doc "Bars for the buckets of a histogram, evenly wide although the buckets are not."
  def histogram(buckets, opts) do
    rows =
      for {bucket, index} <- Enum.with_index(buckets) do
        label =
          case bucket do
            %{"lower" => nil, "upper" => upper} -> "< #{upper}"
            %{"lower" => lower, "upper" => nil} -> "≥ #{lower}"
            %{"lower" => lower, "upper" => upper} -> "#{lower}–#{upper}"
          end

        %{"bucket" => label, "index" => index, "count" => bucket["count"]}
      end

    rows
    |> new(opts, height: 220)
    |> VegaLite.mark(:bar, tooltip: true, corner_radius_end: 4, color: hd(@colors))
    |> VegaLite.encode_field(:x, "bucket",
      type: :nominal,
      sort: [field: "index"],
      title: opts[:unit],
      axis: [label_angle: 0]
    )
    |> VegaLite.encode_field(:y, "count", type: :quantitative, title: "samples")
  end

  @doc "Rows with one column for each number become rows with a `series` and a `value`."
  def long(rows, names) do
    for row <- rows, name <- names do
      row |> Map.drop(names) |> Map.merge(%{"series" => name, "value" => row[name]})
    end
  end

  defp over_time(rows, opts, mark) do
    {type, mark} = Keyword.pop!(mark, :type)

    rows
    |> new(opts, height: 220)
    |> VegaLite.mark(type, mark)
    |> VegaLite.encode_field(:x, "elapsed_s",
      type: :quantitative,
      title: "seconds since start",
      scale: [domain_min: 0]
    )
    |> VegaLite.encode_field(:y, opts[:y], type: :quantitative, title: opts[:unit])
    |> then(&if(opts[:by], do: colors(&1, rows, opts[:by]), else: &1))
  end

  # The order of first appearance keeps the colour of a series when others are filtered out later.
  defp colors(graph, rows, by) do
    domain = series(rows, by)

    if length(domain) > length(@colors),
      do: raise(ArgumentError, "#{length(domain)} series are too many for one chart")

    VegaLite.encode_field(graph, :color, by,
      type: :nominal,
      title: nil,
      scale: [domain: domain, range: Enum.take(@colors, length(domain))]
    )
  end

  defp series(rows, by), do: rows |> Enum.map(& &1[by]) |> Enum.uniq()

  defp new(rows, opts, defaults) do
    max = opts[:max_rows] || 5_000
    if length(rows) > max, do: raise(ArgumentError, "aggregate first: #{length(rows)} rows")

    VegaLite.new(width: 620, height: defaults[:height], title: opts[:title])
    |> VegaLite.data_from_values(rows)
  end
end
