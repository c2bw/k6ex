defmodule K6Ex.CSVTest do
  use ExUnit.Case, async: true

  alias K6Ex.CSV

  test "parses quotes, line endings, blank lines and empty fields" do
    text = "\uFEFFemail,note\r\na@b.c,\"x, \"\"y\"\"\nz\"\r\n\r\né,\n,last"

    assert CSV.parse!(text) == [
             %{"email" => "a@b.c", "note" => "x, \"y\"\nz"},
             %{"email" => "é", "note" => ""},
             %{"email" => "", "note" => "last"}
           ]

    assert CSV.parse!("a,b\n1,") == [%{"a" => "1", "b" => ""}]
    assert CSV.parse!("a\n") == []
  end

  test "rejects malformed input" do
    for text <- ["", "a,a\n1,2", "a,b\n1", "a\n\"open", "a\nx\"y", "a\n\"x\"y", <<255>>] do
      assert_raise ArgumentError, fn -> CSV.parse!(text) end
    end
  end
end
