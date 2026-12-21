defmodule K6Ex.Limit do
  @moduledoc """
  Finds the highest load at which a workload still meets its goals.

      {:ok, limit} = K6Ex.Limit.find(MyApp.Checkout, base_url: "http://localhost:4000")
      IO.puts(K6Ex.Limit.text(limit))

  Runs the workload several times at a constant rate of iterations per second.
  The rate doubles until a run fails, and then closes in on the limit between the
  last good and the first bad rate. A run is good when

    * every threshold passes, so set the ones that matter, such as
      `threshold "http_req_duration", "p(95)<200"`
    * every check passes, unless the workload has a threshold on `checks`
    * k6 could start at least 99% of the iterations on time

  The load profile of the workload is replaced. Existing JavaScript files are not
  supported, because their profile cannot be replaced by a rate.

  k6 uses the same machine unless the application runs elsewhere, so the result
  says what this setup handles, not what production will.
  """

  alias K6Ex.{Error, Run, Summary}

  defstruct [:rate, :requests_per_second, :failed_rate, :reason, steps: []]

  @type step :: %{
          rate: pos_integer(),
          passed: boolean(),
          reason: String.t() | nil,
          requests_per_second: number() | nil,
          p95_ms: number() | nil,
          run: Run.t()
        }

  @type t :: %__MODULE__{
          rate: pos_integer() | nil,
          requests_per_second: number() | nil,
          failed_rate: pos_integer() | nil,
          reason: String.t() | nil,
          steps: [step()]
        }

  @defaults [
    start_rate: 10,
    max_rate: 10_000,
    step_duration: "10s",
    max_vus: 1_000,
    precision: 10
  ]

  @doc """
  Searches for the limit. Accepts the options of `K6Ex.run/2`, and:

    * `:start_rate` - iterations per second of the first run, 10 by default
    * `:max_rate` - where to stop when nothing fails, 10,000 by default
    * `:step_duration` - length of each run, `"10s"` by default
    * `:max_vus` - most virtual users per run, 1,000 by default. An iteration
      that sleeps needs more of them
    * `:precision` - stop when the good and bad rates are this many percent
      apart, 10 by default
    * `:on_step` - a function called with each finished step

  `rate` is `nil` when already the first run failed, and `failed_rate` is `nil`
  when nothing failed up to the maximum.
  """
  @spec find(K6Ex.Test.t() | module(), keyword()) :: {:ok, t()} | {:error, Error.t()}
  def find(workload, options \\ []) do
    if Keyword.keyword?(options) and length(Enum.uniq(Keyword.keys(options))) == length(options) do
      search(workload, options)
    else
      {:error, %Error{kind: :invalid_options, message: "Expected unique limit options"}}
    end
  end

  defp search(workload, options) do
    {search, options} = Keyword.split(options, [:on_step | Keyword.keys(@defaults)])
    search = @defaults |> Keyword.merge(search) |> Map.new()

    with :ok <- validate(search, options),
         {:ok, test} <- resolve(workload) do
      climb(test, search, options, search.start_rate, nil, [])
    end
  end

  defp resolve(%K6Ex.Test{} = test), do: {:ok, test}

  defp resolve(module) when is_atom(module) do
    with {:error, errors} <- K6Ex.Scenario.resolve(module),
         do: {:error, Error.specification(errors)}
  end

  defp resolve(_) do
    message = "expected a K6Ex.Test or a scenario module"
    {:error, %Error{kind: :invalid_specification, message: message}}
  end

  defp validate(search, options) do
    valid? =
      Enum.all?([:start_rate, :max_rate, :max_vus, :precision], fn key ->
        is_integer(search[key]) and search[key] > 0
      end) and search.start_rate <= search.max_rate and
        (is_nil(search[:on_step]) or is_function(search.on_step, 1)) and
        not Keyword.has_key?(options, :profile) and not Keyword.has_key?(options, :vus) and
        not Keyword.has_key?(options, :duration)

    if valid?,
      do: :ok,
      else: {:error, %Error{kind: :invalid_options, message: "Invalid limit options"}}
  end

  defp climb(test, search, options, rate, good, steps) do
    with {:ok, step} <- step(test, search, options, rate) do
      steps = [step | steps]

      cond do
        not step.passed -> narrow(test, search, options, good, step, steps)
        rate == search.max_rate -> {:ok, result(step, nil, steps)}
        true -> climb(test, search, options, min(rate * 2, search.max_rate), step, steps)
      end
    end
  end

  defp narrow(_, _, _, nil, bad, steps), do: {:ok, result(nil, bad, steps)}

  defp narrow(test, search, options, good, bad, steps) do
    gap = bad.rate - good.rate

    if gap <= 1 or gap / good.rate * 100 <= search.precision do
      {:ok, result(good, bad, steps)}
    else
      with {:ok, step} <- step(test, search, options, good.rate + div(gap, 2)) do
        {good, bad} = if step.passed, do: {step, bad}, else: {good, step}
        narrow(test, search, options, good, bad, [step | steps])
      end
    end
  end

  defp result(good, bad, steps) do
    %__MODULE__{
      rate: good && good.rate,
      requests_per_second: good && good.requests_per_second,
      failed_rate: bad && bad.rate,
      reason: bad && bad.reason,
      steps: Enum.reverse(steps)
    }
  end

  defp step(test, search, options, rate) do
    profile = [
      rate: rate,
      duration: search.step_duration,
      start_vus: min(rate, search.max_vus),
      max_vus: search.max_vus
    ]

    options = Keyword.put_new(options, :label, "#{test.name} at #{rate}/s")

    case test |> K6Ex.rate(profile) |> K6Ex.run(options) do
      {:ok, run} -> judge(test, search, rate, run)
      {:error, %Error{kind: :threshold_failed, run: run}} -> judge(test, search, rate, run)
      {:error, error} -> {:error, error}
    end
  end

  defp judge(test, search, rate, run) do
    with {:ok, summary} <- Summary.build(run) do
      reason = reason(test, search, summary)

      step = %{
        rate: rate,
        passed: is_nil(reason),
        reason: reason,
        requests_per_second: requests_per_second(rate, summary),
        p95_ms: summary["latency_ms"]["p95"],
        run: run
      }

      if search[:on_step], do: search.on_step.(step)
      {:ok, step}
    end
  end

  # The rate over the whole run would be too low, because k6 waits for the last
  # iterations to finish.
  defp requests_per_second(_, %{"iterations" => 0}), do: nil

  defp requests_per_second(rate, summary),
    do: rate * summary["requests"]["count"] / summary["iterations"]

  defp reason(test, search, summary) do
    dropped = summary["dropped_iterations"]
    scheduled = summary["iterations"] + dropped

    checks_have_threshold? =
      Enum.any?(test.thresholds, fn {metric, _} ->
        metric == "checks" or String.starts_with?(metric, "checks{")
      end)

    cond do
      summary["failed_thresholds"] not in [nil, []] ->
        Enum.map_join(summary["failed_thresholds"], ", ", &"#{&1["metric"]} #{&1["expression"]}")

      summary["threshold_verdict"] == "failed" ->
        "a threshold failed"

      reason = K6Ex.Verdict.checks(summary, checks_have_threshold?) ->
        reason

      scheduled == 0 ->
        "no measured iterations"

      dropped > scheduled * 0.01 ->
        "#{Summary.number(dropped)} of #{Summary.number(scheduled)} iterations could not start on time, " <>
          "with up to #{search.max_vus} virtual users"

      true ->
        nil
    end
  end

  @doc "Describes the result in a sentence."
  @spec text(t()) :: String.t()
  def text(%__MODULE__{rate: nil} = limit),
    do: "The first run failed at #{limit.failed_rate} iterations/s: #{limit.reason}"

  def text(%__MODULE__{} = limit) do
    requests =
      if limit.requests_per_second,
        do: " (#{Summary.number(limit.requests_per_second)} requests/s)",
        else: ""

    ending =
      if limit.failed_rate,
        do: ". It failed at #{limit.failed_rate}/s: #{limit.reason}",
        else: ", the most that was tried"

    "Handles about #{limit.rate} iterations/s#{requests}#{ending}"
  end
end
