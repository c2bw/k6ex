# Measures the error and the cost of approximate quantiles against exact ones.
alias K6Ex.Statistics.Accumulator

[size] =
  System.argv()
  |> Enum.map(&String.to_integer/1)
  |> then(&if(&1 == [], do: [1_000_000], else: &1))

fractions = [0.5, 0.95, 0.99, 0.999]

sources = [
  {"Uniform", fn -> :rand.uniform() * 1_000 end},
  {"Normal", fn -> abs(200 + 30 * :rand.normal()) end},
  {"Log-normal", fn -> :math.exp(4 + 0.8 * :rand.normal()) end},
  {"Heavy tail", fn -> :math.pow(1 - :rand.uniform(), -1 / 1.1) end},
  {"Rare spikes", fn -> if :rand.uniform() < 0.002, do: 30_000.0, else: 10 + :rand.uniform() end},
  {"Very small", fn -> :rand.uniform() * 1.0e-9 end}
]

IO.puts("| #{size} values | p50 | p95 | p99 | p99.9 | Bins | Sketch kB | ns per value |")
IO.puts("| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")

sources
|> Task.async_stream(
  fn {name, fun} ->
    :rand.seed(:exsss, {1, 2, 3})
    values = for _ <- 1..size, do: fun.()

    build =
      &Enum.reduce(values, Accumulator.new(mode: &1), fn v, acc -> Accumulator.add(acc, v) end)

    exact = build.(:exact)
    {us, sketch} = :timer.tc(fn -> build.(:approximate) end)

    errors =
      Enum.zip_with(
        Accumulator.quantiles(exact, fractions),
        Accumulator.quantiles(sketch, fractions),
        fn a, b ->
          "#{Float.round(abs(b - a) / a * 100, 3)}%"
        end
      )

    kb = :erts_debug.flat_size(sketch) * :erlang.system_info(:wordsize) / 1000
    [name] ++ errors ++ [Accumulator.size(sketch), Float.round(kb, 1), round(us * 1000 / size)]
  end,
  max_concurrency: 3,
  timeout: :infinity
)
|> Enum.each(fn {:ok, cells} -> IO.puts("| " <> Enum.join(cells, " | ") <> " |") end)
