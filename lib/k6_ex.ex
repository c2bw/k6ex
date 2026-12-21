defmodule K6Ex do
  @moduledoc """
  Writes k6 load tests in Elixir, runs them and keeps their results.

      iex> test = K6Ex.new("local") |> K6Ex.constant(vus: 1, duration: "1s") |> K6Ex.get("/")
      iex> :ok = K6Ex.validate(test)
      iex> {:ok, js} = K6Ex.compile(test)
      iex> String.contains?(js, "http.get")
      true

  The functions that take a `K6Ex.Test` first build a workload. `K6Ex.DSL` is a
  shorter way to write the same. `run/2` runs a workload or an existing script and
  returns a `K6Ex.Run`, to read with `K6Ex.Summary` and `K6Ex.Results`. `start/2`
  does the same without blocking, for `stop/1` and `await/2`.

  Functions that can fail return `{:error, %K6Ex.Error{}}`.
  """

  alias K6Ex.{Error, Handle, Run, Runner, Scenario, Test, Validator}
  alias K6Ex.Compiler.JS

  @typedoc "A test, or a module that implements `K6Ex.Scenario`, for example with `K6Ex.DSL`."
  @type workload :: Test.t() | module()

  @doc "Creates an empty workload."
  @spec new(String.t()) :: Test.t()
  def new(name), do: %Test{name: name}

  @doc """
  Sets a constant profile with `:vus` and `:duration`.

  A duration is one or more numbers with a unit of `h`, `m`, `s` or `ms`, such as
  `"1m30s"` or `"0.5s"`. A constant profile takes at least one second.
  """
  @spec constant(Test.t(), keyword()) :: Test.t()
  def constant(test, options), do: add_profile(test, :constant, options)

  @doc """
  Sets a ramp profile with `:stages` and optional `:start_vus` (default 1).

  Each stage is a keyword list containing `:duration` and `:target`. A target
  of zero is supported.
  """
  @spec ramp(Test.t(), keyword()) :: Test.t()
  def ramp(test, options), do: add_profile(test, :ramp, options)

  @doc """
  Sets a constant arrival rate, which starts iterations at a fixed pace no matter
  how fast the target answers.

  Requires `:rate` (iterations per `:per`), `:duration` and `:max_vus`. `:per`
  defaults to `"1s"` and `:start_vus`, the VUs created up front, to `:max_vus`.
  k6 reports `dropped_iterations` when `:max_vus` is too low for the rate.
  """
  @spec rate(Test.t(), keyword()) :: Test.t()
  def rate(test, options), do: add_profile(test, :rate, options)

  @doc "Runs a fixed number of `:iterations`, shared by `:vus` (default 1)."
  @spec iterations(Test.t(), keyword()) :: Test.t()
  def iterations(test, options), do: add_profile(test, :iterations, options)

  @doc """
  Adds a named data set: a nonempty list of maps with the same string keys.

  Each iteration gets one row, read with `field/2`. `pick: :sequential` (the
  default) walks through the rows across all VUs and wraps around, and
  `pick: :random` picks any row. Rows are written into the generated script.
  Load them from a file with `K6Ex.CSV.read!/1`.
  """
  @spec data(Test.t(), String.t(), [map()], keyword()) :: Test.t()
  def data(test, name, rows, options \\ []),
    do: %{test | data: [{name, rows, options} | test.data]}

  @doc "Appends a threshold expression to a metric."
  @spec threshold(Test.t(), String.t(), String.t()) :: Test.t()
  def threshold(test, metric, expression) do
    %{test | thresholds: [{metric, expression} | test.thresholds]}
  end

  @doc "Sets default request `:headers` and `:tags` as string-keyed maps."
  @spec request_defaults(Test.t(), keyword()) :: Test.t()
  def request_defaults(test, options), do: %{test | request_defaults: options}

  @doc "Appends a GET request with optional `:headers`, `:tags` and `:name`."
  @spec get(Test.t(), String.t(), keyword()) :: Test.t()
  def get(test, path, options \\ []), do: add_step(test, :get, path, options)

  @doc """
  Appends a POST request with exactly one of `:json`, `:form` or `:body`.

  `:form` is a map of field names to scalars or lists of scalars, sent URL
  encoded. `:body` is a raw string without a default content type. Also accepts
  `:headers`, `:tags` and `:name`.
  """
  @spec post(Test.t(), String.t(), keyword()) :: Test.t()
  def post(test, path, options \\ []), do: add_step(test, :post, path, options)

  @doc "Appends a PUT request with the same options as `post/3`."
  @spec put(Test.t(), String.t(), keyword()) :: Test.t()
  def put(test, path, options \\ []), do: add_step(test, :put, path, options)

  @doc "Appends a PATCH request with the same options as `post/3`."
  @spec patch(Test.t(), String.t(), keyword()) :: Test.t()
  def patch(test, path, options \\ []), do: add_step(test, :patch, path, options)

  @doc "Appends a DELETE request. The body is optional."
  @spec delete(Test.t(), String.t(), keyword()) :: Test.t()
  def delete(test, path, options \\ []), do: add_step(test, :delete, path, options)

  @doc """
  Appends one named check of the latest response. All given conditions must hold.

    * `:status` - the HTTP status
    * `:body_contains` - text in the body
    * `:json` - a map of JSON paths to expected scalar values, such as
      `%{"data.items.0.id" => 7}`
    * `:max_duration_ms` - the longest allowed request time
    * `:path` and `:not_path` - the final URL path, after redirects
  """
  @spec check(Test.t(), String.t(), keyword()) :: Test.t()
  def check(test, label, conditions), do: add_step(test, :check, label, conditions)

  @doc """
  Saves a value from the latest response for later steps to read with `var/1`.

  Give exactly one source:

    * `json: "data.token"` - a JSON path
    * `header: "x-request-id"` - a response header
    * `css: "h1"` - the text of the first matching element
    * `css: {"input[name=_csrf_token]", "value"}` - one of its attributes

  When the value is missing, k6 records a failed `extract NAME` check and skips
  the rest of that iteration.
  """
  @spec extract(Test.t(), String.t(), keyword()) :: Test.t()
  def extract(test, name, source), do: add_step(test, :extract, name, source)

  @doc """
  Appends a Phoenix LiveView session: loads the page, joins it over a WebSocket
  and sends `:events` built with `K6Ex.LiveView`.

  Records a `live NAME` check, and the `liveview_join_duration` and
  `liveview_event_duration` metrics. Accepts `:name` (defaults to the path),
  `:headers`, `:tags`, `:socket_path` (default `"/live"`) and `:timeout` for
  the whole session in milliseconds (default 10,000). A page that redirects elsewhere, such as
  to a login page, fails the check.
  """
  @spec live(Test.t(), String.t(), keyword()) :: Test.t()
  def live(test, path, options \\ []), do: add_step(test, :live, path, options)

  @doc """
  Appends a Phoenix channel session: connects the socket, joins `topic` and runs
  `:events` built with `K6Ex.Channel`.

  Records a `channel NAME` check, and the `channel_join_duration` and
  `channel_push_duration` metrics. The topic may be a template. Accepts `:name`
  (defaults to the topic), `:params` for the join, `:connect` for the socket,
  `:headers`, `:tags`, `:socket_path` (default `"/socket"`) and `:timeout` for
  the whole session in milliseconds (default 10,000).
  """
  @spec channel(Test.t(), String.t() | Test.template(), keyword()) :: Test.t()
  def channel(test, topic, options \\ []), do: add_step(test, :channel, topic, options)

  @doc """
  Runs one of several flows in each iteration, chosen at random by weight.

      K6Ex.one_of(test, [
        {80, fn flow -> flow |> K6Ex.get("/products") |> K6Ex.sleep({1, 3}) end},
        {20, fn flow -> K6Ex.post(flow, "/checkout", json: %{}) end}
      ])

  Values extracted inside a flow stay in that flow.
  """
  @spec one_of(Test.t(), [{pos_integer(), (Test.t() -> Test.t())}]) :: Test.t()
  def one_of(test, flows) when is_list(flows) do
    branches = Enum.map(flows, fn {weight, fun} -> {weight, flow_steps(fun)} end)
    add_step(test, :one_of, branches, [])
  end

  @doc """
  Runs steps once before the load starts, for example to log in or create data.

  Extracted values are available in every iteration through `var/1`. Cookies are
  not. A missing value stops the run before any load. The requests count in the
  results.
  """
  @spec setup(Test.t(), (Test.t() -> Test.t())) :: Test.t()
  def setup(test, fun) when is_function(fun, 1),
    do: %{test | setup: flow_steps(fun) ++ test.setup}

  @doc """
  Appends a sleep in seconds. `{min, max}` sleeps a random time in between, which
  is closer to how people behave than a fixed pause.
  """
  @spec sleep(Test.t(), number() | {number(), number()}) :: Test.t()
  def sleep(test, seconds), do: add_step(test, :sleep, seconds, [])

  @doc "References a value saved by an earlier `extract/3`."
  @spec var(String.t()) :: Test.reference_value()
  def var(name), do: %Test.Var{name: name}

  @doc "References a field in this iteration's row of a data set."
  @spec field(String.t(), String.t()) :: Test.reference_value()
  def field(data, name), do: %Test.Field{data: data, name: name}

  @doc """
  Joins strings and references, for example `template(["Bearer ", var("token")])`.

  Also works as a request path, where each reference is URL encoded.
  """
  @spec template([String.t() | Test.reference_value()]) :: Test.template()
  def template(parts), do: %Test.Template{parts: parts}

  @doc "References a child environment variable, for example for a password."
  @spec env(String.t()) :: Test.reference_value()
  def env(name), do: %Test.Env{name: name}

  @doc """
  Checks a workload without compiling or running it.

  The message of the error lists every problem, and its `causes` hold them as maps
  with `:path` and `:message`.
  """
  @spec validate(workload()) :: :ok | {:error, Error.t()}
  def validate(workload), do: workload |> resolve(&Validator.validate/1) |> specification()

  @doc "Validates and generates deterministic JavaScript without starting k6."
  @spec compile(workload()) :: {:ok, String.t()} | {:error, Error.t()}
  def compile(workload), do: workload |> resolve(&JS.compile/1) |> specification()

  @doc "Writes deterministic JavaScript to a path after successful validation."
  @spec export(workload(), Path.t()) :: :ok | {:error, Error.t()}
  def export(test, path) do
    with {:ok, js} <- compile(test) do
      write_export(path, js)
    end
  end

  @doc """
  Runs a workload, or the k6 script at a path, and stores the results.

  Fails when k6 fails, when a threshold is crossed or when the results cannot be
  stored. The error then has the run in its `run` field, if there is one.

  Blocks until the run has ended. Use `start/2` to stop a run early and keep its
  partial results.

  What to run:

    * `:profile` - a named constant load from project configuration. Explicit run options win
    * `:base_url` - where the workload sends its requests. Scripts get it as
      `BASE_URL`
    * `:vus` and `:duration` - replace the load profile with a constant one, for
      example `vus: 100, duration: "30s"`. This includes the stages, iterations and
      scenarios of a script
    * `:env` - a map of environment variables for k6, with `false` to unset one. It
      wins over inherited variables
    * `:inherit_env` - with `false`, k6 does not get the environment of this VM. It
      then sees `:env`, what k6ex sets itself, such as `BASE_URL`, and these system
      variables if they are set: `PATH`, `HOME`, `TMPDIR`, `TZ`, `LANG`, `LC_ALL`,
      `SSL_CERT_FILE`, `SSL_CERT_DIR`, and `HTTP_PROXY`, `HTTPS_PROXY` and `NO_PROXY`
      in upper and lower case. `true` by default. This is not a sandbox. See
      [Keep secrets from scripts](running-workloads.md#keep-secrets-from-scripts)

  How to run it:

    * `:timeout` - stops k6 after this many milliseconds, `:infinity` by default
    * `:grace_period` - how long k6 may take to stop before it is killed, 2,000
      milliseconds by default and at most 60,000
    * `:k6_path` - the k6 executable. The default is the one from
      `mix k6ex.install`, and then `k6` in `PATH`
    * `:on_progress` - a function called about every second with a map of
      `:elapsed_ms`, `:vus`, `:iterations`, `:requests` and `:failed_requests`.
      All are integers, and `:vus` is `nil` until k6 reports it
    * `:telemetry` - with `true`, also measures the application in this VM. See
      `K6Ex.Telemetry`, also for `:query_events`

  What to keep:

    * `:storage` - `:json` (default) or `:vortex` with the optional Vortex dependency
    * `:results_dir` - where runs are stored, `".k6ex/runs"` by default
    * `:label`, `:target_alias` and `:source_revision` - describe the run, the target
      and its version. Comparisons need the same `:target_alias` on both sides
    * `:retention` - `:standard` (default), `:debug` (also copy external scripts), or `:minimal` (remove scripts, logs and samples after analysis, overriding retain flags). Summary labels and tags may still be sensitive
    * `:retain_logs` - keep the output of k6, `true` by default, up to
      `:max_log_bytes`, 65,536 by default
    * `:retain_script` - keep a copy of the script, by default only of generated ones
  """
  @spec run(workload() | Path.t(), keyword()) :: {:ok, Run.t()} | {:error, Error.t()}
  def run(input, opts \\ [])

  def run(input, opts) do
    with {:ok, handle} <- start(input, opts), do: await(handle)
  end

  @doc """
  Starts a run without waiting for it. Takes the same input and options as `run/2`.

      {:ok, handle} = K6Ex.start(workload, base_url: "http://127.0.0.1:4000")
      Process.sleep(5_000)
      :ok = K6Ex.stop(handle)
      {:error, %K6Ex.Error{kind: :cancelled, run: run}} = K6Ex.await(handle)
      {:ok, summary} = K6Ex.Summary.build(run)

  Mistakes in the workload or the options are returned here, and nothing starts.
  Everything found later, such as an unreadable script or a missing k6, is
  returned by `await/2`.

  The calling process owns the run. When it ends, for whatever reason, k6 is
  stopped and the partial run is saved, as with `run/2`. The owner gets no messages
  it has not asked for. The result is kept until it is awaited or the owner ends,
  so a long-lived process should await every run it starts.
  """
  @spec start(workload() | Path.t(), keyword()) :: {:ok, Handle.t()} | {:error, Error.t()}
  def start(input, opts \\ []) do
    with {:ok, opts} <- K6Ex.Config.resolve(opts), do: start_resolved(input, opts)
  end

  @doc """
  Asks a run to stop and returns at once. Use `await/2` for the result.

  k6 gets a TERM signal, and is killed if it is still there after `:grace_period`.
  The samples written so far are stored as a partial run. `await/2` returns
  `{:error, %K6Ex.Error{kind: :cancelled}}` with that run, or with `run: nil` when
  the run directory did not exist yet. A stop before k6 has started prevents it
  from starting.

  Any process can stop a run, more than once and also after it has ended. When k6
  has already exited, the stop has no effect: the results are stored completely
  and `await/2` returns what the run would have returned without it.
  """
  @spec stop(Handle.t()) :: :ok
  def stop(%Handle{} = handle), do: Handle.stop(handle)

  @doc """
  Waits for a run from `start/2` and returns its result, exactly as `run/2` would.

  Only the process that started the run can await it. Another one gets an
  `ArgumentError`, as with `Task.await/2`.

  The timeout is in milliseconds. When it passes, the caller exits with
  `{:timeout, {K6Ex, :await, [handle, timeout]}}`, like `Task.await/2` and
  `GenServer.call/3`. This is not the `:timeout` option, which stops k6 and is
  returned as an error. The exit itself neither stops the run nor loses the
  result, so an owner that catches it can await again:

      try do
        K6Ex.await(handle, 5_000)
      catch
        :exit, {:timeout, _} -> :still_running
      end

  An owner that does not catch it ends, which stops k6.

  The result is returned once. Another await then returns
  `{:error, %K6Ex.Error{kind: :already_awaited}}` at once. If the internal process
  of the run crashes, the error has the kind `:spawn_failure`.
  """
  @spec await(Handle.t(), timeout()) :: {:ok, Run.t()} | {:error, Error.t()}
  def await(%Handle{} = handle, timeout \\ :infinity)
      when timeout == :infinity or (is_integer(timeout) and timeout >= 0),
      do: Handle.await(handle, timeout)

  defp start_resolved(%Test{} = test, opts) do
    with {:ok, js, declared} <- JS.prepare(test),
         :ok <- validate_runner_url(opts) do
      Runner.start({:generated, js, test.name, declared}, opts)
    else
      error -> specification(error)
    end
  end

  defp start_resolved(module, opts) when is_atom(module),
    do: module |> resolve(&start_resolved(&1, opts)) |> specification()

  defp start_resolved(path, opts), do: Runner.start(path, opts)

  defp flow_steps(fun) do
    empty = new("flow")

    case fun.(empty) do
      %Test{} = flow ->
        if %{flow | steps: []} == empty,
          do: flow.steps,
          else: raise(ArgumentError, "a flow can only add steps to the test it receives")

      _ ->
        raise ArgumentError, "a flow must return the test it receives"
    end
  end

  defp add_profile(test, kind, options), do: %{test | profiles: [{kind, options} | test.profiles]}

  defp add_step(test, kind, value, options) do
    step = %K6Ex.Step{kind: kind, value: value, options: options}
    %{test | steps: [step | test.steps]}
  end

  defp resolve(module, fun) when is_atom(module) do
    with {:ok, test} <- Scenario.resolve(module), do: fun.(test)
  end

  defp resolve(test, fun), do: fun.(test)

  defp specification({:error, errors}) when is_list(errors),
    do: {:error, Error.specification(errors)}

  defp specification(result), do: result

  defp validate_runner_url(opts) do
    if Keyword.keyword?(opts) and opts[:base_url] != nil,
      do: Validator.validate_base_url(opts[:base_url]),
      else: :ok
  end

  defp write_export(path, js) do
    if is_binary(path) and String.valid?(path) and path != "" and
         not String.contains?(path, <<0>>) do
      destination = Path.expand(path)

      with :ok <- File.mkdir_p(Path.dirname(destination)),
           :ok <- K6Ex.Manifest.write_file(destination, js) do
        :ok
      else
        {:error, reason} ->
          {:error,
           %Error{
             kind: :storage_failure,
             message: "Could not write the JavaScript export",
             causes: [reason]
           }}
      end
    else
      {:error, %Error{kind: :invalid_options, message: "Export path must be a nonempty string"}}
    end
  end
end
