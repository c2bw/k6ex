defmodule K6Ex.GuidesTest do
  use ExUnit.Case, async: true

  alias K6Ex.Bench.Dataset
  alias K6Ex.Results

  # The examples of the guide are asserted by their own matches.
  @tag :tmp_dir
  test "examples of the analytics guide work on every storage", %{tmp_dir: dir} do
    blocks =
      ~r/```elixir\n(.*?)```/s
      |> Regex.scan(File.read!("guides/analytics.md"), capture: :all_but_first)
      |> List.flatten()

    assert length(blocks) >= 8
    path = Path.join(dir, "samples.ndjson")
    Dataset.write!(path, samples: 60_000, duration_s: 300)
    storages = if System.get_env("K6EX_SKIP_VORTEX") == "1", do: [:json], else: [:json, :vortex]

    for storage <- storages do
      {:ok, run} = Results.import(path, storage: storage, results_dir: dir)

      Enum.reduce(blocks, {[run: run, other_run: run], __ENV__}, fn code, {binding, env} ->
        {_, binding, env} = Code.eval_quoted_with_env(Code.string_to_quoted!(code), binding, env)
        {binding, env}
      end)
    end
  end
end
