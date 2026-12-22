defmodule K6Ex.Analytics do
  @moduledoc """
  Queries over the samples of saved runs: aggregates, groups, time windows and histograms.

      {:ok, result} =
        run
        |> K6Ex.Analytics.metric("http_req_duration")
        |> K6Ex.Analytics.where(name: "checkout")
        |> K6Ex.Analytics.window("5s")
        |> K6Ex.Analytics.aggregate([:count, :mean, :p95])
        |> K6Ex.Analytics.collect()

      for row <- result["rows"], do: {row["window"]["elapsed_s"], row["values"]["p95"]}

  A query is plain data. Building one reads nothing and never fails. `collect/1`, `stream/1`,
  `histogram/2` and `compare/2` run it, and report mistakes in it. `explain/1` checks it and tells
  how it would run. JSON and Vortex runs give the same results, with sums and means equal to about
  nine digits.

  The [analytics guide](analytics.html) has the details of windows, groups, memory and speed.

  ## Aggregates

  | Aggregate | Metric types | Result |
  | --- | --- | --- |
  | `:count` | all | Number of samples |
  | `:samples_per_second` | all | Samples for each second of the row |
  | `:sum` | counter, trend | Sum of the values |
  | `:per_second` | counter | Sum of the increments for each second of the row |
  | `:rate` | rate | Share of samples that are not zero, 0 to 1 |
  | `:failure_rate` | rate | Share of failures: `:rate` of `http_req_failed`, and one minus it for others such as `checks` |
  | `:last` | gauge | Value with the latest timestamp, and the later one in the file for equal times |
  | `:min`, `:max`, `:mean` | trend, gauge | Of the values |
  | `:stddev`, `:stddev_pop` | trend, gauge | Standard deviation of a sample (n - 1) and of a population (n) |
  | `:median`, `:p50`, `:p90`, `:p95`, `:p99`, `{:percentile, 99.9}` | trend, gauge | Interpolated linearly, as in `K6Ex.Statistics` |

  Other combinations are an error, because the sum of a gauge or the mean of increments
  answers no question. Values are floats except for counts, and `nil` without samples. The mean of a
  gauge is the mean of its samples, not weighted by time.

  ## Options

  Set these with `options/2`:

    * `:quantile_mode` - `:auto` (default), `:exact`, `:approximate` or `:none`, see
      `K6Ex.Statistics`. The budget is shared by all rows of the result
    * `:max_exact_samples` (100,000), `:relative_accuracy` (0.01), `:max_sketch_bins` (2,000,000)
    * `:max_groups` - distinct groups (1,000)
    * `:max_rows` - windows times groups (100,000)
    * `:overflow` - what happens to samples of groups beyond `:max_groups`. `:error` (default)
      fails, and `:other` collects them in one row with `"overflow" => true`
    * `:strategy` - `:auto` (default), or force `:native`, `:columns` or `:rows`
    * `:timeout` - milliseconds for each native Vortex call (300,000)
  """

  alias K6Ex.{Compare, Error, Run}
  alias K6Ex.Analytics.{Execution, Plan}

  @enforce_keys [:run]
  defstruct [
    :run,
    :metric,
    :from,
    :until,
    :window,
    :origin,
    :limit,
    :histogram,
    fill: false,
    tags: %{},
    value: [],
    group_by: [],
    aggregates: [],
    options: []
  ]

  @opaque t :: %__MODULE__{}

  @type aggregate :: atom() | {:percentile, number()}
  @type time :: DateTime.t() | integer()

  @doc "Starts a query. The other functions do this themselves when given a run."
  @spec new(Run.t()) :: t()
  def new(%Run{} = run), do: %__MODULE__{run: run}

  @doc "Selects the metric by its k6 name."
  @spec metric(Run.t() | t(), String.t()) :: t()
  def metric(source, name), do: %{query(source) | metric: name}

  @doc """
  Keeps samples that have all of these tags, given as a keyword list or a map.

      where(query, name: "checkout", status: "200")

  Repeated calls add conditions, and replace the one for the same tag. Values are compared
  strictly. k6 writes its own tags as strings, so the status is `"200"`.
  """
  @spec where(Run.t() | t(), keyword() | map()) :: t()
  def where(source, tags) do
    query = query(source)

    tags =
      if Keyword.keyword?(tags) or is_map(tags) do
        Map.new(tags, fn {name, value} ->
          {if(is_atom(name), do: Atom.to_string(name), else: name), value}
        end)
      else
        %{invalid: tags}
      end

    %{query | tags: Map.merge(query.tags, tags)}
  end

  @doc """
  Keeps samples by their value. The operator is `:==`, `:!=`, `:<`, `:<=`, `:>` or `:>=`.

      where_value(query, :>, 500)
  """
  @spec where_value(Run.t() | t(), atom(), number()) :: t()
  def where_value(source, operator, number) do
    query = query(source)
    %{query | value: query.value ++ [{operator, number}]}
  end

  @doc """
  Keeps samples from `from` up to, but not at, `until`.

  Each is a `DateTime`, an integer of UTC epoch nanoseconds, or `nil` for no bound.
  """
  @spec between(Run.t() | t(), time() | nil, time() | nil) :: t()
  def between(source, from, until), do: %{query(source) | from: from, until: until}

  @doc """
  Splits the time into windows of a fixed length, such as `"100ms"`, `"5s"` or `"1m"`.

  A window includes its start and not its end. Windows line up with `:origin`, by default the first
  sample of the run in any metric, so the same window has the same place for every metric.

    * `:origin` - a `DateTime` or UTC epoch nanoseconds
    * `:fill` - also return windows without samples, for every group (`false`)

  A row has `"partial" => true` when the run or the time range covers only a part of its window.
  """
  @spec window(Run.t() | t(), String.t() | pos_integer(), keyword()) :: t()
  def window(source, duration, opts \\ []) do
    opts = Keyword.validate!(opts, [:origin, fill: false])
    %{query(source) | window: duration, origin: opts[:origin], fill: opts[:fill] == true}
  end

  @doc """
  Groups by one or more tags, given as strings or atoms. `:metric` groups by the metric name.

  Samples without the tag form a group whose `"group"` map lacks the name. A tag that is null has
  `nil` there. Rows are ordered by window and then by group.
  """
  @spec group_by(Run.t() | t(), String.t() | atom() | [String.t() | atom()]) :: t()
  def group_by(source, names), do: %{query(source) | group_by: List.wrap(names)}

  @doc "Adds aggregates to calculate for each row. See the list above."
  @spec aggregate(Run.t() | t(), aggregate() | [aggregate()]) :: t()
  def aggregate(source, aggregates) do
    query = query(source)
    %{query | aggregates: query.aggregates ++ List.wrap(aggregates)}
  end

  @doc """
  Returns at most this many rows, in their order. `"total_rows"` in the result counts all.

  This does not shorten the scan. Use `between/3` for that.
  """
  @spec limit(Run.t() | t(), pos_integer()) :: t()
  def limit(source, count), do: %{query(source) | limit: count}

  @doc "Sets execution options. See the list above."
  @spec options(Run.t() | t(), keyword()) :: t()
  def options(source, options) do
    query = query(source)
    %{query | options: Keyword.merge(query.options, options)}
  end

  @doc """
  Runs a query and returns a JSON-compatible result.

    * `"rows"` - each has `"values"`, and `"group"` and `"window"` when asked for. A window has
      `"start_ns"`, `"end_ns"`, `"elapsed_s"` since the origin, and `"partial"`
    * `"quantiles"` - how quantiles were calculated, as in `K6Ex.Statistics`
    * `"execution"` - the storage and the strategy that was used
    * `"unit"` - of the values: `"ms"`, `"bytes"` or `nil`

  Without a window or groups there is always one row. The query reads all matching
  samples in the calling process before this returns.
  """
  @spec collect(t()) :: {:ok, map()} | {:error, Error.t()}
  def collect(%__MODULE__{} = query) do
    with {:ok, plan} <- Plan.build(query),
         {:ok, result} <- Execution.collect(plan) do
      rows = if plan.limit, do: Enum.take(result.rows, plan.limit), else: result.rows

      {:ok,
       %{
         "kind" => "analysis",
         "schema_version" => 1,
         "run_id" => plan.run.id,
         "metric" => plan.query.metric,
         "type" => plan.type,
         "contains" => plan.contains,
         "unit" => unit(plan),
         "tags" => plan.query.tags,
         "from_ns" => plan.query.from_ns,
         "until_ns" => plan.query.until_ns,
         "window_ns" => plan.window,
         "origin_ns" => plan.origin,
         "group_by" => names(plan),
         "aggregates" => Enum.map(plan.aggregates, &elem(&1, 0)),
         "rows" => Enum.map(rows, &row(&1, plan)),
         "total_rows" => length(result.rows),
         "quantiles" => if(plan.mode != :none, do: result.quantiles),
         "execution" => %{
           "storage" => plan.run.manifest["storage"]["id"],
           "strategy" => Atom.to_string(result.strategy)
         }
       }}
    end
  end

  @doc """
  Streams the rows of a query. Raises `K6Ex.Error` for an invalid query, when enumeration starts,
  and `K6Ex.ReadError` for a damaged file.

  k6 does not write samples in the exact order of their timestamps. By default this
  therefore reads everything before the first row, which is always correct.

  With `max_lateness: "2s"` a query with windows gives out each window as soon as a sample is that
  much newer than its end. Taking a few rows then reads only the first part of the run. If a sample arrives for
  a window that was already given out, the stream raises an error of the kind `:late_sample`. It never
  changes or drops anything silently. Rows also have `"quantile_method"` then,
  because `:auto` can change between windows.
  """
  @spec stream(t(), keyword()) :: Enumerable.t()
  def stream(%__MODULE__{} = query, opts \\ []) do
    opts = Keyword.validate!(opts, [:max_lateness])

    # The outer stream delays all work until enumeration.
    rows =
      Stream.flat_map([query], fn query ->
        plan = unwrap(Plan.build(query, Keyword.reject(opts, fn {_, v} -> is_nil(v) end)))

        if plan.max_lateness do
          plan
          |> Execution.stream()
          |> Stream.map(fn {window, group, values, method} ->
            {window, group, values}
            |> row(plan)
            |> Map.put("quantile_method", if(plan.mode != :none, do: method))
          end)
        else
          unwrap(collect(query))["rows"]
        end
      end)

    if query.limit, do: Stream.take(rows, query.limit), else: rows
  end

  @doc """
  Runs a query and counts its values in buckets.

      histogram(query, boundaries: [10, 25, 50, 100, 250, 500, 1000])

  Every row has `"buckets"` in its values. A bucket has a `"lower"` bound that it includes, an `"upper"` bound
  that it does not include, and a `"count"`. The first has no lower bound and
  the last no upper bound, so every sample is counted once.

    * `:cumulative` - each count includes the buckets before it (`false`)
    * `:normalize` - adds the `"share"` of all samples, 0 to 1 (`false`)

  It works with windows, groups and further aggregates, and returns what `collect/1` does.
  """
  @spec histogram(Run.t() | t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def histogram(source, opts) do
    case Keyword.validate(opts, [:boundaries, cumulative: false, normalize: false]) do
      {:ok, opts} ->
        collect(%{query(source) | histogram: Map.new([boundaries: opts[:boundaries]] ++ opts)})

      {:error, unknown} ->
        Plan.invalid("Unknown histogram options: #{Enum.map_join(unknown, ", ", &inspect/1)}")
    end
  end

  @doc """
  Compares one aggregate of several runs over time.

      K6Ex.Analytics.compare([baseline, candidate],
        metric: "http_req_duration",
        window: "5s",
        aggregate: :p95
      )

    * `:metric`, `:window` and `:aggregate` are required
    * `:where` - tags, as in `where/2`
    * `:align` - `:relative` (default) lines runs up at their first samples, and `:absolute` by the
      clock, for runs at the same time
    * `:options` - as in `options/2`

  Every row has one entry in `"runs"` for each run, in the given order, with a `"value"`, a
  `"count"` and a `"state"`: `"observed"`, `"empty"` when the run has no samples in this window, or `"outside"`
  before its start or after its end. Only `"observed"` entries have a value,
  so zero always means a measured zero. `"partial"` marks windows that the run covers in part.

  `"differences"` lists for every run after the first how it differs from it, such as in its load
  profile or completeness. This does not judge the runs. Use `K6Ex.Compare` or `K6Ex.Report` for a
  regression gate. A metric with another type or unit is an error.
  """
  @spec compare([Run.t()], keyword()) :: {:ok, map()} | {:error, Error.t()}
  def compare([%Run{} | _] = runs, opts) do
    with {:ok, opts} <- comparison(runs, opts),
         {:ok, results} <- collect_all(runs, opts),
         :ok <- same_metric(results) do
      [first | _] = results
      [name] = first["aggregates"]
      entries = Enum.map(results, &entries/1)
      windows = entries |> Enum.flat_map(&Map.keys/1) |> Enum.uniq() |> Enum.sort()
      ranges = Enum.map(entries, &(&1 |> Map.keys() |> Enum.min_max(fn -> nil end)))

      rows =
        for window <- windows do
          cells =
            Enum.zip_with(entries, ranges, fn rows, range ->
              cell(rows[window], window, range, name)
            end)

          %{"elapsed_s" => window * first["window_ns"] / 1.0e9, "runs" => cells}
        end

      {:ok,
       %{
         "kind" => "series_comparison",
         "schema_version" => 1,
         "metric" => first["metric"],
         "unit" => first["unit"],
         "aggregate" => name,
         "align" => Atom.to_string(opts[:align]),
         "window_ns" => first["window_ns"],
         "runs" =>
           Enum.zip_with(runs, results, fn run, result ->
             %{
               "run_id" => run.id,
               "label" => run.manifest["label"],
               "origin_ns" => result["origin_ns"],
               "quantiles" => result["quantiles"]
             }
           end),
         "differences" =>
           for run <- tl(runs) do
             %{
               "run_id" => run.id,
               "differences" => Compare.run_differences(hd(runs).manifest, run.manifest)
             }
           end,
         "rows" => rows
       }}
    end
  end

  def compare(_, _), do: Plan.invalid("Give a list of runs to compare")

  @doc """
  Checks a query and describes how it would run, without reading samples.

  This is a plan and not a measurement. With `"quantile_plan"` of
  `"exact_until_limit"`, the number of matching samples decides during the run, and a `native`
  strategy then continues as `columns`. `"fallback"` names other reasons to change it.

    * `"strategy"` and `"reason"`
    * `"columns"` - of the result, and `"read_columns"` - also those for filters and keys
    * `"pushdown"` - conditions that storage applies before it creates Elixir terms, and
      `"residual"` - those that Elixir applies to every decoded sample
    * `"aggregation"` - `"vortex"` or `"elixir"`
  """
  @spec explain(t()) :: {:ok, map()} | {:error, Error.t()}
  def explain(%__MODULE__{} = query) do
    with {:ok, plan} <- Plan.build(query) do
      vortex? = plan.run.manifest["storage"]["id"] == "vortex"

      {push, residual} =
        if vortex?,
          do: K6Ex.Storage.Vortex.pushdown(plan.query),
          else: {%K6Ex.Query{}, plan.query}

      own_tags = plan |> Plan.tags() |> Enum.map(&"tag #{&1}")
      filters = conditions(plan.query)

      {:ok,
       %{
         "planned" => true,
         "storage" => plan.run.manifest["storage"]["id"],
         "strategy" => Atom.to_string(plan.strategy),
         "reason" => plan.reason,
         "columns" => names(plan) ++ Enum.map(plan.aggregates, &elem(&1, 0)),
         "read_columns" =>
           Enum.uniq(
             Enum.map(filters, &elem(&1, 0)) ++
               own_tags ++
               for(f <- Plan.fields(plan), f != :tags, do: Atom.to_string(f))
           ),
         "pushdown" => Enum.map(conditions(push), &elem(&1, 1)),
         "residual" => Enum.map(conditions(residual), &elem(&1, 1)),
         "aggregation" => if(plan.strategy == :native, do: "vortex", else: "elixir"),
         "quantile_mode" => Atom.to_string(plan.mode),
         "quantile_plan" => quantile_plan(plan),
         "fallback" => fallback(plan)
       }}
    end
  end

  @doc """
  Turns a result of `collect/1` or `histogram/2`, or rows of `stream/2`, into flat maps for tables and
  charts.

  Keys are `"elapsed_s"`, the names to group by and the aggregates. A group without the
  tag has `nil`. If a tag has the name of an aggregate, or is called `elapsed_s`, its key is
  `"tag:NAME"`.

      result |> K6Ex.Analytics.table() |> Explorer.DataFrame.new()
  """
  @spec table(map() | [map()]) :: [map()]
  def table(%{"rows" => rows, "group_by" => group_by}), do: flatten(rows, group_by)

  def table(rows) when is_list(rows) do
    flatten(rows, rows |> Enum.flat_map(&Map.keys(&1["group"] || %{})) |> Enum.uniq())
  end

  defp flatten(rows, group_by) do
    Enum.map(rows, fn row ->
      base = if row["window"], do: %{"elapsed_s" => row["window"]["elapsed_s"]}, else: %{}
      base = Map.merge(row["values"], base)

      Enum.reduce(group_by, base, fn name, flat ->
        key = if is_map_key(base, name), do: "tag:" <> name, else: name
        other = if row["overflow"], do: "(other)"
        Map.put(flat, key, other || row["group"][name])
      end)
    end)
  end

  defp query(%__MODULE__{} = query), do: query
  defp query(%Run{} = run), do: new(run)

  defp names(plan) do
    Enum.map(plan.group_by, fn
      :metric -> "metric"
      {:tag, name} -> name
    end)
  end

  defp row({window, group, values}, plan) do
    row = %{"values" => values}

    row =
      cond do
        plan.group_by == [] ->
          row

        group == :other ->
          Map.merge(row, %{"group" => %{}, "overflow" => true})

        true ->
          found =
            for {name, {:ok, value}} <- Enum.zip(names(plan), group), into: %{}, do: {name, value}

          Map.put(row, "group", found)
      end

    if window do
      {start, stop} = Plan.bounds(plan, window)

      Map.put(row, "window", %{
        "start_ns" => start,
        "end_ns" => stop,
        "elapsed_s" => (start - plan.origin) / 1.0e9,
        "partial" => Plan.partial?(plan, window)
      })
    else
      row
    end
  end

  defp unit(%{type: "rate"}), do: "ratio"
  defp unit(%{contains: "time"}), do: "ms"
  defp unit(%{contains: "data"}), do: "bytes"
  defp unit(_), do: nil

  defp unwrap({:ok, value}), do: value
  defp unwrap({:error, error}), do: raise(error)

  defp comparison(runs, opts) do
    with true <- Keyword.keyword?(opts),
         {:ok, opts} <-
           Keyword.validate(opts, [
             :metric,
             :window,
             :aggregate,
             where: [],
             align: :relative,
             options: []
           ]),
         true <- Enum.all?(runs, &is_struct(&1, Run)),
         true <- opts[:align] in [:relative, :absolute],
         false <- Enum.any?([opts[:metric], opts[:window], opts[:aggregate]], &is_nil/1),
         false <- is_list(opts[:aggregate]) do
      {:ok, opts}
    else
      _ ->
        Plan.invalid(
          "A comparison needs :metric, :window and one :aggregate, and accepts :where, " <>
            ":align (:relative or :absolute) and :options"
        )
    end
  end

  defp collect_all(runs, opts) do
    # Runs at the same time share the windows of the first.
    origin = if opts[:align] == :absolute, do: hd(runs).manifest["min_timestamp_ns"]

    Enum.reduce_while(runs, {:ok, []}, fn run, {:ok, results} ->
      result =
        run
        |> metric(opts[:metric])
        |> where(opts[:where])
        |> window(opts[:window], origin: origin, fill: true)
        |> aggregate(Enum.uniq([:count, opts[:aggregate]]))
        |> options(opts[:options])
        |> collect()

      case result do
        {:ok, result} ->
          wanted = List.last(result["aggregates"])
          {:cont, {:ok, results ++ [%{result | "aggregates" => [wanted]}]}}

        error ->
          {:halt, error}
      end
    end)
  end

  defp same_metric([first | rest]) do
    if Enum.all?(rest, &(&1["type"] == first["type"] and &1["contains"] == first["contains"])),
      do: :ok,
      else:
        {:error,
         %Error{
           kind: :unsupported_metric,
           message: "The metric has another type or unit in one of the runs"
         }}
  end

  # A whole number of windows since the origin.
  defp entries(result) do
    Map.new(result["rows"], fn row ->
      {div(row["window"]["start_ns"] - result["origin_ns"], result["window_ns"]), row}
    end)
  end

  defp cell(nil, window, {first, last}, _) when window >= first and window <= last,
    do: %{"state" => "empty", "value" => nil, "count" => 0}

  defp cell(nil, _, _, _), do: %{"state" => "outside", "value" => nil, "count" => 0}

  defp cell(row, _, _, name) do
    count = row["values"]["count"]

    %{
      "state" => if(count > 0, do: "observed", else: "empty"),
      "value" => if(count > 0, do: row["values"][name]),
      "count" => count,
      "partial" => row["window"]["partial"]
    }
  end

  # Pairs of the column and the condition.
  defp conditions(query) do
    if(query.metric, do: [{"metric", "metric == #{inspect(query.metric)}"}], else: []) ++
      if(query.from_ns, do: [{"timestamp_ns", "timestamp_ns >= #{query.from_ns}"}], else: []) ++
      if(query.until_ns, do: [{"timestamp_ns", "timestamp_ns < #{query.until_ns}"}], else: []) ++
      for({name, value} <- query.tags, do: {"tag #{name}", "tag #{name} == #{inspect(value)}"}) ++
      for {operator, n} <- query.value, do: {"value", "value #{operator} #{n}"}
  end

  defp quantile_plan(%{mode: :none}), do: "none"
  defp quantile_plan(%{mode: :approximate}), do: "ddsketch"
  defp quantile_plan(%{mode: :exact}), do: "exact"
  defp quantile_plan(%{mode: :auto}), do: "exact_until_limit"

  defp fallback(%{strategy: :rows}), do: []

  defp fallback(plan) do
    tags = Plan.tags(plan)

    if(plan.strategy == :native and plan.mode == :auto,
      do: ["columns, beyond #{plan.max_exact} matching samples"],
      else: []
    ) ++
      if(plan.strategy == :native, do: ["columns, when a native sum overflows"], else: []) ++
      if(tags != [],
        do: ["rows, when #{Enum.join(tags, " or ")} is null or not a string in some samples"],
        else: []
      )
  end
end
