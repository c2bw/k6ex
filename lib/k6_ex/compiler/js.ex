defmodule K6Ex.Compiler.JS do
  @moduledoc false

  alias K6Ex.{Test, Validator}
  alias K6Ex.Channel.Event, as: ChannelEvent
  alias K6Ex.LiveView.Event
  alias K6Ex.Test.{Env, Field, Template, Var}

  @socket_path Path.join(__DIR__, "phoenix_socket.js")
  @live_view_path Path.join(__DIR__, "live_view.js")
  @channel_path Path.join(__DIR__, "channel.js")
  @external_resource @socket_path
  @external_resource @live_view_path
  @external_resource @channel_path
  @socket File.read!(@socket_path)
  @live_view File.read!(@live_view_path)
  @channel File.read!(@channel_path)
  @bodies [:post, :put, :patch, :delete]

  @doc "Validates and compiles a workload without writing files or starting k6."
  @spec compile(Test.t()) :: {:ok, String.t()} | {:error, [Validator.error()]}
  def compile(test) do
    with {:ok, js, _declared} <- prepare(test), do: {:ok, js}
  end

  @doc false
  @spec prepare(Test.t()) :: {:ok, String.t(), map()} | {:error, [Validator.error()]}
  def prepare(test) do
    with {:ok, normalized} <- Validator.normalize(test) do
      declared = %{
        "profile" => options(normalized.profile),
        "thresholds" => normalized.thresholds
      }

      {:ok, IO.iodata_to_binary(program(normalized)), declared}
    end
  end

  defp program(test) do
    all = flatten(test.setup) ++ flatten(test.steps)
    env = environment(all)
    profile = options(test.profile)

    options =
      if map_size(test.thresholds) == 0 do
        profile
      else
        Map.put(profile, "thresholds", test.thresholds)
      end

    live? = Enum.any?(all, &(&1.kind == :live))
    channel? = Enum.any?(all, &(&1.kind == :channel))
    shared? = extracts?(flatten(test.setup))

    [
      "import http from \"k6/http\";\n",
      "import { check, sleep } from \"k6\";\n",
      if(test.data != [],
        do: "import exec from \"k6/execution\";\nimport { SharedArray } from \"k6/data\";\n",
        else: []
      ),
      if(live? or channel?,
        do: "import ws from \"k6/ws\";\nimport { Trend } from \"k6/metrics\";\n",
        else: []
      ),
      if(live?, do: "import { parseHTML } from \"k6/html\";\n", else: []),
      "\n",
      "export const options = {\n",
      options
      |> Enum.sort()
      |> Enum.map_intersperse(",\n", fn {key, value} ->
        ["  ", literal(key), ": ", js_value(value)]
      end),
      "\n};\n\n",
      base_url(),
      env_declarations(env),
      data_declarations(test.data),
      helpers(all),
      if(live? or channel?, do: ["\n", @socket], else: []),
      if(live?, do: ["\n", @live_view], else: []),
      if(channel?, do: ["\n", @channel], else: []),
      setup(test.setup, env),
      if(shared?,
        do: "\nexport default function (shared) {\n",
        else: "\nexport default function () {\n"
      ),
      rows(test.data),
      cond do
        shared? -> "  const vars = Object.assign(Object.create(null), shared);\n"
        extracts?(flatten(test.steps)) -> "  const vars = Object.create(null);\n"
        true -> []
      end,
      Enum.map(test.steps, &emit(&1, env)),
      "}\n"
    ]
  end

  defp options({"constant", vus, duration}), do: %{"vus" => vus, "duration" => duration}

  defp options({"ramp", start_vus, stages}) do
    %{
      "scenarios" => %{
        "default" => %{"executor" => "ramping-vus", "startVUs" => start_vus, "stages" => stages}
      }
    }
  end

  defp options({"rate", scenario}),
    do: %{"scenarios" => %{"default" => Map.put(scenario, "executor", "constant-arrival-rate")}}

  defp options({"iterations", vus, iterations}), do: %{"vus" => vus, "iterations" => iterations}

  defp data_declarations([]), do: []

  # One JSON string per set keeps numbers intact and memory shared between VUs.
  defp data_declarations(data) do
    [
      "\n",
      data
      |> Enum.with_index()
      |> Enum.map(fn {set, index} ->
        text = set.rows |> json() |> IO.iodata_to_binary() |> literal()

        [
          "const data#{index} = new SharedArray(",
          literal(set.name),
          ", () => JSON.parse(",
          text,
          "));\n"
        ]
      end)
    ]
  end

  defp rows([]), do: []

  defp rows(data) do
    [
      "  const rows = Object.create(null);\n",
      data
      |> Enum.with_index()
      |> Enum.map(fn {set, index} ->
        pick =
          case set.pick do
            :sequential -> "exec.scenario.iterationInTest % data#{index}.length"
            :random -> "Math.floor(Math.random() * data#{index}.length)"
          end

        ["  rows[", literal(set.name), "] = data#{index}[", pick, "];\n"]
      end)
    ]
  end

  defp setup([], _), do: []

  defp setup(steps, env) do
    body = steps |> Enum.map(&emit(&1, env)) |> IO.iodata_to_binary()

    # A failed extraction must stop the run instead of one iteration.
    body = String.replace(body, ")) return;\n", ")) throw new Error(\"The setup failed.\");\n")

    [
      "\nexport function setup() {\n",
      "  const vars = Object.create(null);\n",
      body,
      "  return vars;\n}\n"
    ]
  end

  defp flatten(steps) do
    Enum.flat_map(steps, fn
      %{kind: :one_of, branches: branches} ->
        Enum.flat_map(branches, fn {_, steps} -> flatten(steps) end)

      step ->
        [step]
    end)
  end

  defp extracts?(steps), do: Enum.any?(steps, &(&1.kind == :extract))

  # Flattens templates, so the result holds only environment, value and field references.
  defp references(value) do
    value
    |> collect()
    |> Enum.flat_map(fn
      %Template{parts: parts} -> Enum.reject(parts, &is_binary/1)
      reference -> [reference]
    end)
  end

  defp collect(%type{value: value, options: options}) when type in [Event, ChannelEvent],
    do: collect(value) ++ collect(options[:expect])

  defp collect(steps) when is_list(steps), do: Enum.flat_map(steps, &collect/1)

  defp collect(%{kind: _} = step),
    do: step |> Map.drop([:kind]) |> Map.values() |> Enum.flat_map(&collect/1)

  defp collect(value) when is_tuple(value), do: value |> Tuple.to_list() |> collect()
  defp collect(value) when is_struct(value), do: Validator.references(value)
  defp collect(value) when is_map(value), do: value |> Map.values() |> collect()
  defp collect(_), do: []

  defp helpers(steps) do
    conditions =
      for %{kind: :check, conditions: conditions} <- steps, {key, _} <- conditions, do: key

    sources = for %{kind: :extract, source: [{key, _}]} <- steps, do: key

    [
      {:json in conditions or :json in sources, json_helper()},
      {:path in conditions or :not_path in conditions or Enum.any?(steps, &(&1.kind == :live)),
       path_helper()},
      {Enum.any?(steps, &(is_map_key(&1, :path) and is_struct(&1.path, Template))),
       segment_helper()},
      {form?(steps), form_helper()},
      {:header in sources, header_helper()},
      {:css in sources, css_helper()},
      {sources != [], extract_helper()}
    ]
    |> Enum.map(fn {used?, source} -> if used?, do: ["\n", source], else: [] end)
  end

  defp form?(steps) do
    Enum.any?(steps, fn
      %{body: {:form, _}} -> true
      %{kind: :live, events: events} -> Enum.any?(events, &(&1.type in [:submit, :change]))
      _ -> false
    end)
  end

  defp json_helper do
    """
    function jsonValue(response, path) {
      try {
        return response.json(path);
      } catch (_error) {
        return undefined;
      }
    }
    """
  end

  defp path_helper do
    """
    function urlPath(url) {
      return url.replace(/^[a-z]+:\\/\\/[^/?#]*/i, "").replace(/[?#].*$/, "") || "/";
    }
    const basePath = urlPath(baseURL).replace(/\\/$/, "");
    """
  end

  defp segment_helper do
    """
    function pathValue(value) {
      const text = String(value);
      if (text === "." || text === "..") throw new Error("A path value cannot be a dot segment.");
      return encodeURIComponent(text);
    }
    """
  end

  defp form_helper do
    """
    function formBody(fields) {
      return fields.map(([name, value]) => encodeURIComponent(name) + "=" + encodeURIComponent(String(value))).join("&");
    }
    """
  end

  defp header_helper do
    """
    function headerValue(response, name) {
      const key = Object.keys(response.headers).find((item) => item.toLowerCase() === name);
      return key === undefined ? undefined : response.headers[key];
    }
    """
  end

  defp css_helper do
    """
    function cssValue(response, selector, attribute) {
      if (!response.body) return undefined;
      const element = response.html().find(selector).first();
      if (element.size() === 0) return undefined;
      return attribute === undefined ? element.text().trim() : element.attr(attribute);
    }
    """
  end

  defp extract_helper do
    """
    function extracted(name, value) {
      if (value !== undefined && value !== null) return true;
      check(null, { ["extract " + name]: () => false });
      return false;
    }
    """
  end

  defp base_url do
    [
      "const baseURLPattern = new RegExp(",
      literal(Validator.base_url_pattern()),
      ", \"i\");\n",
      """
      const baseURLValue = __ENV.BASE_URL;
      if (!baseURLValue) {
        throw new Error("Set BASE_URL to an HTTP(S) URL before running this script.");
      }
      const baseURLMatch = baseURLPattern.exec(baseURLValue);
      if (!baseURLMatch || /[\\x00-\\x20\\x7f]|%(?![0-9a-f]{2})/i.test(baseURLValue) ||
          (baseURLMatch[1] && (Number(baseURLMatch[1]) < 1 || Number(baseURLMatch[1]) > 65535))) {
        throw new Error("BASE_URL must be an HTTP(S) URL with a host and optional path prefix.");
      }
      const baseURL = baseURLValue.replace(/\\/+$/, "");
      """
    ]
  end

  @doc false
  def describe(test) do
    with {:ok, normalized} <- Validator.normalize(test) do
      all = flatten(normalized.setup) ++ flatten(normalized.steps)

      {:ok,
       %{
         "kind" => "workload",
         "schema_version" => 1,
         "name" => test.name,
         "profile" => options(normalized.profile),
         "thresholds" => normalized.thresholds,
         "environment" => all |> environment() |> Map.keys() |> Enum.sort(),
         "setup" => outline(normalized.setup),
         "steps" => outline(normalized.steps)
       }}
    end
  end

  defp outline(steps) do
    Enum.map(steps, fn
      %{kind: :one_of, branches: branches} ->
        %{
          "operation" => "one_of",
          "flows" =>
            Enum.map(branches, fn {weight, steps} ->
              %{"weight" => weight, "steps" => outline(steps)}
            end)
        }

      step ->
        name = get_in(step, [:tags, "name"]) || step[:label] || step[:name]
        %{"operation" => Atom.to_string(step.kind), "name" => name}
    end)
  end

  defp environment(steps) do
    steps
    |> references()
    |> Enum.flat_map(fn
      %Env{name: name} -> [name]
      _ -> []
    end)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.with_index()
    |> Map.new()
  end

  defp env_declarations(env) when map_size(env) == 0, do: []

  defp env_declarations(env) do
    [
      """

      function requiredEnv(name) {
        if (!Object.prototype.hasOwnProperty.call(__ENV, name)) {
          throw new Error("Set the required environment variable " + name + ".");
        }
        const value = __ENV[name];
        if (/[\\x00-\\x08\\x0a-\\x1f\\x7f]/.test(value)) {
          throw new Error("Invalid characters in environment variable " + name + ".");
        }
        return value;
      }
      """,
      Enum.map(Enum.sort(env), fn {name, index} ->
        ["const env", Integer.to_string(index), " = requiredEnv(", literal(name), ");\n"]
      end)
    ]
  end

  defp emit(%{kind: :one_of} = step, env) do
    total = Enum.sum_by(step.branches, &elem(&1, 0))
    choice = "choice" <> step.id
    last = length(step.branches) - 1

    {branches, _} =
      step.branches
      |> Enum.with_index()
      |> Enum.map_reduce(0, fn {{weight, steps}, index}, sum ->
        sum = sum + weight

        # Text from users never contains a raw line break, so this only indents code.
        body =
          steps
          |> Enum.map(&emit(&1, env))
          |> IO.iodata_to_binary()
          |> String.replace(~r/^(?=.)/m, "  ")

        condition =
          if index == last, do: "{\n", else: "if (#{choice} < #{sum}) {\n"

        {[condition, body, "  }"], sum}
      end)

    [
      "  const #{choice} = Math.random() * #{total};\n  ",
      Enum.intersperse(branches, " else "),
      "\n"
    ]
  end

  defp emit(%{kind: :get} = step, env) do
    [
      "  const ",
      response(step.id),
      " = http.get(",
      url(step, env),
      ", ",
      params(step, env),
      ");\n"
    ]
  end

  defp emit(%{kind: kind} = step, env) when kind in @bodies do
    function = if kind == :delete, do: "del", else: Atom.to_string(kind)

    [
      "  const ",
      response(step.id),
      " = http.",
      function,
      "(",
      url(step, env),
      ", ",
      body(step.body, env),
      ", ",
      params(step, env),
      ");\n"
    ]
  end

  defp emit(%{kind: :check} = step, env) do
    conditions =
      Enum.map_intersperse(step.conditions, " && ", fn {key, value} ->
        condition(key, value, env)
      end)

    [
      "  check(",
      response(step.response),
      ", { [",
      literal(step.label),
      "]: (response) => ",
      conditions,
      " });\n"
    ]
  end

  defp emit(%{kind: :extract, name: name, source: [{kind, source}]} = step, _) do
    response = response(step.response)

    value =
      case {kind, source} do
        {:json, path} ->
          ["jsonValue(", response, ", ", literal(path), ")"]

        {:header, header} ->
          ["headerValue(", response, ", ", literal(String.downcase(header)), ")"]

        {:css, {selector, attribute}} ->
          ["cssValue(", response, ", ", literal(selector), ", ", literal(attribute), ")"]

        {:css, selector} ->
          ["cssValue(", response, ", ", literal(selector), ")"]
      end

    target = ["vars[", literal(name), "]"]

    [
      ["  ", target, " = ", value, ";\n"],
      ["  if (!extracted(", literal(name), ", ", target, ")) return;\n"]
    ]
  end

  defp emit(%{kind: :live} = step, env) do
    events =
      Enum.map(step.events, fn event -> ["\n      ", live_event(event, env), ","] end)

    [
      "  liveSession({\n",
      ["    name: ", literal(step.name), ",\n"],
      ["    url: ", url(step, env), ",\n"],
      ["    socketPath: ", literal("/" <> String.trim(step.socket_path, "/")), ",\n"],
      ["    timeout: ", literal(step.timeout), ",\n"],
      ["    headers: ", headers(step, env), ",\n"],
      ["    tags: ", js_value(step.tags), ",\n"],
      ["    events: [", events, if(events == [], do: "", else: "\n    "), "],\n"],
      "  });\n"
    ]
  end

  defp emit(%{kind: :channel} = step, env) do
    events = Enum.map(step.events, &["\n      ", channel_event(&1, env), ","])

    [
      "  channelSession({\n",
      ["    name: ", literal(step.name), ",\n"],
      ["    topic: ", text(step.topic, env), ",\n"],
      ["    socketPath: ", literal("/" <> String.trim(step.socket_path, "/")), ",\n"],
      ["    connect: ", fields(step.connect, env), ",\n"],
      ["    params: JSON.parse(", body({:json, step.params}, env), "),\n"],
      ["    timeout: ", literal(step.timeout), ",\n"],
      ["    headers: ", headers(step, env), ",\n"],
      ["    tags: ", js_value(step.tags), ",\n"],
      ["    events: [", events, if(events == [], do: "", else: "\n    "), "],\n"],
      "  });\n"
    ]
  end

  defp emit(%{kind: :sleep, seconds: {min, max}}, _) do
    ["  sleep(", literal(min), " + Math.random() * ", literal(max - min), ");\n"]
  end

  defp emit(%{kind: :sleep, seconds: seconds}, _) do
    ["  sleep(", literal(seconds), ");\n"]
  end

  defp response(id), do: ["response", id]

  defp url(%{path: %Template{parts: parts}}, env) do
    parts = if is_binary(hd(parts)), do: parts, else: ["/" | parts]

    parts
    |> Enum.with_index()
    |> Enum.map(fn
      {part, 0} -> literal("/" <> String.trim_leading(part, "/"))
      {part, _} when is_binary(part) -> literal(part)
      {part, _} -> ["pathValue(", reference(part, env), ")"]
    end)
    |> then(&Enum.intersperse(["baseURL" | &1], " + "))
  end

  defp url(step, _), do: ["baseURL + ", literal("/" <> String.trim_leading(step.path, "/"))]

  defp params(step, env),
    do: ["{ headers: ", headers(step, env), ", tags: ", js_value(step.tags), " }"]

  defp headers(step, env), do: fields(step.headers, env)

  defp fields(map, env) do
    fields =
      map
      |> Enum.sort()
      |> Enum.map_intersperse(", ", fn {key, value} ->
        ["[", literal(key), "]: ", text(value, env)]
      end)

    ["{", fields, "}"]
  end

  defp body(nil, _), do: "null"
  defp body({:body, value}, env), do: text(value, env)
  defp body({:form, form}, env), do: form(form, env)

  defp body({:json, value}, env) do
    value
    |> json()
    |> List.flatten()
    |> Enum.chunk_by(&is_struct/1)
    |> Enum.flat_map(fn
      [%_{} | _] = references ->
        Enum.map(references, &["JSON.stringify(", reference(&1, env), ")"])

      text ->
        [text |> IO.iodata_to_binary() |> literal()]
    end)
    |> Enum.intersperse(" + ")
  end

  defp form(form, env) do
    fields =
      for {name, values} <- Enum.sort(form), value <- List.wrap(values) do
        ["[", literal(name), ", ", reference(value, env), "]"]
      end

    ["formBody([", Enum.intersperse(fields, ", "), "])"]
  end

  defp live_event(%Event{type: :wait, value: seconds}, _),
    do: ["{ wait: ", literal(seconds), " }"]

  defp live_event(%Event{} = event, env) do
    fields =
      case event do
        %{type: :press, value: selector} ->
          ["press: ", literal(selector)]

        %{type: :upload, event: selector, value: {name, content}} ->
          content =
            case content do
              {:bytes, count} -> count
              content -> content
            end

          type = Keyword.get(event.options, :type, "application/octet-stream")

          [
            ["upload: ", literal(selector), ", filename: ", literal(name)],
            [", contentType: ", literal(type), ", content: ", literal(content)]
          ]

        %{type: :click, event: name, value: value} ->
          value = ["JSON.parse(", body({:json, value}, env), ")"]
          ["type: \"click\", event: ", literal(name), ", value: ", value]

        %{event: name, value: form} ->
          ["type: \"form\", event: ", literal(name), ", value: ", form(form, env)]
      end

    target =
      if event.options[:target], do: [", target: ", literal(event.options[:target])], else: []

    navigate =
      case event.options[:navigate] do
        nil -> []
        true -> ", navigate: true"
        path -> [", navigate: ", final_path(path)]
      end

    ["{ ", fields, target, navigate, expect(event, env), " }"]
  end

  defp channel_event(%ChannelEvent{type: :wait, value: seconds}, _),
    do: ["{ wait: ", literal(seconds), " }"]

  defp channel_event(%ChannelEvent{type: :await} = event, env),
    do: ["{ awaited: ", literal(event.event), expect(event, env), " }"]

  defp channel_event(%ChannelEvent{type: :push} = event, env) do
    [
      ["{ event: ", literal(event.event)],
      [", payload: JSON.parse(", body({:json, event.value}, env), ")"],
      [", reply: ", literal(Keyword.get(event.options, :reply, true))],
      expect(event, env),
      " }"
    ]
  end

  defp expect(event, env) do
    if event.options[:expect],
      do: [", expect: ", text(event.options[:expect], env)],
      else: []
  end

  defp condition(:status, status, _), do: ["response.status === ", literal(status)]

  defp condition(:body_contains, value, env) do
    [
      "typeof response.body === \"string\" && response.body.includes(",
      text(value, env),
      ")"
    ]
  end

  defp condition(:max_duration_ms, value, _),
    do: ["response.timings.duration <= ", literal(value)]

  defp condition(:path, path, _), do: ["urlPath(response.url) === ", final_path(path)]
  defp condition(:not_path, path, _), do: ["urlPath(response.url) !== ", final_path(path)]

  defp condition(:json, expected, env) do
    expected
    |> Enum.sort()
    |> Enum.map_intersperse(" && ", fn {path, value} ->
      ["jsonValue(response, ", literal(path), ") === ", reference(value, env)]
    end)
  end

  defp final_path(path) do
    [path | _] = String.split(path, "?", parts: 2)
    ["basePath + ", literal("/" <> String.trim_leading(path, "/"))]
  end

  # References that must become text, such as headers.
  defp text(%type{} = value, env) when type in [Var, Field],
    do: ["String(", reference(value, env), ")"]

  defp text(value, env), do: reference(value, env)

  defp reference(%Env{name: name}, env),
    do: ["env", Integer.to_string(Map.fetch!(env, name))]

  defp reference(%Var{name: name}, _), do: ["vars[", literal(name), "]"]

  defp reference(%Field{data: data, name: name}, _),
    do: ["rows[", literal(data), "][", literal(name), "]"]

  defp reference(%Template{parts: parts}, env),
    do: ["[", Enum.map_intersperse(parts, ", ", &reference(&1, env)), "].join(\"\")"]

  defp reference(value, _), do: literal(value)

  defp literal(value) do
    value
    |> JSON.encode!()
    |> String.replace("\u2028", "\\u2028")
    |> String.replace("\u2029", "\\u2029")
  end

  defp js_value(map) when is_map(map) do
    fields =
      map
      |> Enum.sort()
      |> Enum.map_intersperse(", ", fn {key, value} -> [js_key(key), ": ", js_value(value)] end)

    ["{", fields, "}"]
  end

  defp js_value(list) when is_list(list) do
    ["[", Enum.map_intersperse(list, ", ", &js_value/1), "]"]
  end

  defp js_value(value), do: literal(value)

  # A computed key keeps __proto__ an ordinary property in an object literal.
  defp js_key("__proto__"), do: "[\"__proto__\"]"
  defp js_key(key), do: literal(key)

  defp json(reference) when is_struct(reference), do: [reference]

  defp json(map) when is_map(map) do
    fields =
      map
      |> Enum.sort()
      |> Enum.map_intersperse(",", fn {key, value} -> [JSON.encode!(key), ":", json(value)] end)

    ["{", fields, "}"]
  end

  defp json(list) when is_list(list), do: ["[", Enum.map_intersperse(list, ",", &json/1), "]"]
  defp json(value), do: JSON.encode!(value)
end
