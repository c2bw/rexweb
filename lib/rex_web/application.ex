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
      token_usage()
    ]

    opts = [strategy: :rest_for_one, name: RexWeb.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # With a supervisor of its own, because too many crashes in a row end the supervisor
  # above. Here they end only this one, and as it is transient, usage then stays off.
  defp token_usage do
    children = [RexWeb.TokenUsage.Service]
    start = {Supervisor, :start_link, [children, [strategy: :one_for_one]]}
    %{id: RexWeb.TokenUsage, start: start, type: :supervisor, restart: :transient}
  end

  @impl true
  def config_change(changed, _new, removed) do
    RexWebWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
