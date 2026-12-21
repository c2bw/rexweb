defmodule RexWebWeb.PortDiscoveryTest do
  use ExUnit.Case, async: true
  alias RexWebWeb.WorkspaceLive.PortDiscovery

  test "old successes and failures cannot overwrite the current terminal's ports" do
    assigns = %{
      __changed__: %{},
      controller: self(),
      selected_host_id: "one",
      host_revision: 1,
      host_generation: 1,
      selected_session_id: "s",
      active_window: %{terminal_ids: ["a"]},
      detected_ports: [80],
      active_panel: nil
    }

    socket = %Phoenix.LiveView.Socket{assigns: assigns}
    key = PortDiscovery.context(assigns)

    assert PortDiscovery.complete(socket, key, {:ok, {:ok, [443]}}).assigns.detected_ports == [
             443
           ]

    for change <- [
          %{selected_host_id: "two"},
          %{host_generation: 2},
          %{host_revision: 2},
          %{selected_session_id: "t"},
          %{active_window: %{terminal_ids: ["b"]}}
        ] do
      current = %{socket | assigns: Map.merge(assigns, change)}
      assert PortDiscovery.complete(current, key, {:ok, {:ok, [443]}}) == current
      assert PortDiscovery.complete(current, key, {:exit, :timeout}) == current
      assert PortDiscovery.refresh_if_changed(current, key).assigns.detected_ports == []
    end
  end
end
