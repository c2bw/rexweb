defmodule RexWeb.TerminalSupervisor do
  @moduledoc """
  DynamicSupervisor owning per-socket `RexWeb.TerminalBridge` processes.
  """

  use DynamicSupervisor

  def start_link(opts \\ []) do
    DynamicSupervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def start_bridge(opts) do
    spec = %{
      id: RexWeb.TerminalBridge,
      start: {RexWeb.TerminalBridge, :start_link, [opts]},
      restart: :temporary
    }

    DynamicSupervisor.start_child(__MODULE__, spec)
  end

  def active_count do
    DynamicSupervisor.count_children(__MODULE__).active
  end

  @impl true
  def init(_opts) do
    DynamicSupervisor.init(strategy: :one_for_one)
  end
end
