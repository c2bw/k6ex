defmodule Mix.Tasks.K6ex.Gen do
  @shortdoc "Creates a starter load test"
  @moduledoc """
  Creates a load test to edit.

      mix k6ex.gen home
      mix k6ex.gen checkout --type login
      mix k6ex.gen dashboard --type live
      mix k6ex.gen home --type exunit

  This writes `load/NAME.exs`, or `test/load/NAME_test.exs` for `exunit`.

  Types:

    * `http` - requests with checks and thresholds (default)
    * `login` - a Phoenix login followed by a page
    * `live` - a LiveView session
    * `exunit` - an ExUnit test that serves your endpoint during the run

  An existing file is kept unless you pass `--force`.
  """
  use Mix.Task

  alias K6Ex.CLI

  @usage "Usage: mix k6ex.gen NAME [--type http|login|live|exunit] [--force]"

  @impl Mix.Task
  def run(args) do
    {opts, name} =
      case CLI.parse!(args, [type: :string, force: :boolean], @usage) do
        {opts, [name]} -> {opts, name}
        _ -> Mix.raise(@usage)
      end

    unless Regex.match?(~r/\A[a-z][a-z0-9_]*\z/, name),
      do: Mix.raise("Expected a name with lowercase letters, digits and underscores")

    type = Keyword.get(opts, :type, "http")
    unless type in ~w(http login live exunit), do: Mix.raise(@usage)
    app = Macro.camelize(to_string(Mix.Project.config()[:app] || "my_app"))

    path =
      if type == "exunit", do: "test/load/#{name}_test.exs", else: "load/#{name}.exs"

    if File.exists?(path) and !opts[:force],
      do: Mix.raise("#{path} already exists, use --force to replace it")

    File.mkdir_p!(Path.dirname(path))
    File.write!(path, template(type, name, app))
    Mix.shell().info("Created #{path}\n\n" <> next(type, path))
  end

  defp next("exunit", path) do
    """
    Run it with

        mix test #{path} --include load

    and keep it out of normal runs with ExUnit.start(exclude: [:load]) in test/test_helper.exs.\
    """
  end

  defp next(type, path) do
    login = if type == "login", do: "\n    export LOAD_EMAIL=... LOAD_PASSWORD=...", else: ""

    """
    Start your application, then run
    #{login}
        mix k6ex.run #{path} --base-url http://127.0.0.1:4000\
    """
  end

  defp template("http", name, _) do
    """
    defmodule #{Macro.camelize(name)}Load do
      use K6Ex.DSL, name: "#{name}"

      options do
        vus 5
        duration "10s"
        threshold "http_req_duration", "p(95)<500"
        threshold "checks", "rate==1"
      end

      scenario do
        get "/", name: "home"
        check "home is available", status: 200
        sleep 1
      end
    end
    """
  end

  defp template("login", name, _) do
    """
    defmodule #{Macro.camelize(name)}Load do
      use K6Ex.DSL, name: "#{name}"

      options do
        vus 5
        duration "10s"
        threshold "http_req_duration", "p(95)<500"
        threshold "checks", "rate==1"
      end

      scenario do
        # The path and fields match `mix phx.gen.auth`. Use a disposable account.
        login "/users/log-in",
          form: %{"user[email]" => env("LOAD_EMAIL"), "user[password]" => env("LOAD_PASSWORD")}

        get "/", name: "home"
        check "home is available", status: 200
        sleep 1
      end
    end
    """
  end

  defp template("live", name, _) do
    """
    defmodule #{Macro.camelize(name)}Load do
      use K6Ex.DSL, name: "#{name}"

      options do
        vus 5
        duration "10s"
        threshold "liveview_join_duration", "p(95)<500"
        threshold "checks", "rate==1"
      end

      scenario do
        live "/", name: "#{name}" do
          # Events of your LiveView, in order. For example:
          #   click "increment", %{"by" => "1"}, expect: "1"
          #   submit "save", %{"product[name]" => "Lamp"}
          wait 1
        end
      end
    end
    """
  end

  defp template("exunit", name, app) do
    """
    defmodule #{app}.#{Macro.camelize(name)}LoadTest do
      use ExUnit.Case, async: false

      import K6Ex.ExUnit

      @moduletag :load
      @moduletag timeout: 120_000

      test "#{String.replace(name, "_", " ")} stays fast" do
        test =
          K6Ex.new("#{name}")
          |> K6Ex.constant(vus: 5, duration: "10s")
          |> K6Ex.threshold("http_req_duration", "p(95)<500")
          |> K6Ex.get("/", name: "home")
          |> K6Ex.check("home is available", status: 200)
          |> K6Ex.sleep(1)

        assert_load(test, server: #{app}Web.Endpoint)
      end
    end
    """
  end
end
