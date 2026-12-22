defmodule K6Ex.Statistics.Pool do
  @moduledoc false
  # Accumulators by key that share one memory budget.
  #
  # `:auto` keeps exact values until all keys together hold `:max_exact`, and then moves every
  # value to a sketch. The first value beyond the budget is not lost and nothing counts twice.

  alias K6Ex.Statistics.{Accumulator, Sketch}

  @modes [:exact, :approximate, :auto, :none]
  # How often the size of all sketches is added up.
  @check_every 10_000

  defstruct mode: :exact,
            current: :exact,
            max_exact: 100_000,
            max_bins: 2_000_000,
            options: [],
            retained: 0,
            unchecked: 0,
            keys: %{}

  def modes, do: @modes

  @doc """
  Options: `:mode`, `:max_exact` values over all keys, `:max_bins` over all sketches,
  `:relative_accuracy` and `:moments`.
  """
  def new(opts \\ []) do
    mode = Keyword.get(opts, :mode, :exact)

    %__MODULE__{
      mode: mode,
      current: if(mode == :auto, do: :exact, else: mode),
      max_exact: Keyword.get(opts, :max_exact, 100_000),
      max_bins: Keyword.get(opts, :max_bins, 2_000_000),
      options: Keyword.take(opts, [:relative_accuracy, :moments])
    }
  end

  @doc "Adds a value, or tells which limit it would exceed."
  def add(%__MODULE__{current: :exact, retained: n, max_exact: n} = pool, key, value) do
    if pool.mode == :auto,
      do: pool |> approximate() |> add(key, value),
      else: {:limit, :max_exact_samples}
  end

  def add(%__MODULE__{} = pool, key, value) do
    acc =
      case pool.keys do
        %{^key => acc} -> acc
        _ -> Accumulator.new([mode: pool.current] ++ pool.options)
      end

    pool = %{pool | keys: Map.put(pool.keys, key, Accumulator.add(acc, value))}

    case pool.current do
      :exact -> {:ok, %{pool | retained: pool.retained + 1}}
      :approximate -> check(%{pool | unchecked: pool.unchecked + 1})
      :none -> {:ok, pool}
    end
  end

  def fetch(pool, key), do: Map.fetch(pool.keys, key)

  @doc "All values of all keys as one accumulator."
  def total(pool) do
    empty = Accumulator.new([mode: pool.current] ++ pool.options)
    pool.keys |> Map.values() |> Enum.reduce(empty, &Accumulator.merge(&2, &1))
  end

  @doc "How the quantiles were calculated, for reports."
  def describe(pool) do
    samples = pool.keys |> Map.values() |> Enum.sum_by(& &1.count)
    collapsed = Enum.any?(pool.keys, fn {_, acc} -> acc.sketch && acc.sketch.collapsed end)
    describe(pool.current, samples, pool.options[:relative_accuracy], collapsed)
  end

  def describe(:none, samples, _, _), do: %{"method" => "none", "samples" => samples}
  def describe(:exact, samples, _, _), do: %{"method" => "exact", "samples" => samples}

  def describe(:approximate, samples, accuracy, collapsed) do
    %{
      "method" => "approximate",
      "algorithm" => "ddsketch",
      "samples" => samples,
      "accuracy" => %{
        "relative_error" => accuracy || Sketch.default_accuracy(),
        "guaranteed" => not collapsed
      }
    }
  end

  @doc "Moves all exact values to sketches."
  def approximate(%__MODULE__{current: :exact} = pool) do
    keys = Map.new(pool.keys, fn {k, acc} -> {k, Accumulator.approximate(acc, pool.options)} end)
    %{pool | keys: keys, current: :approximate, retained: 0}
  end

  def approximate(pool), do: pool

  defp check(%{unchecked: n} = pool) when n < @check_every, do: {:ok, pool}

  defp check(pool) do
    bins = pool.keys |> Map.values() |> Enum.sum_by(&Accumulator.size/1)
    if bins > pool.max_bins, do: {:limit, :max_sketch_bins}, else: {:ok, %{pool | unchecked: 0}}
  end
end
