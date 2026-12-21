defmodule K6Ex.DSL do
  @moduledoc """
  A declaration syntax for the immutable builder.

      defmodule SearchTest do
        use K6Ex.DSL, name: "search"

        options do
          vus 100
          duration "30s"
          threshold "checks", "rate==1"
        end

        scenario do
          get "/search?q=elixir", name: "search"
          check "successful", status: 200
        end
      end

  This defines the `K6Ex.Scenario` callback, so the module works with
  `K6Ex.run/2`. The name defaults to the module name. `options` comes before
  `scenario` and accepts `vus`, `duration`, `constant`, `ramp`, `rate`,
  `iterations`, `threshold`, `request_defaults` and `data`.

  To build a workload inside your own function, name the block instead. It
  returns a `K6Ex.Test`:

      scenario "checkout" do
        constant vus: 1, duration: "2s"
        get "/products", name: "products"
        check "available", status: 200
      end

  A scenario block accepts builder calls in execution order. Arguments are
  ordinary Elixir expressions, and may use `env`, `var`, `field` and `template` from
  `K6Ex`. `login` is `K6Ex.Phoenix.login/3`, and `live` takes
  its events in a block:

      login "/users/log-in",
        form: %{"user[email]" => env("EMAIL"), "user[password]" => env("PASSWORD")}

      one_of do
        weight 80 do
          live "/products", name: "products" do
            press "#product-1 button", expect: "Added"
          end
        end

        weight 20 do
          channel "room:lobby" do
            push "new_message", %{"body" => "hello"}
          end
        end
      end

      sleep {1, 3}

  `setup do ... end` inside the scenario runs once before the load. See `K6Ex.LiveView` and
  `K6Ex.Channel` for the events.
  """

  @operations %{
    constant: [1],
    ramp: [1],
    threshold: [2],
    request_defaults: [1],
    get: [1, 2],
    post: [1, 2],
    put: [1, 2],
    patch: [1, 2],
    delete: [1, 2],
    rate: [1],
    iterations: [1],
    data: [2, 3],
    check: [2],
    extract: [2],
    live: [1, 2],
    channel: [1, 2],
    sleep: [1]
  }
  @session_events %{
    live: %{
      click: [1, 2, 3],
      submit: [1, 2, 3],
      change: [1, 2, 3],
      press: [1, 2],
      upload: [3, 4],
      wait: [1]
    },
    channel: %{push: [1, 2, 3], await: [1, 2], wait: [1]}
  }

  @option_operations [:constant, :ramp, :rate, :iterations, :threshold, :request_defaults, :data]

  defmacro __using__(options) do
    quote do
      import K6Ex.DSL, only: [options: 1, scenario: 1, scenario: 2]
      import K6Ex, only: [env: 1, var: 1, field: 2, template: 1]

      # Avoids an unused attribute warning in modules with only named scenarios.
      Module.put_attribute(
        __MODULE__,
        :k6_ex_name,
        Keyword.get(unquote(options), :name, inspect(__MODULE__))
      )
    end
  end

  @doc "Declares the load profile, thresholds and request defaults for `scenario/1`."
  defmacro options(do: block) do
    module = __CALLER__.module

    cond do
      Module.get_attribute(module, :k6_ex_scenario) ->
        compile_error(__CALLER__, [], "options must come before scenario")

      Module.get_attribute(module, :k6_ex_options) ->
        compile_error(__CALLER__, [], "options may be declared once")

      true ->
        Module.put_attribute(module, :k6_ex_options, statements(block))
        nil
    end
  end

  @doc "Defines the `K6Ex.Scenario` callback from the preceding `options` and this block."
  defmacro scenario(do: block) do
    module = __CALLER__.module

    if Module.get_attribute(module, :k6_ex_scenario),
      do: compile_error(__CALLER__, [], "an unnamed scenario may be declared once")

    Module.put_attribute(module, :k6_ex_scenario, true)
    options = Module.get_attribute(module, :k6_ex_options) || []
    initial = quote do: K6Ex.new(@k6_ex_name)
    test = options |> apply_options(initial, __CALLER__) |> apply_steps(block, __CALLER__)

    quote do
      @behaviour K6Ex.Scenario

      @impl K6Ex.Scenario
      def scenario, do: unquote(test)
    end
  end

  @doc "Expands a workload block to a sequence of calls to the builder."
  defmacro scenario(name, do: block) do
    apply_steps(quote(do: K6Ex.new(unquote(name))), block, __CALLER__)
  end

  defp statements({:__block__, _, statements}), do: statements
  defp statements(nil), do: []
  defp statements(statement), do: [statement]

  defp apply_steps(test, block, caller),
    do: block |> statements() |> Enum.reduce(test, &located(&1, &2, caller))

  # The shorthand pair becomes one constant profile. The validator reports a
  # missing or repeated value, or a conflict with an explicit profile.
  defp apply_options(statements, test, caller) do
    {load, others} =
      Enum.split_with(statements, &match?({key, _, [_]} when key in [:vus, :duration], &1))

    test =
      case Enum.map(load, fn {key, _, [value]} -> {key, value} end) do
        [] ->
          test

        profile ->
          Enum.reduce(load, quote(do: K6Ex.constant(unquote(test), unquote(profile))), fn {key,
                                                                                           meta,
                                                                                           _},
                                                                                          acc ->
            quote do:
                    K6Ex.DSL.mark(
                      unquote(acc),
                      unquote(key),
                      unquote(caller.file),
                      unquote(meta[:line])
                    )
          end)
      end

    Enum.reduce(others, test, fn
      {operation, _, args} = statement, test
      when operation in @option_operations and is_list(args) ->
        located(statement, test, caller)

      statement, _test ->
        compile_error(caller, metadata(statement), "expected a load option in the options block")
    end)
  end

  defp located(statement, test, caller) do
    expr = append(statement, test, caller)
    op = elem(statement, 0)
    line = metadata(statement)[:line] || caller.line
    quote do: K6Ex.DSL.mark(unquote(expr), unquote(op), unquote(caller.file), unquote(line))
  end

  @doc false
  def mark(test, :setup, _, _), do: test

  def mark(test, op, file, line) when op in @option_operations or op in [:vus, :duration] do
    source = %{file: file, line: line}

    locations =
      case op do
        :threshold ->
          Map.put(test.locations, [:thresholds, length(test.thresholds) - 1], source)

        :data ->
          Map.put(test.locations, [:data, length(test.data) - 1], source)

        :request_defaults ->
          Map.put(test.locations, [:request_defaults], source)

        key when key in [:vus, :duration] ->
          test.locations |> Map.put([:profile, key], source) |> Map.put_new([:profile], source)

        _ ->
          Map.put(test.locations, [:profile], source)
      end

    %{test | locations: locations}
  end

  def mark(test, op, file, line) do
    {new, rest} = Enum.split(test.steps, if(op == :login, do: 4, else: 1))
    %{test | steps: Enum.map(new, &%{&1 | source: %{file: file, line: line}}) ++ rest}
  end

  defp metadata({_, metadata, _}), do: metadata
  defp metadata(_), do: []

  defp append({:login, _, [path, options]}, test, _),
    do: quote(do: K6Ex.Phoenix.login(unquote(test), unquote(path), unquote(options)))

  defp append({session, metadata, [path, [do: block]]}, test, caller)
       when session in [:live, :channel],
       do: append({session, metadata, [path, [], [do: block]]}, test, caller)

  defp append({session, _, [path, options, [do: block]]}, test, caller)
       when session in [:live, :channel] do
    events = block |> statements() |> Enum.map(&session_event(session, &1, caller))

    quote do
      K6Ex.unquote(session)(
        unquote(test),
        unquote(path),
        Keyword.put(unquote(options), :events, unquote(events))
      )
    end
  end

  defp append({:setup, _, [[do: block]]}, test, caller),
    do: quote(do: K6Ex.setup(unquote(test), unquote(flow(block, caller))))

  defp append({:one_of, metadata, [[do: block]]}, test, caller) do
    flows =
      block
      |> statements()
      |> Enum.map(fn
        {:weight, _, [weight, [do: steps]]} ->
          {weight, flow(steps, caller)}

        _ ->
          compile_error(caller, metadata, "expected weight blocks in the one_of block")
      end)

    quote do: K6Ex.one_of(unquote(test), unquote(flows))
  end

  defp append({operation, metadata, args}, test, caller)
       when is_atom(operation) and is_list(args) do
    if length(args) in Map.get(@operations, operation, []) do
      quote do
        K6Ex.unquote(operation)(unquote(test), unquote_splicing(args))
      end
    else
      invalid_declaration(caller, metadata)
    end
  end

  defp append({_, metadata, _}, _, caller), do: invalid_declaration(caller, metadata)
  defp append(_, _, caller), do: invalid_declaration(caller, [])

  defp flow(block, caller) do
    flow = Macro.unique_var(:flow, __MODULE__)
    steps = apply_steps(flow, block, caller)
    quote do: fn unquote(flow) -> unquote(steps) end
  end

  defp session_event(session, {event, metadata, args}, caller)
       when is_atom(event) and is_list(args) do
    module = if session == :live, do: K6Ex.LiveView, else: K6Ex.Channel

    if length(args) in Map.get(@session_events[session], event, []),
      do: quote(do: unquote(module).unquote(event)(unquote_splicing(args))),
      else: invalid_event(session, caller, metadata)
  end

  defp session_event(session, statement, caller),
    do: invalid_event(session, caller, metadata(statement))

  defp invalid_event(session, caller, metadata) do
    names = @session_events[session] |> Map.keys() |> Enum.join(", ")
    compile_error(caller, metadata, "expected one of #{names} in the #{session} block")
  end

  defp invalid_declaration(caller, metadata),
    do: compile_error(caller, metadata, "expected a K6Ex builder call in the scenario block")

  defp compile_error(caller, metadata, description) do
    raise CompileError,
      file: caller.file,
      line: Keyword.get(metadata, :line, caller.line),
      description: description
  end
end
