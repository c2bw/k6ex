defmodule K6Ex.CSV do
  @moduledoc """
  Reads test data for `K6Ex.data/4` from comma separated files.

  The first line holds the field names and every value stays a string. Quoted
  fields may contain commas, line breaks and doubled quotes.
  """

  @doc "Reads a CSV file into a list of maps. Raises on malformed input."
  @spec read!(Path.t()) :: [map()]
  def read!(path), do: path |> File.read!() |> parse!()

  @doc "Parses CSV text into a list of maps. Raises on malformed input."
  @spec parse!(String.t()) :: [map()]
  def parse!(text) do
    unless String.valid?(text), do: raise(ArgumentError, "CSV must be UTF-8 text")

    case text |> String.trim_leading("\uFEFF") |> field([], []) do
      [] ->
        raise ArgumentError, "CSV has no header line"

      [header | rows] ->
        if Enum.uniq(header) != header,
          do: raise(ArgumentError, "CSV header has duplicate names")

        rows
        |> Enum.with_index(2)
        |> Enum.map(fn {row, number} ->
          if length(row) != length(header),
            do: raise(ArgumentError, "CSV record #{number} does not match the header")

          header |> Enum.zip(row) |> Map.new()
        end)
    end
  end

  defp field("", [], rows), do: Enum.reverse(rows)
  defp field(<<?", rest::binary>>, row, rows), do: quoted(rest, [], row, rows)
  defp field(text, row, rows), do: plain(text, [], row, rows)

  defp plain(<<?", _::binary>>, _, _, _), do: raise(ArgumentError, "CSV has a misplaced quote")

  defp plain(text, value, row, rows) do
    if separator?(text),
      do: next(text, value, row, rows),
      else: take(text, value, row, rows)
  end

  defp take(<<char::utf8, rest::binary>>, value, row, rows),
    do: plain(rest, [value, <<char::utf8>>], row, rows)

  defp quoted("", _, _, _), do: raise(ArgumentError, "CSV has an unclosed quote")

  defp quoted(<<?", ?", rest::binary>>, value, row, rows),
    do: quoted(rest, [value, ?"], row, rows)

  defp quoted(<<?", rest::binary>>, value, row, rows) do
    if separator?(rest),
      do: next(rest, value, row, rows),
      else: raise(ArgumentError, "CSV has text after a closing quote")
  end

  defp quoted(<<char::utf8, rest::binary>>, value, row, rows),
    do: quoted(rest, [value, <<char::utf8>>], row, rows)

  defp separator?(""), do: true
  defp separator?(<<char, _::binary>>) when char in [?,, ?\n], do: true
  defp separator?(<<"\r\n", _::binary>>), do: true
  defp separator?(_), do: false

  defp next(<<?,, rest::binary>>, value, row, rows) do
    row = [IO.iodata_to_binary(value) | row]
    # A trailing comma at the end of the input still opens an empty last field.
    if rest == "", do: finish("", ["" | row], rows), else: field(rest, row, rows)
  end

  defp next(<<"\r\n", rest::binary>>, value, row, rows),
    do: finish(rest, [IO.iodata_to_binary(value) | row], rows)

  defp next(<<?\n, rest::binary>>, value, row, rows),
    do: finish(rest, [IO.iodata_to_binary(value) | row], rows)

  defp next("", value, row, rows), do: finish("", [IO.iodata_to_binary(value) | row], rows)

  # Skips blank lines.
  defp finish(rest, [""], rows), do: field(rest, [], rows)
  defp finish(rest, row, rows), do: field(rest, [], [Enum.reverse(row) | rows])
end
