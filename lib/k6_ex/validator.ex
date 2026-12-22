defmodule K6Ex.Validator do
  @moduledoc false

  alias K6Ex.{Step, Test}
  alias K6Ex.Channel.Event, as: ChannelEvent
  alias K6Ex.LiveView.Event
  alias K6Ex.Test.{Env, Field, Template, Var}

  @type error :: %{path: [atom() | non_neg_integer() | String.t()], message: String.t()}

  @max_js_integer 9_007_199_254_740_991
  @max_duration 9_223_372_036_854_775_807
  @duration_part ~r/(\d{1,10})(?:\.(\d{1,3}))?(ms|h|m|s)/
  @duration_units %{
    "h" => 3_600_000_000_000,
    "m" => 60_000_000_000,
    "s" => 1_000_000_000,
    "ms" => 1_000_000
  }
  @base_url_pattern ~S"^https?://(?:[A-Za-z0-9._-]+|\[[0-9A-Fa-f:.]+\])(?::([0-9]+))?(?:/[^\s\\?#]*)?$"
  @base_url Regex.compile!(@base_url_pattern, "i")
  @unsafe_url_chars ~r/[\x00-\x20\x7f\\#]|\s/u
  @bad_percent ~r/%(?![0-9A-Fa-f]{2})/
  @header_name ~r/\A[!#$%&'*+.^_`|~0-9A-Za-z-]+\z/
  @env_name ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/

  @doc "Validates the test and returns ordered errors with zero-based field paths."
  @spec validate(term()) :: :ok | {:error, [error()]}
  def validate(test) do
    case normalize(test) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  @doc """
  Validates an HTTP(S) base URL with an optional path prefix.

  The URL must have a host and may specify a port from 1 through 65535.
  Credentials, queries and fragments are excluded.
  """
  @spec validate_base_url(term()) :: :ok | {:error, [error()]}
  def validate_base_url(url) do
    if valid_base_url?(url) do
      :ok
    else
      {:error,
       [error([:base_url], "expected an HTTP(S) URL with a host and optional path prefix")]}
    end
  end

  @doc false
  def base_url_pattern, do: @base_url_pattern

  @doc false
  @spec valid_vus?(term()) :: boolean()
  def valid_vus?(value), do: vus?(value, 1)

  @doc false
  @spec valid_constant_duration?(term()) :: boolean()
  def valid_constant_duration?(value), do: duration_errors(value, [], 1_000_000_000) == []

  @doc false
  @spec normalize(term()) :: {:ok, map()} | {:error, [error()]}
  def normalize(%Test{} = test) do
    name_errors = ensure(nonempty_text?(test.name), [:name], "expected a nonempty string")
    {profile, profile_errors} = profile(test.profiles)
    {thresholds, threshold_errors} = thresholds(test.thresholds)

    {data, data_errors} = data(test.data)
    scope = %{data: Map.new(data, &{&1.name, &1.fields}), vars: MapSet.new()}

    {defaults, default_errors} =
      request_options(:defaults, test.request_defaults, [:request_defaults], scope)

    # Data rows belong to an iteration, so setup cannot use them.
    {setup, setup_scope, setup_errors} =
      steps(test.setup, defaults, %{scope | data: %{}}, {[:setup], "Setup"})

    {steps, _, step_errors} =
      steps(test.steps, defaults, %{scope | vars: setup_scope.vars}, {[:steps], ""})

    case name_errors ++
           profile_errors ++
           threshold_errors ++
           data_errors ++
           default_errors ++ setup_errors ++ step_errors do
      [] ->
        {:ok, %{profile: profile, thresholds: thresholds, data: data, setup: setup, steps: steps}}

      errors ->
        {:error,
         Enum.map(errors, fn error ->
           source =
             Map.get(test.locations, Enum.take(error.path, 2)) ||
               Map.get(test.locations, Enum.take(error.path, 1))

           locate(error, source)
         end)}
    end
  end

  def normalize(_), do: {:error, [error([], "expected a K6Ex.Test")]}

  defp locate(error, nil), do: error
  defp locate(error, source), do: Map.put_new(error, :source, source)

  defp profile([{:constant, opts}]) do
    {opts, errors} = options(opts, [:vus, :duration], [:profile])
    vus = Map.get(opts, :vus)
    duration = Map.get(opts, :duration)

    {{"constant", vus, duration},
     errors ++
       ensure(vus?(vus, 1), [:profile, :vus], "expected a positive integer VU count") ++
       duration_errors(duration, [:profile, :duration], 1_000_000_000)}
  end

  defp profile([{:ramp, opts}]) do
    {opts, errors} = options(opts, [:start_vus, :stages], [:profile])
    start_vus = Map.get(opts, :start_vus, 1)
    {stages, stage_errors} = stages(Map.get(opts, :stages))

    active_errors =
      ensure(
        stage_errors != [] or start_vus != 0 or Enum.any?(stages, &(&1["target"] > 0)),
        [:profile, :stages],
        "expected at least one VU at the start or in a stage"
      )

    {{"ramp", start_vus, stages},
     errors ++
       ensure(
         vus?(start_vus, 0),
         [:profile, :start_vus],
         "expected a nonnegative integer VU count"
       ) ++
       stage_errors ++ active_errors}
  end

  defp profile([{:rate, opts}]) do
    {opts, errors} = options(opts, [:rate, :per, :duration, :start_vus, :max_vus], [:profile])
    per = Map.get(opts, :per, "1s")
    max_vus = Map.get(opts, :max_vus)
    start_vus = Map.get(opts, :start_vus, max_vus)

    vus_errors =
      if vus?(max_vus, 1),
        do:
          ensure(
            vus?(start_vus, 0) and start_vus <= max_vus,
            [:profile, :start_vus],
            "expected a VU count from zero through max_vus"
          ),
        else: [error([:profile, :max_vus], "expected a positive integer VU count")]

    {{"rate",
      %{
        "rate" => opts[:rate],
        "timeUnit" => per,
        "duration" => opts[:duration],
        "preAllocatedVUs" => start_vus,
        "maxVUs" => max_vus
      }},
     errors ++
       ensure(vus?(opts[:rate], 1), [:profile, :rate], "expected a positive integer rate") ++
       duration_errors(per, [:profile, :per]) ++
       duration_errors(opts[:duration], [:profile, :duration], 1_000_000_000) ++ vus_errors}
  end

  defp profile([{:iterations, opts}]) do
    {opts, errors} = options(opts, [:vus, :iterations], [:profile])
    vus = Map.get(opts, :vus, 1)
    iterations = Map.get(opts, :iterations)

    {{"iterations", vus, iterations},
     errors ++
       ensure(vus?(vus, 1), [:profile, :vus], "expected a positive integer VU count") ++
       ensure(
         vus?(iterations, 1) and (not vus?(vus, 1) or iterations >= vus),
         [:profile, :iterations],
         "expected a positive integer no smaller than the VU count"
       )}
  end

  defp profile(_), do: {nil, [error([:profile], "expected exactly one load profile")]}

  defp data(reversed) do
    {sets, {_, errors}} =
      reversed
      |> Enum.reverse()
      |> Enum.with_index()
      |> Enum.map_reduce({MapSet.new(), []}, fn {{name, rows, opts}, index}, {names, errors} ->
        path = [:data, index]
        {opts, option_errors} = options(opts, [:pick], path)
        pick = Map.get(opts, :pick, :sequential)
        {fields, row_errors} = rows(rows, path ++ [:rows])

        item_errors =
          ensure(nonempty_text?(name), path ++ [:name], "expected a nonempty string") ++
            ensure(name not in names, path ++ [:name], "duplicate data set name") ++
            option_errors ++
            ensure(
              pick in [:sequential, :random],
              path ++ [:pick],
              "expected :sequential or :random"
            ) ++ row_errors

        {%{name: name, rows: rows, pick: pick, fields: fields},
         {MapSet.put(names, name), [item_errors | errors]}}
      end)

    {sets, flatten_errors(errors)}
  end

  defp rows([first | _] = rows, path) when is_map(first) and not is_struct(first) do
    fields = first |> Map.keys() |> MapSet.new()

    valid =
      proper_list?(rows) and MapSet.size(fields) > 0 and Enum.all?(fields, &text?/1) and
        Enum.all?(rows, fn row ->
          is_map(row) and not is_struct(row) and MapSet.new(Map.keys(row)) == fields and
            Enum.all?(Map.values(row), &(is_nil(&1) or scalar?(&1)))
        end)

    {fields, ensure(valid, path, "expected maps with the same string keys and scalar values")}
  end

  defp rows(_, path), do: {MapSet.new(), [error(path, "expected a nonempty list of maps")]}

  defp stages(stages) do
    if stages != [] and proper_list?(stages) do
      validate_stages(stages)
    else
      {[], [error([:profile, :stages], "expected at least one stage in a list")]}
    end
  end

  defp validate_stages(stages) do
    {normalized, errors} =
      stages
      |> Enum.with_index()
      |> Enum.map_reduce([], fn {stage, index}, errors ->
        path = [:profile, :stages, index]
        {stage, stage_errors} = options(stage, [:duration, :target], path)
        duration = Map.get(stage, :duration)
        target = Map.get(stage, :target)

        stage_errors =
          stage_errors ++
            duration_errors(duration, path ++ [:duration]) ++
            ensure(vus?(target, 0), path ++ [:target], "expected a nonnegative integer VU count")

        {%{"duration" => duration, "target" => target}, [stage_errors | errors]}
      end)

    total =
      Enum.reduce(normalized, 0, fn stage, sum ->
        sum + (duration_ns(stage["duration"]) || 0)
      end)

    {normalized,
     flatten_errors(errors) ++
       ensure(
         total <= @max_duration,
         [:profile, :stages],
         "total stage duration exceeds the supported range"
       )}
  end

  defp thresholds(reversed) do
    {values, errors} =
      reversed
      |> Enum.reverse()
      |> Enum.with_index()
      |> Enum.reduce({%{}, []}, fn {{metric, expression}, index}, {values, errors} ->
        path = [:thresholds, index]

        item_errors =
          ensure(nonempty_text?(metric), path ++ [:metric], "expected a nonempty string") ++
            ensure(
              nonempty_text?(expression),
              path ++ [:expression],
              "expected a nonempty string"
            )

        {Map.update(values, metric, [expression], &[expression | &1]), [item_errors | errors]}
      end)

    {Map.new(values, fn {metric, values} -> {metric, Enum.reverse(values)} end),
     flatten_errors(errors)}
  end

  # `base` is the field path of the list and `prefix` keeps names in the script unique.
  defp steps(reversed, defaults, scope, {base, prefix}) do
    {steps, {_, scope, errors}} =
      reversed
      |> Enum.reverse()
      |> Enum.with_index()
      |> Enum.map_reduce({nil, scope, []}, fn {step, index}, {response, scope, errors} ->
        place = {base ++ [index], prefix <> Integer.to_string(index)}
        {normalized, response, step_errors} = step(step, place, response, defaults, scope)
        source = if is_struct(step, Step), do: step.source
        step_errors = Enum.map(step_errors, &locate(&1, source))
        {normalized, {response, define(step, scope), [step_errors | errors]}}
      end)

    {steps, scope, flatten_errors(errors)}
  end

  defp define(%Step{kind: :extract, value: name}, scope),
    do: update_in(scope.vars, &MapSet.put(&1, name))

  defp define(_, scope), do: scope

  defp step(%Step{kind: kind, value: path, options: opts}, {field, id}, _, defaults, scope)
       when kind in [:get, :post, :put, :patch, :delete] do
    {opts, errors} = request_options(kind, opts, field, scope)

    headers = Map.merge(defaults.headers, opts.headers)

    headers =
      case opts.body do
        {:json, _} -> Map.put(headers, "content-type", "application/json")
        {:form, _} -> Map.put(headers, "content-type", "application/x-www-form-urlencoded")
        _ -> headers
      end

    {%{
       kind: kind,
       id: id,
       path: path,
       headers: headers,
       tags: tags(defaults.tags, opts, request_name(kind, path)),
       body: opts.body
     }, id, path_errors(path, field ++ [:path], scope) ++ errors}
  end

  defp step(%Step{kind: :live, value: path, options: opts}, {field, _}, _, defaults, scope) do
    {opts, errors} = request_options(:live, opts, field, scope)
    raw = opts.raw
    events = Map.get(raw, :events, [])
    socket_path = Map.get(raw, :socket_path, "/live")
    timeout = Map.get(raw, :timeout, 10_000)
    name = opts.name || path_name(path)

    {%{
       kind: :live,
       path: path,
       name: name,
       headers: Map.merge(defaults.headers, opts.headers),
       tags: tags(defaults.tags, %{opts | name: name}, name),
       events: events,
       socket_path: socket_path,
       timeout: timeout
     }, nil,
     path_errors(path, field ++ [:path], scope) ++
       errors ++
       socket_errors(raw, "/live", field) ++
       events_errors(events, field ++ [:events], scope, &event_errors/3)}
  end

  defp step(%Step{kind: :check, value: label, options: conditions}, {path, _}, response, _, scope) do
    allowed = [:status, :body_contains, :json, :max_duration_ms, :path, :not_path]
    {opts, errors} = options(conditions, allowed, path)

    errors =
      if opts == %{} and errors == [],
        do: [error(path, "expected at least one check condition")],
        else: errors

    {%{kind: :check, label: label, conditions: Enum.sort(opts), response: response}, response,
     follows_response(response, path) ++
       ensure(text?(label), path ++ [:label], "expected a string") ++
       errors ++
       (opts
        |> Enum.sort()
        |> Enum.flat_map(fn {key, value} -> condition(key, value, path ++ [key], scope) end))}
  end

  defp step(%Step{kind: :extract, value: name, options: source}, {path, _}, response, _, _) do
    source_errors =
      case source do
        [json: value] -> ensure(nonempty_text?(value), path ++ [:json], "expected a JSON path")
        [header: value] -> header_name_errors(value, path ++ [:header])
        [css: {value, attribute}] -> css_errors([value, attribute], path ++ [:css])
        [css: value] -> css_errors([value], path ++ [:css])
        _ -> [error(path, "expected exactly one of :json, :header or :css")]
      end

    {%{kind: :extract, name: name, source: source, response: response}, response,
     follows_response(response, path) ++
       ensure(
         text?(name) and Regex.match?(@env_name, name),
         path ++ [:name],
         "expected a name with letters, digits and underscores"
       ) ++ source_errors}
  end

  defp step(%Step{kind: :sleep, value: seconds}, {path, _}, _, _, _) do
    valid? =
      case seconds do
        {min, max} -> valid_sleep?(min) and valid_sleep?(max) and min <= max
        seconds -> valid_sleep?(seconds)
      end

    {%{kind: :sleep, seconds: seconds}, nil,
     ensure(
       valid?,
       path ++ [:seconds],
       "expected finite nonnegative seconds, or {min, max}, within the supported duration"
     )}
  end

  defp step(%Step{kind: :channel, value: topic, options: opts}, {field, _}, _, defaults, scope) do
    {opts, errors} = request_options(:channel, opts, field, scope)
    raw = opts.raw
    connect = Map.get(raw, :connect, %{})
    params = Map.get(raw, :params, %{})
    events = Map.get(raw, :events, [])
    name = opts.name || path_name(topic)

    {%{
       kind: :channel,
       topic: topic,
       name: name,
       headers: Map.merge(defaults.headers, opts.headers),
       tags: tags(defaults.tags, %{opts | name: name}, name),
       connect: connect,
       params: params,
       events: events,
       socket_path: Map.get(raw, :socket_path, "/socket"),
       timeout: Map.get(raw, :timeout, 10_000)
     }, nil,
     text_errors(topic, field ++ [:topic], scope) ++
       errors ++
       form_errors(connect, field ++ [:connect], scope) ++
       object_errors(params, field ++ [:params], scope) ++
       socket_errors(raw, "/socket", field) ++
       events_errors(events, field ++ [:events], scope, &channel_event_errors/3)}
  end

  defp step(%Step{kind: :one_of, value: branches}, {path, id}, _, defaults, scope) do
    {branches, errors} =
      branches
      |> Enum.with_index()
      |> Enum.map_reduce([], fn {{weight, steps}, index}, errors ->
        field = path ++ [:flows, index]
        place = {field ++ [:steps], "#{id}_#{index}_"}
        {steps, _, step_errors} = steps(steps, defaults, scope, place)

        branch_errors =
          ensure(vus?(weight, 1), field ++ [:weight], "expected a positive integer weight") ++
            step_errors

        {{weight, steps}, [branch_errors | errors]}
      end)

    {%{kind: :one_of, id: id, branches: branches}, nil,
     ensure(branches != [], path, "expected at least one flow") ++ flatten_errors(errors)}
  end

  defp step(_, {path, _}, _, _, _), do: {nil, nil, [error(path, "unsupported step")]}

  defp socket_errors(raw, default, field) do
    socket_path = Map.get(raw, :socket_path, default)
    timeout = Map.get(raw, :timeout, 10_000)

    ensure(
      is_binary(socket_path) and valid_path?(socket_path),
      field ++ [:socket_path],
      "expected a relative path"
    ) ++ ensure(vus?(timeout, 1), field ++ [:timeout], "expected positive milliseconds")
  end

  defp object_errors(value, path, scope) do
    if is_map(value) and not is_struct(value),
      do: json_errors(value, path, scope),
      else: [error(path, "expected a string-keyed map")]
  end

  defp follows_response(response, path) do
    ensure(
      is_binary(response),
      path,
      "this step must follow a request, or a check or extraction of the same response"
    )
  end

  defp header_name_errors(name, path) do
    ensure(
      text?(name) and Regex.match?(@header_name, name),
      path,
      "expected an HTTP header name"
    )
  end

  defp css_errors(values, path) do
    ensure(
      Enum.all?(values, &nonempty_text?/1),
      path,
      "expected a CSS selector, or a selector and attribute name"
    )
  end

  defp condition(:status, value, path, _),
    do: ensure(status?(value), path, "expected an HTTP status from 100 through 599")

  defp condition(:body_contains, value, path, scope), do: text_errors(value, path, scope)

  defp condition(:max_duration_ms, value, path, _),
    do: ensure(is_number(value) and value > 0, path, "expected positive milliseconds")

  defp condition(key, value, path, _) when key in [:path, :not_path],
    do: ensure(is_binary(value) and valid_path?(value), path, "expected a relative HTTP path")

  defp condition(:json, map, path, scope)
       when is_map(map) and not is_struct(map) and map_size(map) > 0 do
    map
    |> Enum.sort()
    |> Enum.flat_map(fn {key, value} ->
      cond do
        not nonempty_text?(key) -> [error(path, "expected JSON paths as string keys")]
        is_nil(value) or scalar?(value) -> []
        true -> reference_errors(value, path ++ [key], scope, "expected a scalar or reference")
      end
    end)
  end

  defp condition(:json, _, path, _),
    do: [error(path, "expected a nonempty map of JSON paths to values")]

  defp events_errors(events, path, scope, check) do
    if proper_list?(events) do
      events
      |> Enum.with_index()
      |> Enum.flat_map(fn {event, index} -> check.(event, path ++ [index], scope) end)
    else
      [error(path, "expected a list of events")]
    end
  end

  defp event_errors(%Event{type: :wait, value: seconds}, path, _),
    do: ensure(valid_sleep?(seconds), path, "expected finite nonnegative seconds")

  defp event_errors(%Event{type: :press, value: selector, options: opts}, path, scope) do
    {opts, errors} = options(opts, [:expect, :navigate], path)

    css_errors([selector], path ++ [:selector]) ++
      errors ++ event_option_errors(opts, path, scope)
  end

  defp event_errors(
         %Event{type: :upload, event: selector, value: {name, content}, options: opts},
         path,
         scope
       ) do
    {opts, errors} = options(opts, [:expect, :type], path)

    valid_content? =
      case content do
        {:bytes, count} -> is_integer(count) and count in 1..1_000_000_000
        content -> nonempty_text?(content)
      end

    css_errors([selector], path ++ [:selector]) ++
      ensure(nonempty_text?(name), path ++ [:filename], "expected a file name") ++
      ensure(
        valid_content?,
        path ++ [:content],
        "expected a nonempty UTF-8 string or {:bytes, count}"
      ) ++
      ensure(text?(Map.get(opts, :type, "")), path ++ [:type], "expected a content type") ++
      errors ++ event_option_errors(opts, path, scope)
  end

  defp event_errors(%Event{type: type, event: event, value: value, options: opts}, path, scope)
       when type in [:click, :submit, :change] do
    {opts, errors} = options(opts, [:expect, :navigate, :target], path)

    value_errors =
      if type == :click,
        do: object_errors(value, path ++ [:value], scope),
        else: form_errors(value, path ++ [:form], scope)

    target_errors =
      if Map.has_key?(opts, :target), do: css_errors([opts.target], path ++ [:target]), else: []

    ensure(nonempty_text?(event), path ++ [:event], "expected an event name") ++
      errors ++ value_errors ++ target_errors ++ event_option_errors(opts, path, scope)
  end

  defp event_errors(_, path, _), do: [error(path, "expected a K6Ex.LiveView event")]

  defp event_option_errors(opts, path, scope) do
    navigate = Map.get(opts, :navigate, true)

    ensure(
      navigate == true or (is_binary(navigate) and valid_path?(navigate)),
      path ++ [:navigate],
      "expected a relative path or true"
    ) ++ expect_errors(opts, path, scope)
  end

  defp expect_errors(%{expect: expect}, path, scope),
    do: text_errors(expect, path ++ [:expect], scope)

  defp expect_errors(_, _, _), do: []

  defp channel_event_errors(%ChannelEvent{type: :wait, value: seconds}, path, _),
    do: ensure(valid_sleep?(seconds), path, "expected finite nonnegative seconds")

  defp channel_event_errors(%ChannelEvent{type: type} = event, path, scope) do
    allowed = if type == :push, do: [:expect, :reply], else: [:expect]
    {opts, errors} = options(event.options, allowed, path)

    payload_errors =
      if type == :push, do: object_errors(event.value, path ++ [:payload], scope), else: []

    ensure(nonempty_text?(event.event), path ++ [:event], "expected an event name") ++
      ensure(
        is_boolean(Map.get(opts, :reply, true)) and
          not (Map.has_key?(opts, :expect) and opts[:reply] == false),
        path ++ [:reply],
        "expected a boolean, and no :expect without a reply"
      ) ++ errors ++ payload_errors ++ expect_errors(opts, path, scope)
  end

  defp channel_event_errors(_, path, _), do: [error(path, "expected a K6Ex.Channel event")]

  defp request_options(kind, opts, path, scope) do
    bodies = if kind in [:post, :put, :patch, :delete], do: [:json, :form, :body], else: []

    keys =
      case kind do
        :defaults ->
          [:headers, :tags]

        :channel ->
          [:headers, :tags, :name, :events, :socket_path, :timeout, :params, :connect]

        :live ->
          [:headers, :tags, :name, :events, :socket_path, :timeout]

        _ ->
          [:headers, :tags, :name] ++ bodies
      end

    {opts, errors} = options(opts, keys, path)
    {headers, header_errors} = headers(Map.get(opts, :headers, %{}), path ++ [:headers], scope)
    {tags, tag_errors} = tags(Map.get(opts, :tags, %{}), path ++ [:tags])
    name = Map.get(opts, :name)

    name_errors =
      ensure(not Map.has_key?(opts, :name) or text?(name), path ++ [:name], "expected a string")

    {body, body_errors} =
      body(kind, Enum.filter(bodies, &Map.has_key?(opts, &1)), opts, path, scope)

    {%{headers: headers, tags: tags, name: name, body: body, raw: opts},
     errors ++ header_errors ++ tag_errors ++ name_errors ++ body_errors}
  end

  defp body(kind, [], _, path, _) when kind in [:post, :put, :patch],
    do: {nil, [error(path ++ [:json], "expected one of :json, :form or :body")]}

  defp body(_, [], _, _, _), do: {nil, []}

  defp body(_, [:json], %{json: value}, path, scope),
    do: {{:json, value}, json_errors(value, path ++ [:json], scope)}

  defp body(_, [:form], %{form: value}, path, scope),
    do: {{:form, value}, form_errors(value, path ++ [:form], scope)}

  defp body(_, [:body], %{body: value}, path, scope),
    do: {{:body, value}, text_errors(value, path ++ [:body], scope)}

  defp body(_, [_, second | _], _, path, _),
    do: {nil, [error(path ++ [second], "a request can have only one body")]}

  # By default k6 names a request after its full URL. That makes one series for
  # each dynamic path, and keeps runs on different ports from being compared.
  defp tags(defaults, opts, default_name) do
    tags = Map.merge(defaults, opts.tags)

    if is_nil(opts.name),
      do: Map.put_new(tags, "name", default_name),
      else: Map.put(tags, "name", opts.name)
  end

  defp request_name(kind, path) do
    [path | _] = path |> path_name() |> to_string() |> String.split("?", parts: 2)
    method = kind |> Atom.to_string() |> String.upcase()
    method <> " /" <> String.trim_leading(path, "/")
  end

  defp path_name(%Template{parts: parts}) when is_list(parts) do
    if proper_list?(parts) do
      Enum.map_join(parts, fn
        part when is_binary(part) -> part
        %{name: name} when is_binary(name) -> "{" <> name <> "}"
        _ -> ""
      end)
    end
  end

  defp path_name(path) when is_binary(path), do: path
  defp path_name(_), do: nil

  defp path_errors(%Template{parts: parts} = template, path, scope) do
    case reference_errors(template, path, scope, "expected a path template") do
      [] ->
        parts
        |> Enum.map_join(&if(is_binary(&1), do: &1, else: "x"))
        |> path_errors(path, scope)

      errors ->
        errors
    end
  end

  defp path_errors(value, path, _) do
    ensure(
      valid_path?(value),
      path,
      "expected a relative HTTP path without traversal or a fragment"
    )
  end

  defp text_errors(value, path, scope) do
    if text?(value),
      do: [],
      else: reference_errors(value, path, scope, "expected a string or reference")
  end

  defp form_errors(form, path, scope) when is_map(form) and not is_struct(form) do
    form
    |> Enum.sort()
    |> Enum.flat_map(fn {key, value} ->
      cond do
        not text?(key) ->
          [error(path, "expected string form field names")]

        proper_list?(value) ->
          Enum.flat_map(value, &form_value_errors(&1, path ++ [key], scope))

        true ->
          form_value_errors(value, path ++ [key], scope)
      end
    end)
  end

  defp form_errors(_, path, _), do: [error(path, "expected a string-keyed form map")]

  defp form_value_errors(value, path, scope) do
    if scalar?(value),
      do: [],
      else: reference_errors(value, path, scope, "expected a scalar, reference or list of these")
  end

  # Reports undefined references by field, and any other bad value for the whole body.
  defp json_errors(value, path, scope) do
    if json?(value),
      do: value |> references() |> Enum.flat_map(&reference_errors(&1, path, scope, "")),
      else: [error(path, "expected a JSON value with string object keys")]
  end

  @doc false
  # Returns every reference inside a value, including those inside templates.
  def references(%Template{} = template), do: [template]
  def references(%type{} = reference) when type in [Env, Var, Field], do: [reference]
  def references(map) when is_map(map), do: map |> Map.values() |> Enum.flat_map(&references/1)
  def references(list) when is_list(list), do: Enum.flat_map(list, &references/1)
  def references(_), do: []

  defp reference_errors(%Env{name: name}, path, _, _) do
    ensure(
      text?(name) and Regex.match?(@env_name, name),
      path,
      "expected a valid environment variable name"
    )
  end

  defp reference_errors(%Var{name: name}, path, scope, _) do
    ensure(name in scope.vars, path, "undefined value #{inspect(name)}, extract it earlier")
  end

  defp reference_errors(%Field{data: data, name: name}, path, scope, _) do
    case scope.data do
      %{^data => fields} ->
        ensure(name in fields, path, "data set #{inspect(data)} has no field #{inspect(name)}")

      _ ->
        [error(path, "undefined data set #{inspect(data)}")]
    end
  end

  defp reference_errors(%Template{parts: parts}, path, scope, _) do
    if parts != [] and proper_list?(parts) do
      Enum.flat_map(parts, fn
        %Template{} -> [error(path, "templates cannot be nested")]
        part -> text_errors(part, path, scope)
      end)
    else
      [error(path, "expected a nonempty list of template parts")]
    end
  end

  defp reference_errors(_, path, _, message), do: [error(path, message)]

  defp options(value, allowed, path) do
    if Keyword.keyword?(value) do
      {opts, errors} =
        Enum.reduce(value, {%{}, []}, fn {key, value}, {opts, errors} ->
          cond do
            key not in allowed ->
              {opts, [error(path ++ [key], "unsupported option") | errors]}

            Map.has_key?(opts, key) ->
              {opts, [error(path ++ [key], "duplicate option") | errors]}

            true ->
              {Map.put(opts, key, value), errors}
          end
        end)

      {opts, Enum.reverse(errors)}
    else
      {%{}, [error(path, "expected keyword options")]}
    end
  end

  defp headers(map, path, scope) when is_map(map) and not is_struct(map) do
    {headers, errors} =
      map
      |> Enum.sort()
      |> Enum.reduce({%{}, []}, fn {key, value}, {headers, errors} ->
        if text?(key) and Regex.match?(@header_name, key) do
          normalized = String.downcase(key)
          key_path = path ++ [key]

          item_errors =
            ensure(not Map.has_key?(headers, normalized), key_path, "duplicate header name") ++
              header_value_errors(value, key_path, scope)

          {Map.put(headers, normalized, value), [item_errors | errors]}
        else
          {headers, [[error(path, "expected an HTTP header name")] | errors]}
        end
      end)

    {headers, flatten_errors(errors)}
  end

  defp headers(_, path, _), do: {%{}, [error(path, "expected a string-keyed header map")]}

  defp header_value_errors(value, path, scope) when is_struct(value) do
    literal? =
      not is_struct(value, Template) or not proper_list?(value.parts) or
        Enum.all?(value.parts, &header_part?/1)

    ensure(literal?, path, "expected valid header characters") ++
      reference_errors(value, path, scope, "expected a string or reference")
  end

  defp header_value_errors(value, path, _),
    do:
      ensure(
        text?(value) and header_part?(value),
        path,
        "expected a valid header value or reference"
      )

  defp header_part?(value) when is_binary(value),
    do: String.valid?(value) and not Regex.match?(~r/[\x00-\x08\x0a-\x1f\x7f]/, value)

  defp header_part?(_), do: true

  defp tags(map, path) when is_map(map) and not is_struct(map) do
    errors =
      map
      |> Enum.sort()
      |> Enum.flat_map(fn {key, value} ->
        if text?(key) do
          ensure(text?(value), path ++ [key], "expected a string tag value")
        else
          [error(path, "expected string tag keys")]
        end
      end)

    {map, errors}
  end

  defp tags(_, path), do: {%{}, [error(path, "expected a string-keyed tag map")]}

  defp json?(%type{}) when type in [Env, Var, Field, Template], do: true
  defp json?(value) when is_binary(value), do: text?(value)
  defp json?(value) when is_number(value) or is_boolean(value) or is_nil(value), do: true
  defp json?(value) when is_list(value), do: proper_list?(value) and Enum.all?(value, &json?/1)

  defp json?(value) when is_map(value) and not is_struct(value) do
    Enum.all?(value, fn {key, field} -> text?(key) and json?(field) end)
  end

  defp json?(_), do: false

  defp proper_list?([]), do: true
  defp proper_list?([_ | tail]), do: proper_list?(tail)
  defp proper_list?(_), do: false

  defp valid_base_url?(url) do
    text?(url) and not Regex.match?(@unsafe_url_chars, url) and
      not Regex.match?(@bad_percent, url) and
      Regex.match?(@base_url, url) and
      match?({:ok, %URI{port: port}} when port in 1..65535, URI.new(url))
  end

  defp valid_path?(path) do
    nonempty_text?(path) and not String.starts_with?(path, "//") and
      not Regex.match?(@unsafe_url_chars, path) and not Regex.match?(@bad_percent, path) and
      valid_path_segments?(path)
  end

  defp valid_path_segments?(path) do
    [pathname | _] = String.split(path, "?", parts: 2)

    pathname != "" and not Regex.match?(~r/\A[A-Za-z][A-Za-z0-9+.-]*:/, pathname) and
      Enum.all?(String.split(pathname, "/"), &safe_segment?/1)
  end

  defp safe_segment?(segment) do
    cond do
      segment in [".", ".."] or String.contains?(segment, ["/", "\\"]) ->
        false

      not String.contains?(segment, "%") ->
        true

      true ->
        decoded = URI.decode(segment)
        decoded == segment or safe_segment?(decoded)
    end
  end

  defp scalar?(value), do: text?(value) or is_number(value) or is_boolean(value)
  defp status?(value), do: is_integer(value) and value in 100..599
  defp vus?(value, min), do: is_integer(value) and value in min..@max_js_integer

  defp valid_sleep?(value) do
    is_number(value) and value >= 0 and value < 9_223_372_036
  end

  defp duration_errors(duration, path, min \\ 1) do
    case duration_ns(duration) do
      nil -> [error(path, "expected a finite positive duration such as 250ms or 1m30s")]
      ns when ns < min -> [error(path, "expected a duration of at least one second")]
      _ -> []
    end
  end

  @doc false
  def duration_ns(duration) when is_binary(duration) do
    parts = Regex.scan(@duration_part, duration)
    matches = Enum.map(parts, &hd/1)

    if IO.iodata_to_binary(matches) == duration do
      total =
        Enum.reduce(parts, 0, fn [_, whole, fraction, unit], total ->
          scale = Map.fetch!(@duration_units, unit)
          milli = fraction |> String.pad_trailing(3, "0") |> String.to_integer()
          total + String.to_integer(whole) * scale + div(milli * scale, 1000)
        end)

      if total in 1..@max_duration, do: total
    end
  end

  def duration_ns(_), do: nil

  defp text?(value), do: is_binary(value) and String.valid?(value)
  defp nonempty_text?(value), do: text?(value) and String.trim(value) != ""

  defp flatten_errors(errors), do: errors |> Enum.reverse() |> Enum.concat()
  defp ensure(true, _path, _message), do: []
  defp ensure(false, path, message), do: [error(path, message)]
  defp error(path, message), do: %{path: path, message: message}
end
