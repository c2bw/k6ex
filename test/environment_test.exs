defmodule K6Ex.EnvironmentTest do
  # Changes the environment and the project defaults of the VM.
  use ExUnit.Case

  alias K6Ex.Error

  @moduletag :tmp_dir
  @fixture Path.expand("fixtures/k6/success.ndjson", __DIR__)
  @system ~w(PATH HOME TMPDIR TZ LANG LC_ALL SSL_CERT_FILE SSL_CERT_DIR
             HTTP_PROXY HTTPS_PROXY NO_PROXY http_proxy https_proxy no_proxy)
  # Shells set these themselves.
  @shell ~w(PWD OLDPWD SHLVL _)

  setup %{tmp_dir: directory} do
    # Absolute, because k6 runs in the directory of the script.
    directory = Path.expand(directory)
    script = Path.join(directory, "script.js")
    File.write!(script, "export default function () {}")
    executable = Path.join(directory, "k6")

    File.write!(executable, ~S"""
    #!/bin/sh
    if [ "$1" = version ]; then name=version; else name=run; fi
    env > "$STATE/$name.env"
    if [ -r "/proc/$PPID/environ" ]; then
      tr '\0' '\n' < "/proc/$PPID/environ" > "$STATE/$name.shell.env"
    fi
    if [ "$1" = version ]; then echo 'k6 v1.6.1'; exit 0; fi
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --out) shift; raw=${1#json=} ;;
      esac
      shift
    done
    cp "$FIXTURE" "$raw"
    """)

    File.chmod!(executable, 0o700)

    options = [
      k6_path: executable,
      results_dir: Path.join(directory, "runs"),
      env: %{"FIXTURE" => @fixture, "STATE" => directory}
    ]

    %{directory: directory, script: script, options: options}
  end

  test "k6 inherits the environment by default", context do
    put_env("K6EX_TEST_SECRET", "hidden")

    for {_, environment} <- environments(context, []),
        do: assert(environment["K6EX_TEST_SECRET"] == "hidden")
  end

  test "without inheritance every process gets only the documented variables", context do
    for name <- @system -- ~w(PATH HOME), do: put_env(name, "value of " <> name)
    put_env("K6EX_TEST_SECRET", "hidden")
    put_env("K6EX_TEST_UNICODE_é", "ü")
    put_env("K6EX_TEST_EMPTY", "")
    put_env("K6_VUS", "7")
    put_env("K6_OUT", "json=elsewhere")

    environments =
      environments(context, inherit_env: false, base_url: "http://localhost:1")

    for {process, environment} <- environments do
      assert Enum.sort(Map.keys(environment) -- @shell) ==
               Enum.sort(["BASE_URL", "FIXTURE", "STATE" | @system]),
             "unexpected variables for #{process}"

      for name <- @system, do: assert(environment[name] == System.get_env(name))
      assert environment["BASE_URL"] == "http://localhost:1"
    end
  end

  test "explicit variables win over inherited ones, and false unsets them", context do
    put_env("TZ", "UTC")
    put_env("LANG", "C")
    put_env("K6EX_TEST_SECRET", "hidden")
    explicit = %{"TZ" => "Asia/Tokyo", "LANG" => false, "K6EX_TEST_SECRET" => "given"}

    for inherit <- [true, false] do
      for {_, environment} <- environments(context, [inherit_env: inherit], explicit) do
        assert environment["TZ"] == "Asia/Tokyo"
        assert environment["K6EX_TEST_SECRET"] == "given"
        refute Map.has_key?(environment, "LANG")
      end
    end
  end

  test "the environment is read when a run starts", context do
    for zone <- ["UTC", "Asia/Tokyo"] do
      put_env("TZ", zone)
      put_env("K6EX_TEST_" <> String.replace(zone, "/", "_"), "hidden")

      for {_, environment} <- environments(context, inherit_env: false) do
        assert environment["TZ"] == zone
        refute Enum.any?(Map.keys(environment), &String.starts_with?(&1, "K6EX_TEST_"))
      end
    end
  end

  test "a project default applies, and a run option overrides it", context do
    put_env("K6EX_TEST_SECRET", "hidden")
    put_default(false)

    for {_, environment} <- environments(context, []),
        do: refute(Map.has_key?(environment, "K6EX_TEST_SECRET"))

    for {_, environment} <- environments(context, inherit_env: true),
        do: assert(environment["K6EX_TEST_SECRET"] == "hidden")

    put_default("false")

    assert {:error, %Error{kind: :invalid_options, field: :inherit_env}} =
             K6Ex.run(context.script, context.options)
  end

  test "values other than booleans are rejected before anything starts", context do
    for value <- [nil, "false", 0, :none, []], function <- [&K6Ex.run/2, &K6Ex.start/2] do
      assert {:error, %Error{kind: :invalid_options, field: :inherit_env, run: nil}} =
               function.(context.script, [inherit_env: value] ++ context.options)
    end

    refute File.exists?(Path.join(context.directory, "version.env"))
  end

  test "validation reports variables that k6 would not get", context do
    put_env("K6EX_TEST_SECRET", "hidden")
    path = Path.join(context.directory, "workload.exs")

    File.write!(path, """
    K6Ex.new("secret")
    |> K6Ex.constant(vus: 1, duration: "1s")
    |> K6Ex.get("/", headers: %{"x-token" => K6Ex.env("K6EX_TEST_SECRET"), "x-home" => K6Ex.env("HOME")})
    """)

    shell = Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(shell || Mix.Shell.IO) end)
    Mix.Tasks.K6ex.Validate.run([path])
    assert_received {:mix_shell, :info, ["Valid workload secret"]}
    put_default(false)

    assert_raise Mix.Error, "Missing environment variables: K6EX_TEST_SECRET", fn ->
      Mix.Tasks.K6ex.Validate.run([path])
    end

    Mix.Tasks.K6ex.Validate.run([path, "--env", "K6EX_TEST_SECRET"])
    assert_received {:mix_shell, :info, ["Valid workload secret"]}
  end

  test "the run task passes only the variables named with --env", context do
    put_default(false)
    put_env("FIXTURE", @fixture)
    put_env("STATE", context.directory)
    put_env("K6EX_TEST_SECRET", "hidden")
    shell = Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(shell || Mix.Shell.IO) end)

    args =
      [context.script, "--no-progress", "--k6-path", context.options[:k6_path]] ++
        ["--results-dir", context.options[:results_dir], "--env", "FIXTURE", "--env", "STATE"]

    Mix.Tasks.K6ex.Run.run(args)
    environment = File.read!(Path.join(context.directory, "run.env"))
    assert environment =~ "FIXTURE=" <> @fixture
    refute environment =~ "K6EX_TEST_SECRET"

    Mix.Tasks.K6ex.Run.run(args ++ ["--env", "K6EX_TEST_SECRET"])
    assert File.read!(Path.join(context.directory, "run.env")) =~ "K6EX_TEST_SECRET=hidden\n"
  end

  test "--env needs the name of a variable that is set, and never shows a value", context do
    workload = Path.join(context.directory, "workload.exs")

    File.write!(
      workload,
      ~s|K6Ex.new("a") \|> K6Ex.constant(vus: 1, duration: "1s") \|> K6Ex.get("/")|
    )

    for {task, path} <- [
          {Mix.Tasks.K6ex.Run, context.script},
          {Mix.Tasks.K6ex.Limit, workload},
          {Mix.Tasks.K6ex.Validate, workload}
        ] do
      assert_raise Mix.Error, "The variable K6EX_TEST_UNSET from --env is not set", fn ->
        task.run([path, "--env", "K6EX_TEST_UNSET"])
      end

      error = assert_raise Mix.Error, fn -> task.run([path, "--env", "TOKEN=hidden"]) end
      assert error.message =~ "Expected --env NAME"
      refute error.message =~ "hidden"
    end
  end

  # The environments of the version check, of k6 and, on Linux, of their shells.
  defp environments(context, options, explicit \\ %{}) do
    for path <- Path.wildcard(Path.join(context.directory, "*.env")), do: File.rm!(path)

    options =
      context.options |> Keyword.merge(options) |> Keyword.update!(:env, &Map.merge(&1, explicit))

    assert {:ok, _} = K6Ex.run(context.script, options)

    shells =
      if File.dir?("/proc/self"), do: ["version.shell.env", "run.shell.env"], else: []

    for name <- ["version.env", "run.env" | shells] do
      lines = context.directory |> Path.join(name) |> File.read!() |> String.split("\n")

      {name,
       for(line <- lines, [key, value] <- [String.split(line, "=", parts: 2)], into: %{}) do
         {key, value}
       end}
    end
  end

  defp put_env(name, value) do
    previous = System.get_env(name)
    System.put_env(name, value)

    on_exit(fn ->
      if previous, do: System.put_env(name, previous), else: System.delete_env(name)
    end)
  end

  defp put_default(value) do
    Application.put_env(:k6ex, :inherit_env, value)
    on_exit(fn -> Application.delete_env(:k6ex, :inherit_env) end)
  end
end
