defmodule Mix.Tasks.K6ex.Bench do
  @shortdoc "Compares the storage formats on a synthetic run"
  @moduledoc false
  use Mix.Task

  alias K6Ex.Bench.{Dataset, Report, Runner}

  @switches [
    samples: :integer,
    profile: :string,
    suite: :string,
    seed: :integer,
    endpoints: :integer,
    scenarios: :integer,
    duration: :integer,
    vus: :integer,
    cardinality: :integer,
    failure_rate: :float,
    latency: :string,
    timestamps: :string,
    order: :string,
    metadata: :boolean,
    format: :keep,
    case: :keep,
    repeat: :integer,
    warmup: :integer,
    import_repeat: :integer,
    cache: :string,
    output: :string,
    work_dir: :string,
    compare: :boolean
  ]

  # Sizes and repetitions. Large suites take hours and tens of gigabytes.
  @suites %{
    "smoke" => [{10_000, "http", [repeat: 1, warmup: 0, import_repeat: 1, parallel: 4]}],
    "quick" => [{100_000, "http", []}],
    "standard" =>
      for(profile <- ~w(http cardinality metrics phoenix), do: {1_000_000, profile, [repeat: 3]}),
    "full" =>
      for(
        size <- [1_000_000, 10_000_000, 100_000_000],
        profile <- ~w(http cardinality metrics phoenix),
        do: {size, profile, [repeat: 3, import_repeat: if(size > 1_000_000, do: 1, else: 3)]}
      )
  }

  @impl true
  def run(argv) do
    {opts, args} = OptionParser.parse!(argv, strict: @switches)
    Mix.Task.run("app.config")
    {:ok, _} = Application.ensure_all_started(:crypto)

    case {opts[:compare], args} do
      {true, [old, new]} -> Mix.shell().info(Report.compare(Report.read(old), Report.read(new)))
      {true, _} -> Mix.raise("Usage: mix k6ex.bench --compare OLD_RESULTS NEW_RESULTS")
      {_, []} -> Enum.each(plan(opts), &bench(&1, opts))
      _ -> Mix.raise("Unexpected arguments: #{Enum.join(args, " ")}")
    end
  end

  defp plan(opts) do
    case opts[:suite] do
      nil ->
        [{opts[:samples] || 100_000, opts[:profile] || "http", []}]

      name ->
        @suites[name] || Mix.raise("Suites are #{@suites |> Map.keys() |> Enum.join(", ")}")
    end
  end

  defp bench({samples, profile, defaults}, opts) do
    dataset =
      [samples: samples, profile: choice(:profile, profile)] ++
        for {key, value} <- opts,
            key in ~w(seed endpoints scenarios vus cardinality failure_rate metadata)a,
            do: {key, value}

    dataset = if opts[:duration], do: [{:duration_s, opts[:duration]} | dataset], else: dataset

    dataset =
      Enum.reduce(~w(latency timestamps order)a, dataset, fn key, acc ->
        if opts[key], do: [{key, choice(key, opts[key])} | acc], else: acc
      end)

    if opts[:cache] not in [nil, "warm", "cold"], do: Mix.raise("--cache is warm or cold")

    known = Enum.map(K6Ex.Bench.Cases.all(), &elem(&1, 0))
    cases = Keyword.get_values(opts, :case)
    formats = Keyword.get_values(opts, :format)

    if cases -- known != [], do: Mix.raise("Cases are #{Enum.join(known, ", ")}")
    if formats -- ~w(raw json vortex) != [], do: Mix.raise("Formats are raw, json and vortex")

    formats =
      cond do
        formats != [] -> formats
        K6Ex.Storage.Vortex.available?() -> ~w(raw json vortex)
        true -> ~w(raw json)
      end

    results =
      defaults
      |> Keyword.merge(Keyword.take(opts, ~w(repeat warmup import_repeat cache output work_dir)a))
      |> Keyword.merge(
        dataset: dataset,
        formats: formats,
        cases: if(cases != [], do: cases),
        log: fn line -> Mix.shell().info(line) end
      )
      |> Runner.run()

    Mix.shell().info("\n" <> Report.markdown(results))
    failed = for %{"status" => "failed"} = m <- results["measurements"], do: m["case"]
    if failed != [], do: Mix.raise("Failed cases: #{Enum.join(Enum.uniq(failed), ", ")}")
  end

  defp choice(key, name) do
    Dataset.choice!(key, name)
  rescue
    error in ArgumentError -> Mix.raise("--#{Exception.message(error)}")
  end
end
