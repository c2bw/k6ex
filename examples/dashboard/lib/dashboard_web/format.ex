defmodule DashboardWeb.Format do
  @moduledoc "Numbers and times for people."

  def ms(nil), do: "–"
  def ms(ms) when ms >= 10_000, do: "#{decimals(ms / 1000, 1)} s"
  def ms(ms) when ms >= 100, do: "#{number(round(ms))} ms"
  def ms(ms) when ms >= 10, do: "#{decimals(ms, 1)} ms"
  def ms(ms), do: "#{decimals(ms, 2)} ms"

  def number(nil), do: "–"

  def number(n) when is_integer(n) do
    n |> Integer.to_string() |> String.replace(~r/(?<=\d)(?=(\d{3})+$)/, ",")
  end

  def number(n) when abs(n) >= 1_000, do: number(round(n))
  def number(n) when abs(n) >= 100 or n == trunc(n), do: Integer.to_string(round(n))
  def number(n) when abs(n) >= 1, do: decimals(n, 1)
  def number(n), do: decimals(n, 2)

  def percent(nil), do: "–"
  def percent(share), do: "#{decimals(share * 100, 2)}%"

  def change(nil), do: "–"
  def change(percent) when percent < 0, do: "−#{decimals(-percent, 1)}%"
  def change(percent), do: "+#{decimals(percent, 1)}%"

  @doc "A number on an axis, without digits that say nothing."
  def tick(n) when n == trunc(n), do: number(trunc(n))
  def tick(n), do: n |> :erlang.float_to_binary([:compact, decimals: 6])

  def duration(nil), do: "–"
  def duration(ms) when ms < 60_000, do: "#{decimals(ms / 1000, 1)} s"

  def duration(ms) do
    seconds = div(ms, 1000)
    "#{div(seconds, 60)} min #{rem(seconds, 60)} s"
  end

  def window(seconds) when seconds < 60, do: "#{seconds} s"
  def window(seconds) when seconds < 3600, do: "#{div(seconds, 60)} min"
  def window(seconds), do: "#{div(seconds, 3600)} h"

  def bytes(n) when n < 1_000_000, do: "#{decimals(n / 1000, 0)} kB"
  def bytes(n), do: "#{decimals(n / 1.0e6, 1)} MB"

  def time(nil), do: "–"

  def time(text) do
    case DateTime.from_iso8601(text) do
      {:ok, time, _} -> Calendar.strftime(time, "%Y-%m-%d %H:%M UTC")
      _ -> "–"
    end
  end

  defp decimals(n, digits), do: :erlang.float_to_binary(n * 1.0, decimals: digits)
end
