defmodule K6Ex.LiveView do
  @moduledoc """
  Events for a `K6Ex.live/3` step.

  A step loads the page over HTTP, joins its LiveView over a WebSocket with the
  same cookies, and sends each event after the previous one is answered. Values
  may contain references such as `K6Ex.var/1`.

      K6Ex.live(test, "/products",
        name: "products",
        events: [
          K6Ex.LiveView.change("search", %{"query" => "lamp"}, expect: "Desk lamp"),
          K6Ex.LiveView.press("#product-1 button", expect: "Added"),
          K6Ex.LiveView.wait(0.5),
          K6Ex.LiveView.press("a#checkout", navigate: "/checkout"),
          K6Ex.LiveView.submit("order", %{"order[name]" => "Ada"}, expect: "Thank you")
        ]
      )

  Options of every event but `wait/1`:

    * `:expect` - waits until the page contains this text, also when it arrives
      later, as with async assigns
    * `:navigate` - the path the event must lead to, or `true` for any path. The
      following events run on the new page. Without it, leaving the page is a
      failure, so a redirect to a login page cannot go unnoticed

  `click/3`, `submit/3` and `change/3` also take `:target`, a CSS selector inside
  the component that handles the event, like `phx-target`.

  k6 keeps the page up to date, which takes processor time on its machine. An event
  with `:expect` cost about 1 ms on a page with 100 rows and 10 ms with 1,000, and
  `press/2` two to three times that. The reported durations leave this work out, but
  a busy k6 measures late. On large pages, use fewer of them at high load.

  Client hooks and other JavaScript do not run. External uploads are not
  supported. Of a stream, only the items sent last are part of the page.
  """

  defmodule Event do
    @moduledoc false
    @enforce_keys [:type, :event, :value]
    defstruct [:type, :event, :value, options: []]
  end

  @typedoc "An event, made by the functions below."
  @type event :: %Event{}

  @doc "Sends a `phx-click` event with its `phx-value-*` map."
  @spec click(String.t(), map(), keyword()) :: event()
  def click(event, value \\ %{}, options \\ []),
    do: %Event{type: :click, event: event, value: value, options: options}

  @doc "Sends a `phx-submit` event with form fields."
  @spec submit(String.t(), map(), keyword()) :: event()
  def submit(event, form \\ %{}, options \\ []),
    do: %Event{type: :submit, event: event, value: form, options: options}

  @doc "Sends a `phx-change` event with form fields."
  @spec change(String.t(), map(), keyword()) :: event()
  def change(event, form \\ %{}, options \\ []),
    do: %Event{type: :change, event: event, value: form, options: options}

  @doc """
  Clicks an element of the current page, found by CSS selector.

  Reads its `phx-click`, `phx-value-*` and `phx-target`, a `JS.push`,
  `JS.navigate` or `JS.patch` command, or a `<.link>` with `navigate` or `patch`.
  """
  @spec press(String.t(), keyword()) :: event()
  def press(selector, options \\ []),
    do: %Event{type: :press, event: nil, value: selector, options: options}

  @doc """
  Uploads a file to the `<.live_file_input>` found by CSS selector.

  The content is a string, or `{:bytes, count}` for filler. Set `:type` to the
  content type, `"application/octet-stream"` by default. Follow it with the
  `submit/3` that consumes the upload.
  """
  @spec upload(String.t(), String.t(), String.t() | {:bytes, pos_integer()}, keyword()) ::
          event()
  def upload(selector, filename, content, options \\ []),
    do: %Event{type: :upload, event: selector, value: {filename, content}, options: options}

  @doc "Keeps the connection open for a number of seconds before the next event."
  @spec wait(number()) :: event()
  def wait(seconds), do: %Event{type: :wait, event: nil, value: seconds}
end
