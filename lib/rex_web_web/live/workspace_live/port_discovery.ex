defmodule RexWebWeb.WorkspaceLive.PortDiscovery do
  @moduledoc false
  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [start_async: 3]
  alias RexWeb.{Layout, WorkspaceController}

  def context(a) do
    {a.controller, a.selected_host_id, a.host_generation, a.host_revision, a.selected_session_id,
     Layout.focused_terminal_id(a.active_window)}
  end

  def refresh_if_changed(socket, previous) do
    if context(socket.assigns) == previous do
      socket
    else
      socket = assign(socket, :detected_ports, [])
      if socket.assigns.active_panel == :forwards, do: refresh(socket), else: socket
    end
  end

  def refresh(socket) do
    {ctrl, _, _, _, _, bid} = key = context(socket.assigns)

    if is_pid(ctrl) and is_binary(bid) do
      start_async(socket, {:load_detected_ports, key}, fn ->
        WorkspaceController.terminal_ports(ctrl, bid)
      end)
    else
      assign(socket, :detected_ports, [])
    end
  end

  def complete(socket, key, result) do
    if key == context(socket.assigns) do
      ports =
        case result do
          {:ok, {:ok, ports}} when is_list(ports) -> ports
          _ -> []
        end

      assign(socket, :detected_ports, ports)
    else
      socket
    end
  end
end
