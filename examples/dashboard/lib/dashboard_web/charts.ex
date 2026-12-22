defmodule DashboardWeb.Charts do
  @moduledoc """
  Charts as SVG, drawn on the server from aggregated rows.

  `app.js` adds a crosshair and a tooltip, also for the arrow keys. Every chart has its numbers in a
  table below it, and works without JavaScript.
  """
  use Phoenix.Component
  import DashboardWeb.Components, only: [method: 1]
  alias DashboardWeb.Format

  @width 640
  @height 220
  @left 56
  @right 12
  @top 10
  @bottom 28

  attr(:id, :string, required: true)
  attr(:title, :string, required: true)
  attr(:unit, :string, required: true)
  attr(:data, :any, required: true)

  def line_chart(assigns) do
    points = Enum.flat_map(assigns.data.series, & &1.points)
    {xs, ys} = {Enum.map(points, &elem(&1, 0)), for({_, y} when y != nil <- points, do: y)}

    if ys == [] do
      empty(assigns)
    else
      {x0, x1} = Enum.min_max(xs)
      x1 = if x1 == x0, do: x0 + 1, else: x1
      ticks = ticks(Enum.max(ys))
      top = List.last(ticks)
      x = &(@left + (&1 - x0) / (x1 - x0) * plot_width())
      y = &(@top + (1 - &1 / top) * plot_height())

      series =
        for {series, index} <- Enum.with_index(assigns.data.series, 1) do
          Map.merge(series, %{
            class: "s#{index}",
            path: path(series.points, x, y),
            dots: dots(series.points, x, y)
          })
        end

      columns = assigns.data.series |> hd() |> Map.fetch!(:points) |> Enum.map(&elem(&1, 0))

      table =
        Enum.zip(
          columns,
          Enum.zip_with(Enum.map(series, & &1.points), fn p -> Enum.map(p, &elem(&1, 1)) end)
        )

      assigns =
        assign(assigns,
          series: series,
          yticks: for(t <- ticks, do: {y.(t), Format.tick(t)}),
          xticks: for(t <- time_ticks(x0, x1), do: {x.(t), clock(t)}),
          table: table,
          hover:
            JSON.encode!(%{
              x: Enum.map(columns, &Float.round(x.(&1), 1)),
              labels: Enum.map(columns, &clock/1),
              rows:
                Enum.map(table, fn {_, values} -> Enum.map(values, &value(&1, assigns.unit)) end),
              names: Enum.map(series, & &1.name)
            })
        )

      ~H"""
      <figure class="chart">
        <figcaption>
          <h3>{@title} <small>{@unit}</small></h3>
          <.legend :if={length(@series) > 1} series={@series} />
        </figcaption>
        <div class="plot time" id={@id} phx-hook="Chart" data-hover={@hover} tabindex="0" role="group" aria-label={"#{@title}. Arrow keys read the values."}>
          <svg viewBox={"0 0 #{width()} #{height()}"} role="img" aria-label={"#{@title} over time, in #{@unit}"}>
            <.grid yticks={@yticks} />
            <text :for={{x, text} <- @xticks} x={x} y={height() - 8} class="tick" text-anchor="middle">{text}</text>
            <g :for={s <- @series} class={s.class}>
              <path d={s.path} class="line" />
              <circle :for={{x, y} <- s.dots} cx={x} cy={y} r="2.5" class="dot" />
            </g>
            <line class="cross" x1="0" x2="0" y1={top()} y2={height() - bottom()} />
          </svg>
          <div class="tip" role="status" hidden></div>
        </div>
        <p class="notes">
          <.method quantiles={@data.quantiles} />
          <span :if={@data.omitted > 0}>Without {@data.omitted} incomplete window at the end.</span>
        </p>
        <details>
          <summary>Table</summary>
          <div class="scroll">
            <table>
              <thead>
                <tr><th scope="col">Since start</th><th :for={s <- @series} scope="col" class="n">{s.name}</th></tr>
              </thead>
              <tbody>
                <tr :for={{x, values} <- @table}><td>{clock(x)}</td><td :for={v <- values} class="n">{value(v, @unit)}</td></tr>
              </tbody>
            </table>
          </div>
        </details>
      </figure>
      """
    end
  end

  attr(:id, :string, required: true)
  attr(:title, :string, required: true)
  attr(:data, :any, required: true, doc: "Named lists of `{label, percent, count}`")

  def distribution_chart(%{data: nil} = assigns), do: empty(assigns)

  def distribution_chart(assigns) do
    [first | _] = data = assigns.data
    labels = Enum.map(first.bars, &elem(&1, 0))
    ticks = data |> Enum.flat_map(& &1.bars) |> Enum.map(&elem(&1, 1)) |> Enum.max() |> ticks()
    top = List.last(ticks)
    slot = plot_width() / length(labels)
    # Two pixels of surface between neighbours.
    bar = (slot * 0.8 - 2 * (length(data) - 1)) / length(data)
    base = @top + plot_height()

    bars =
      for {series, s} <- Enum.with_index(data),
          {{label, percent, count}, i} <- Enum.with_index(series.bars) do
        height = percent / top * plot_height()

        %{
          class: "s#{s + 1}",
          path: bar(@left + slot * (i + 0.1) + s * (bar + 2), base, bar, height),
          text:
            "#{series.name}, #{label} ms: #{Format.number(percent)}% (#{Format.number(count)} requests)"
        }
      end

    assigns =
      assign(assigns,
        series: Enum.with_index(data, fn s, i -> Map.put(s, :class, "s#{i + 1}") end),
        bars: bars,
        yticks: for(t <- ticks, do: {base - t / top * plot_height(), Format.tick(t)}),
        xticks: Enum.with_index(labels, fn label, i -> {@left + slot * (i + 0.5), label} end),
        rows: Enum.zip(labels, Enum.zip_with(Enum.map(data, & &1.bars), & &1))
      )

    ~H"""
    <figure class="chart">
      <figcaption>
        <h3>{@title} <small>% of requests, by ms</small></h3>
        <.legend :if={length(@series) > 1} series={@series} />
      </figcaption>
      <div class="plot" id={@id}>
        <svg viewBox={"0 0 #{width()} #{height()}"} role="img" aria-label={@title}>
          <.grid yticks={@yticks} />
          <text :for={{x, text} <- @xticks} x={x} y={height() - 8} class="tick" text-anchor="middle">{text}</text>
          <path :for={b <- @bars} d={b.path} class={["bar", b.class]}><title>{b.text}</title></path>
        </svg>
      </div>
      <p class="notes">A range includes its lower bound. The ranges get wider to the right.</p>
      <details>
        <summary>Table</summary>
        <div class="scroll">
          <table>
            <thead>
              <tr><th scope="col">ms</th><th :for={s <- @series} scope="col" class="n">{s.name}</th></tr>
            </thead>
            <tbody>
              <tr :for={{label, bars} <- @rows}><td>{label}</td><td :for={{_, percent, count} <- bars} class="n">{Format.number(percent)}% ({Format.number(count)})</td></tr>
            </tbody>
          </table>
        </div>
      </details>
    </figure>
    """
  end

  defp empty(assigns) do
    ~H"""
    <figure class="chart">
      <figcaption><h3>{@title}</h3></figcaption>
      <p class="empty">No samples for this selection.</p>
    </figure>
    """
  end

  defp legend(assigns) do
    ~H"""
    <ul class="legend">
      <li :for={s <- @series}><span class={["key", s.class]}></span>{s.name}</li>
    </ul>
    """
  end

  defp grid(assigns) do
    ~H"""
    <g :for={{y, text} <- @yticks}>
      <line x1={left()} x2={width() - right()} y1={y} y2={y} class="grid" />
      <text x={left() - 8} y={y + 4} class="tick" text-anchor="end">{text}</text>
    </g>
    """
  end

  # A line ends where a window has no samples.
  defp path(points, x, y) do
    points
    |> Enum.chunk_by(fn {_, value} -> value == nil end)
    |> Enum.reject(fn [{_, value} | _] -> value == nil end)
    |> Enum.map_join(" ", fn run ->
      "M" <>
        Enum.map_join(run, "L", fn {a, b} ->
          "#{Float.round(x.(a), 1)} #{Float.round(y.(b), 1)}"
        end)
    end)
  end

  # Windows between two gaps would not be visible as a line.
  defp dots(points, x, y) do
    [nil | Enum.map(points, &elem(&1, 1))]
    |> Kernel.++([nil])
    |> Enum.chunk_every(3, 1, :discard)
    |> Enum.zip(points)
    |> Enum.flat_map(fn
      {[nil, value, nil], {a, _}} when value != nil -> [{x.(a), y.(value)}]
      _ -> []
    end)
  end

  # Round only at the end of the data.
  defp bar(x, base, width, height) do
    r = Enum.min([4, height, width / 2])
    top = base - height

    "M#{x} #{base}V#{top + r}Q#{x} #{top} #{x + r} #{top}H#{x + width - r}Q#{x + width} #{top} #{x + width} #{top + r}V#{base}Z"
  end

  defp ticks(max) when max <= 0, do: [0, 1]

  defp ticks(max) do
    rough = max / 4
    power = :math.pow(10, floor(:math.log10(rough)))
    step = Enum.find([1, 2, 2.5, 5, 10], &(&1 * power >= rough)) * power
    for n <- 0..ceil(max / step), do: n * step
  end

  defp time_ticks(from, to) do
    step =
      Enum.find(
        [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200, 14_400, 43_200],
        86_400,
        &((to - from) / &1 <= 8)
      )

    for n <- ceil(from / step)..floor(to / step)//1, do: n * step * 1.0
  end

  defp clock(seconds) do
    seconds = trunc(seconds)
    pad = &String.pad_leading(Integer.to_string(&1), 2, "0")
    {h, m, s} = {div(seconds, 3600), seconds |> div(60) |> rem(60), rem(seconds, 60)}
    if h > 0, do: "#{h}:#{pad.(m)}:#{pad.(s)}", else: "#{m}:#{pad.(s)}"
  end

  defp value(nil, _), do: "no samples"
  defp value(value, "ms"), do: Format.ms(value)
  defp value(value, "%"), do: "#{Format.number(value)}%"
  defp value(value, _), do: Format.number(value)

  defp plot_width, do: @width - @left - @right
  defp plot_height, do: @height - @top - @bottom
  defp width, do: @width
  defp height, do: @height
  defp left, do: @left
  defp right, do: @right
  defp top, do: @top
  defp bottom, do: @bottom
end
