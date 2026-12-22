defmodule DashboardWeb.Async do
  @moduledoc """
  Runs queries outside of the LiveView process.

  A result is in `@results` under its key, as `:loading`, `{:ok, value}` or `{:error, message}`. A new query with
  the same key stops the one before it. Leaving the page stops them all, because the tasks are
  linked to the page. Stopped queries release their files.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [cancel_async: 2, start_async: 3]

  def load(socket, key, fun) do
    results = Map.put(socket.assigns[:results] || %{}, key, :loading)
    socket |> cancel_async(key) |> assign(:results, results) |> start_async(key, fun)
  end

  def store(socket, key, result) do
    case result do
      # A newer query replaced this one.
      {:exit, {:shutdown, :cancel}} ->
        socket

      {:ok, {:ok, value}} ->
        put(socket, key, {:ok, value})

      {:ok, {:error, %{__exception__: true} = error}} ->
        put(socket, key, {:error, Exception.message(error)})

      {:exit, _} ->
        put(socket, key, {:error, "The query stopped unexpectedly. See the log of the dashboard"})
    end
  end

  defp put(socket, key, value),
    do: assign(socket, :results, Map.put(socket.assigns.results, key, value))
end
