defmodule RexWeb.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      RexWebWeb.Telemetry,
      {Phoenix.PubSub, name: RexWeb.PubSub},
      RexWeb.Auth,
      RexWeb.HostRegistry,
      RexWeb.SSH.Manager,
      RexWeb.Activity.Service,
      RexWeb.Transfers.Manager,
      RexWeb.Forwards.Manager,
      RexWeb.TerminalSupervisor,
      RexWebWeb.Endpoint,
      # Last, because after a crash the supervisor restarts everything that comes later, and
      # usage must never take terminals or the web server down.
      RexWeb.TokenUsage.Keeper
    ]

    opts = [strategy: :rest_for_one, name: RexWeb.Supervisor]
    Supervisor.start_link(children, opts)
  end

  @impl true
  def config_change(changed, _new, removed) do
    RexWebWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
