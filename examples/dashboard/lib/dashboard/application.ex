defmodule Dashboard.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_, _) do
    children = [{Phoenix.PubSub, name: Dashboard.PubSub}, DashboardWeb.Endpoint]
    Supervisor.start_link(children, strategy: :one_for_one, name: Dashboard.Supervisor)
  end
end
