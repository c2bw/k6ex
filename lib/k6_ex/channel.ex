defmodule K6Ex.Channel do
  @moduledoc """
  Events for a `K6Ex.channel/3` step, which joins a Phoenix channel.

      K6Ex.channel(test, "room:lobby",
        connect: %{"token" => K6Ex.var("token")},
        events: [
          K6Ex.Channel.push("new_message", %{"body" => "hello"}),
          K6Ex.Channel.await("new_message", expect: "hello"),
          K6Ex.Channel.wait(1)
        ]
      )
  """

  defmodule Event do
    @moduledoc false
    @enforce_keys [:type, :event, :value]
    defstruct [:type, :event, :value, options: []]
  end

  @typedoc "An event, made by the functions below."
  @type event :: %Event{}

  @doc """
  Pushes a message and waits for its reply.

  Options: `:expect`, text that the reply must contain, and `reply: false` for a
  channel that does not reply to this event.
  """
  @spec push(String.t(), map(), keyword()) :: event()
  def push(event, payload \\ %{}, options \\ []),
    do: %Event{type: :push, event: event, value: payload, options: options}

  @doc "Waits for a message from the server, with text `:expect` in its payload if given."
  @spec await(String.t(), keyword()) :: event()
  def await(event, options \\ []),
    do: %Event{type: :await, event: event, value: nil, options: options}

  @doc "Stays in the channel for a number of seconds."
  @spec wait(number()) :: event()
  def wait(seconds), do: %Event{type: :wait, event: nil, value: seconds}
end
