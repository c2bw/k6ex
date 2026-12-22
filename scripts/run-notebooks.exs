# Runs all cells of the notebooks, without Livebook.
#
#     elixir scripts/run-notebooks.exs [--specs DIR] [NAME ...]
#
# Every notebook gets its own VM, because each installs its own dependencies. With
# --specs the Vega-Lite charts are written to DIR as JSON, to look at them elsewhere.
{opts, names} = OptionParser.parse!(System.argv(), strict: [specs: :string, one: :string])
root = Path.expand("../notebooks", __DIR__)

if notebook = opts[:one] do
  path = Path.join(root, notebook <> ".livemd")

  cells =
    ~r/^```elixir\n(.*?)^```/ms
    |> Regex.scan(File.read!(path), capture: :all_but_first)
    |> List.flatten()

  # Defines what the next cells need, such as structs, before they are compiled.
  Enum.reduce(Enum.with_index(cells, 1), {[], Code.env_for_eval(file: path)}, fn {cell, n},
                                                                                 {binding, env} ->
    {value, binding, env} =
      Code.eval_quoted_with_env(Code.string_to_quoted!(cell, file: path), binding, env)

    if opts[:specs] && is_struct(value, VegaLite) do
      spec = VegaLite |> apply(:to_spec, [value]) |> JSON.encode!()
      File.write!(Path.join(opts[:specs], "#{notebook}-#{n}.json"), spec)
    end

    {binding, env}
  end)

  IO.puts("#{notebook}: #{length(cells)} cells")
else
  if opts[:specs], do: File.mkdir_p!(opts[:specs])

  all =
    root |> Path.join("*.livemd") |> Path.wildcard() |> Enum.map(&Path.basename(&1, ".livemd"))

  if names -- all != [], do: raise("unknown notebooks: #{Enum.join(names -- all, ", ")}")
  extra = if opts[:specs], do: ["--specs", Path.expand(opts[:specs])], else: []

  failed =
    for name <- if(names == [], do: all, else: names) do
      {_, status} =
        System.cmd("elixir", [__ENV__.file, "--one", name] ++ extra,
          into: IO.stream(),
          stderr_to_stdout: true
        )

      if status != 0, do: name
    end
    |> Enum.reject(&is_nil/1)

  if failed != [] do
    IO.puts("Failed: #{Enum.join(failed, ", ")}")
    System.halt(1)
  end
end
