defmodule K6Ex.CLI do
  @moduledoc false

  alias K6Ex.{Baseline, Error, Results, Run, Summary}

  def storage!(opts) do
    case opts[:storage] do
      nil -> opts
      "json" -> Keyword.put(opts, :storage, :json)
      "vortex" -> Keyword.put(opts, :storage, :vortex)
      _ -> Mix.raise("Expected --storage json or vortex")
    end
  end

  @doc """
  Replaces the names given with `--env` by a map with their current values. The
  command line only has names, because other users can see it in the process list.
  """
  def env!(opts) do
    case Keyword.pop_values(opts, :env) do
      {[], opts} -> opts
      {names, opts} -> Keyword.put(opts, :env, Map.new(names, &{&1, fetch_env!(&1)}))
    end
  end

  defp fetch_env!(name) do
    if name == "" or String.contains?(name, "="),
      do: Mix.raise("Expected --env NAME, without a value. Set the variable before the command")

    System.get_env(name) || Mix.raise("The variable #{terminal(name)} from --env is not set")
  end

  def parse!(args, switches, usage) do
    case OptionParser.parse(args, strict: switches) do
      {opts, paths, []} ->
        # Only --env can be repeated.
        keys = opts |> Keyword.delete(:env) |> Keyword.keys()

        if Enum.uniq(keys) == keys,
          do: {opts, paths},
          else: Mix.raise(usage)

      {_opts, _paths, _invalid} ->
        Mix.raise(usage)
    end
  end

  @doc """
  Opens a run by path, or `latest` in the results directory.
  """
  def open_run!("latest", results_dir),
    do: results_dir |> results_dir() |> Results.latest() |> ok!()

  def open_run!(path, _), do: path |> Results.open() |> ok!()

  @doc """
  Opens a baseline by name, or any run by path when it contains a slash.
  """
  def open_baseline(ref) do
    if String.contains?(ref, "/"), do: Results.open(ref), else: Baseline.open(ref)
  end

  def ok!({:ok, value}), do: value
  def ok!({:error, error}), do: Mix.raise(message(error))

  @doc """
  A progress callback that writes to stderr: one updating line on a terminal, and
  a line every ten seconds elsewhere.
  """
  def progress do
    terminal? = terminal?()

    fn progress ->
      seconds = div(progress.elapsed_ms, 1000)
      text = progress_text(seconds, progress)

      cond do
        terminal? -> IO.write(:stderr, ["\r\e[K", text])
        rem(seconds, 10) == 0 -> IO.puts(:stderr, text)
        true -> :ok
      end
    end
  end

  def clear_progress do
    if terminal?(), do: IO.write(:stderr, "\r\e[K")
    :ok
  end

  # OTP has no public function for this.
  defp terminal? do
    Code.ensure_loaded?(:prim_tty) and function_exported?(:prim_tty, :isatty, 1) and
      :prim_tty.isatty(:stderr) == true
  rescue
    _ -> false
  end

  defp progress_text(seconds, progress) do
    time =
      "#{div(seconds, 60)}m#{seconds |> rem(60) |> Integer.to_string() |> String.pad_leading(2, "0")}s"

    vus = if progress.vus, do: ", #{progress.vus} VUs", else: ""

    "Running #{time}#{vus}, #{progress.iterations} iterations, " <>
      "#{progress.requests} requests, #{progress.failed_requests} failed"
  end

  defp results_dir(nil), do: K6Ex.Config.results_dir()
  defp results_dir(dir), do: dir

  def report({:ok, %Run{} = run}, json?) do
    print_run(run, json?)
  end

  def report({:error, %Error{} = error}, json?) do
    if error.run, do: print_run(error.run, json?)

    Mix.raise(message(error))
  end

  # The lines of a specification error are already safe to print.
  defp message(%Error{kind: :invalid_specification, message: message}), do: message
  defp message(error), do: terminal(error.message)

  defp print_run(run, true) do
    summary =
      case Summary.build(run) do
        {:ok, summary} -> summary
        _ -> nil
      end

    manifest =
      Map.merge(run.manifest, %{"kind" => "run", "path" => run.path, "summary" => summary})

    Mix.shell().info(JSON.encode!(manifest))
  end

  defp print_run(run, _other) do
    Mix.shell().info(
      "Run #{terminal(run.path)} (#{run.manifest["engine_status"]}, #{run.manifest["data_state"]})"
    )

    case Summary.build(run) do
      {:ok, summary} -> Mix.shell().info("\n" <> Summary.text(summary))
      _ -> :ok
    end
  end

  def load_test!(path) do
    case Path.extname(path) do
      ".exs" -> evaluate_test!(path)
      _ -> Mix.raise("Expected a trusted .exs workload file")
    end
  end

  defp evaluate_test!(path) do
    case Code.eval_file(path) do
      {%K6Ex.Test{} = test, _bindings} -> test
      # A file that ends with defmodule.
      {{:module, module, _, _}, _bindings} -> module
      {module, _bindings} when is_atom(module) and not is_nil(module) -> module
      _ -> Mix.raise("The .exs file must evaluate to a K6Ex.Test or scenario module")
    end
  rescue
    error in [Code.LoadError, SyntaxError, TokenMissingError, CompileError] ->
      Mix.raise(terminal(Exception.message(error)))
  end

  def terminal(value) do
    if String.valid?(value) and not Regex.match?(~r/[\p{Cc}\p{Cf}]/u, value) do
      value
    else
      inspect(value)
    end
  end
end
