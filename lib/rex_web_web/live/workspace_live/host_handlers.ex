defmodule RexWebWeb.WorkspaceLive.HostHandlers do
  @moduledoc false

  import Phoenix.Component, only: [assign: 3, to_form: 2]
  import Phoenix.LiveView, only: [start_async: 3]

  alias RexWeb.SSH.Manager, as: SSHManager
  alias RexWeb.{HostProfile, HostRegistry, WorkspaceController}
  alias RexWebWeb.WorkspaceLive.TokenUsageHandlers

  @events [
    "open_add_host_form",
    "open_edit_host_form",
    "close_host_form",
    "change_host_form_kind",
    "save_host_profile",
    "remove_host_profile",
    "set_default_host",
    "test_host_connection",
    "approve_ssh_host_key",
    "pin_rex_host_id",
    "reset_ssh_trust",
    "connect_ssh_host",
    "disconnect_ssh_host"
  ]

  def events, do: @events

  def blank_host_form(kind \\ "ssh") do
    to_form(
      %{
        "id" => "",
        "name" => "",
        "kind" => kind,
        "socket_path" => "",
        "expected_host_id" => "",
        "ssh_host" => "",
        "ssh_user" => "",
        "ssh_port" => "22",
        "remote_socket_path" => "",
        "identity_file" => "",
        "known_hosts_path" => "",
        "use_ssh_agent" => "false"
      },
      as: :host
    )
  end

  def safe_ssh_statuses do
    if Process.whereis(SSHManager) do
      SSHManager.all_statuses()
    else
      %{}
    end
  end

  def handle_event("open_add_host_form", _params, socket) do
    {:noreply,
     socket
     |> assign(:host_form_open, true)
     |> assign(:host_form_editing_id, nil)
     |> assign(:host_form_editing_revision, nil)
     |> assign(:host_form_kind, "ssh")
     |> assign(:host_form, blank_host_form("ssh"))
     |> TokenUsageHandlers.reset()
     |> assign(:panel_error, nil)
     |> assign(:panel_notice, nil)}
  end

  def handle_event("open_edit_host_form", %{"host_id" => host_id}, socket)
      when is_binary(host_id) do
    case HostRegistry.fetch(host_id) do
      {:ok, profile} ->
        kind_str = Atom.to_string(profile.kind)

        # Browser-safe fields only: never pre-fill server-side socket_path,
        # identity_file, known_hosts_path, or remote_socket_path.
        form =
          to_form(
            %{
              "id" => profile.id,
              "name" => profile.name,
              "kind" => kind_str,
              "socket_path" => "",
              "expected_host_id" => "",
              "ssh_host" => profile.ssh_host || "",
              "ssh_user" => profile.ssh_user || "",
              "ssh_port" => Integer.to_string(profile.ssh_port || 22),
              "remote_socket_path" => "",
              "identity_file" => "",
              "known_hosts_path" => "",
              "use_ssh_agent" => if(profile.use_ssh_agent, do: "true", else: "false")
            },
            as: :host
          )

        {:noreply,
         socket
         |> assign(:host_form_open, true)
         |> assign(:host_form_editing_id, profile.id)
         |> assign(:host_form_editing_revision, profile.revision)
         |> assign(:host_form_kind, kind_str)
         |> assign(:host_form, form)
         |> TokenUsageHandlers.reset(profile.id)
         |> assign(:panel_error, nil)
         |> assign(:panel_notice, nil)}

      {:error, _} ->
        {:noreply, assign(socket, :panel_error, "Host '#{host_id}' not found.")}
    end
  end

  def handle_event("close_host_form", _params, socket),
    do: {:noreply, socket |> close_form() |> assign(:panel_error, nil)}

  def handle_event("change_host_form_kind", %{"host" => params} = event, socket)
      when is_map(params) do
    {usage, params} = TokenUsageHandlers.split(params)
    kind = Map.get(params, "kind", socket.assigns.host_form_kind)
    kind_changed? = kind != socket.assigns.host_form_kind

    {:noreply,
     socket
     |> TokenUsageHandlers.change(usage, event["_target"], kind_changed?)
     |> assign(:host_form_kind, kind)
     |> assign(:host_form, to_form(params, as: :host))}
  end

  # The form was closed while this was on its way, as after a removal in another tab. Saving
  # would add the host again.
  def handle_event("save_host_profile", _params, %{assigns: %{host_form_open: false}} = socket),
    do: {:noreply, socket}

  # The Test button of the usage fields sends the form too.
  def handle_event("save_host_profile", %{"host" => params, "test_token_flow" => _}, socket)
      when is_map(params) do
    {usage, params} = TokenUsageHandlers.split(params)

    {:noreply,
     socket
     |> assign(:host_form, to_form(params, as: :host))
     |> TokenUsageHandlers.test(usage)}
  end

  def handle_event("save_host_profile", %{"host" => params}, socket) when is_map(params) do
    {usage, params} = TokenUsageHandlers.split(params)
    editing_id = socket.assigns.host_form_editing_id
    editing_rev = socket.assigns.host_form_editing_revision

    merged =
      case editing_id && HostRegistry.fetch(editing_id) do
        {:ok, existing} ->
          %{
            "id" => existing.id,
            "name" => Map.get(params, "name", existing.name),
            "kind" => Map.get(params, "kind", Atom.to_string(existing.kind)),
            "enabled" => existing.enabled?,
            "socket_path" => keep_existing_if_blank(params["socket_path"], existing.socket_path),
            "expected_host_id" =>
              keep_or_clear(
                params["expected_host_id"],
                existing.expected_host_id,
                params["clear_expected_host_id"]
              ),
            "ssh_host" => Map.get(params, "ssh_host", existing.ssh_host),
            "ssh_user" => Map.get(params, "ssh_user", existing.ssh_user),
            "ssh_port" => Map.get(params, "ssh_port", existing.ssh_port),
            "remote_socket_path" =>
              keep_or_clear(
                params["remote_socket_path"],
                existing.remote_socket_path,
                params["clear_remote_socket_path"]
              ),
            "identity_file" =>
              keep_or_clear(
                params["identity_file"],
                existing.identity_file,
                params["clear_identity_file"]
              ),
            "known_hosts_path" =>
              keep_existing_if_blank(params["known_hosts_path"], existing.known_hosts_path),
            "use_ssh_agent" => Map.get(params, "use_ssh_agent") in ["true", true]
          }

        _ ->
          Map.put(params, "use_ssh_agent", Map.get(params, "use_ssh_agent") in ["true", true])
      end

    with {:ok, usage_attrs} <-
           TokenUsageHandlers.save_attrs(socket.assigns.token_usage_form, usage),
         {:ok, profile} <- HostRegistry.save_host(merged, editing_rev, usage_attrs) do
      {:noreply,
       socket
       |> assign(:hosts, HostRegistry.list_public())
       |> assign(:ssh_statuses, safe_ssh_statuses())
       |> close_form()
       |> assign(:panel_error, nil)
       |> assign(:host_test_results, Map.delete(socket.assigns.host_test_results, profile.id))
       |> assign(:panel_notice, "Saved host '#{profile.name}'.")}
    else
      {:error, reason} ->
        {usage_error?, socket} = TokenUsageHandlers.save_failed(socket, usage, reason)

        error =
          cond do
            usage_error? ->
              "Nothing was saved. Check the token usage fields."

            reason == :host_reconfigured ->
              "This host was changed or removed meanwhile. Nothing was saved. Open it again."

            true ->
              format_host_error(reason)
          end

        {:noreply,
         socket
         |> assign(:host_form, to_form(params, as: :host))
         |> assign(:panel_error, error)
         |> assign(:panel_notice, nil)}
    end
  end

  def handle_event("remove_host_profile", %{"host_id" => host_id}, socket)
      when is_binary(host_id) do
    case HostRegistry.remove_profile(host_id) do
      :ok ->
        socket =
          if socket.assigns.host_form_editing_id == host_id, do: close_form(socket), else: socket

        {:noreply,
         socket
         |> assign(:hosts, HostRegistry.list_public())
         |> assign(:ssh_statuses, safe_ssh_statuses())
         |> assign(:host_test_results, Map.delete(socket.assigns.host_test_results, host_id))
         |> assign(:panel_error, nil)
         |> assign(:panel_notice, "Removed host '#{host_id}'.")}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:panel_error, format_host_error(reason))
         |> assign(:panel_notice, nil)}
    end
  end

  def handle_event("set_default_host", %{"host_id" => host_id}, socket)
      when is_binary(host_id) do
    case HostRegistry.set_default_host(host_id) do
      :ok ->
        {:noreply,
         socket
         |> assign(:hosts, HostRegistry.list_public())
         |> assign(:panel_error, nil)
         |> assign(:panel_notice, "Default host set to '#{host_id}'.")}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:panel_error, format_host_error(reason))
         |> assign(:panel_notice, nil)}
    end
  end

  def handle_event("test_host_connection", %{"host_id" => host_id}, socket)
      when is_binary(host_id) do
    {:noreply,
     socket
     |> assign(:panel_error, nil)
     |> assign(:panel_notice, "Testing connection to '#{host_id}'…")
     |> start_async({:test_host_connection, host_id}, fn -> SSHManager.test_host(host_id) end)}
  end

  def handle_event("approve_ssh_host_key", %{"host_id" => host_id}, socket)
      when is_binary(host_id) do
    case Map.get(socket.assigns.host_test_results, host_id) do
      %{status: :pending_host_key, key_info: key_info} ->
        case SSHManager.approve_host_key(host_id, key_info) do
          :ok ->
            {:noreply,
             socket
             |> assign(:host_test_results, Map.delete(socket.assigns.host_test_results, host_id))
             |> assign(:panel_error, nil)
             |> assign(
               :panel_notice,
               "Approved SSH host key for '#{host_id}'. Click Test or Connect to continue."
             )}

          {:error, reason} ->
            {:noreply, assign(socket, :panel_error, format_host_error(reason))}
        end

      _ ->
        {:noreply,
         assign(socket, :panel_error, "No pending SSH host key to approve for '#{host_id}'.")}
    end
  end

  def handle_event(
        "pin_rex_host_id",
        %{"host_id" => host_id, "observed_host_id" => observed_id},
        socket
      )
      when is_binary(host_id) and is_binary(observed_id) do
    with %{status: :ok, observed_host_id: ^observed_id, revision: revision} <-
           Map.get(socket.assigns.host_test_results, host_id),
         {:ok, %{revision: ^revision} = existing} <- HostRegistry.fetch(host_id),
         updated <-
           existing
           |> HostProfile.to_storage_map()
           |> then(fn m ->
             Map.merge(m.config, %{
               "id" => existing.id,
               "name" => existing.name,
               "kind" => Atom.to_string(existing.kind),
               "enabled" => existing.enabled?,
               "expected_host_id" => observed_id
             })
           end),
         {:ok, _} <- HostRegistry.put_profile_if_current(updated, revision) do
      {:noreply,
       socket
       |> assign(:hosts, HostRegistry.list_public())
       |> assign(:panel_error, nil)
       |> assign(:host_test_results, Map.delete(socket.assigns.host_test_results, host_id))
       |> assign(:panel_notice, "Pinned Rex host identity for '#{host_id}'.")}
    else
      _ ->
        {:noreply,
         assign(
           socket,
           :panel_error,
           "Unable to pin Rex host identity; re-run Test Connection first."
         )}
    end
  end

  def handle_event("reset_ssh_trust", %{"host_id" => host_id}, socket) when is_binary(host_id) do
    case SSHManager.reset_host_trust(host_id) do
      :ok ->
        {:noreply,
         socket
         |> assign(:ssh_statuses, safe_ssh_statuses())
         |> assign(:host_test_results, Map.delete(socket.assigns.host_test_results, host_id))
         |> assign(:panel_error, nil)
         |> assign(:panel_notice, "Reset SSH host-key trust for '#{host_id}'.")}

      {:error, reason} ->
        {:noreply, assign(socket, :panel_error, format_host_error(reason))}
    end
  end

  def handle_event("connect_ssh_host", %{"host_id" => host_id}, socket) when is_binary(host_id) do
    {:noreply,
     socket
     |> assign(:panel_error, nil)
     |> assign(:panel_notice, "Connecting SSH tunnel for '#{host_id}'…")
     |> start_async({:connect_ssh_host, host_id}, fn -> SSHManager.ensure_tunnel(host_id) end)}
  end

  def handle_event("disconnect_ssh_host", %{"host_id" => host_id}, socket)
      when is_binary(host_id) do
    result =
      if Process.whereis(SSHManager) do
        try do
          SSHManager.disconnect(host_id)
        catch
          :exit, _ -> {:error, :ssh_manager_unavailable}
        end
      else
        {:error, :ssh_manager_unavailable}
      end

    case result do
      :ok ->
        {:noreply,
         socket
         |> assign(:ssh_statuses, safe_ssh_statuses())
         |> assign(:panel_error, nil)
         |> assign(:panel_notice, "Disconnected SSH tunnel for '#{host_id}'.")}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:ssh_statuses, safe_ssh_statuses())
         |> assign(:panel_error, format_host_error(reason))
         |> assign(:panel_notice, nil)}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @doc "Closes the form if its host is gone from `:hosts`, as after a removal in another tab."
  def close_removed_form(socket) do
    id = socket.assigns.host_form_editing_id

    if is_nil(id) or Enum.any?(socket.assigns.hosts, &(&1.id == id)) do
      socket
    else
      socket = close_form(socket)

      # The other panels show the same assign.
      if socket.assigns.active_panel == :activity do
        socket
        |> assign(:panel_error, "Host '#{id}' was removed, so its form was closed.")
        |> assign(:panel_notice, nil)
      else
        socket
      end
    end
  end

  defp close_form(socket) do
    socket
    |> assign(:host_form_open, false)
    |> assign(:host_form_editing_id, nil)
    |> assign(:host_form_editing_revision, nil)
    |> TokenUsageHandlers.reset()
  end

  def handle_async({:test_host_connection, host_id}, {:ok, outcome}, socket) do
    result =
      case outcome do
        {:ok, info} ->
          Map.put(info, :status, :ok)

        {:pending_host_key, key_info} ->
          %{status: :pending_host_key, key_info: key_info}

        {:error, reason} ->
          %{status: :error, message: format_host_error(reason)}
      end

    socket =
      socket
      |> assign(:hosts, HostRegistry.list_public())
      |> assign(:ssh_statuses, safe_ssh_statuses())
      |> assign(:host_test_results, Map.put(socket.assigns.host_test_results, host_id, result))

    socket =
      if socket.assigns.active_panel == :activity do
        socket |> assign(:panel_notice, nil) |> assign(:panel_error, nil)
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_async({:test_host_connection, host_id}, {:exit, reason}, socket) do
    result = %{status: :error, message: format_host_error(reason)}

    socket =
      socket
      |> assign(:hosts, HostRegistry.list_public())
      |> assign(:ssh_statuses, safe_ssh_statuses())
      |> assign(:host_test_results, Map.put(socket.assigns.host_test_results, host_id, result))

    socket =
      if socket.assigns.active_panel == :activity do
        socket |> assign(:panel_notice, nil) |> assign(:panel_error, nil)
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_async({:connect_ssh_host, host_id}, {:ok, {:ok, _local_sock}}, socket) do
    if socket.assigns.selected_host_id == host_id && socket.assigns.controller do
      _ = WorkspaceController.refresh(socket.assigns.controller)
    end

    socket = assign(socket, :ssh_statuses, safe_ssh_statuses())

    socket =
      if socket.assigns.active_panel == :activity do
        socket
        |> assign(:panel_error, nil)
        |> assign(:panel_notice, "Connected SSH tunnel for '#{host_id}'.")
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_async({:connect_ssh_host, _host_id}, {:ok, {:error, reason}}, socket) do
    socket = assign(socket, :ssh_statuses, safe_ssh_statuses())

    socket =
      if socket.assigns.active_panel == :activity do
        socket
        |> assign(:panel_error, format_host_error(reason))
        |> assign(:panel_notice, nil)
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_async({:connect_ssh_host, _host_id}, {:exit, reason}, socket) do
    socket = assign(socket, :ssh_statuses, safe_ssh_statuses())

    socket =
      if socket.assigns.active_panel == :activity do
        socket
        |> assign(:panel_error, format_host_error(reason))
        |> assign(:panel_notice, nil)
      else
        socket
      end

    {:noreply, socket}
  end

  def format_host_error(:private_key_not_allowed_in_profile),
    do:
      "Private keys, passphrases, and passwords cannot be stored in host profiles; mount a read-only key file instead."

  def format_host_error(:cannot_remove_default_host),
    do: "Cannot remove the current default host. Set another host as default first."

  def format_host_error(:host_reconfigured),
    do: "This profile changed. Test the connection again before approving trust."

  def format_host_error(:connect_timeout),
    do:
      "Timed out waiting for the SSH tunnel socket. Check host reachability and local socket permissions."

  def format_host_error(:ssh_keyscan_failed),
    do: "SSH host-key discovery failed. Check the hostname, port and network route from RexWeb."

  def format_host_error(:dns_resolution_failed), do: "RexWeb could not resolve the SSH hostname."

  def format_host_error(:connection_refused),
    do: "The SSH host refused the connection. Check the SSH port."

  def format_host_error(:ssh_connection_timeout),
    do: "SSH timed out connecting to the host. Check the address, port and network route."

  def format_host_error(:host_key_verification_failed),
    do: "OpenSSH rejected the server key. Verify the host fingerprint before changing trust."

  def format_host_error(:ssh_disconnected),
    do: "The SSH connection closed unexpectedly. Check the remote SSH service."

  def format_host_error(%{kind: :endpoint_identity}),
    do: "Rex server identity verification failed. Check the pinned Rex host ID."

  def format_host_error({:rex_probe_failed, _}),
    do:
      "The SSH tunnel opened, but Rex did not respond successfully. Check the remote socket path and Rex service."

  def format_host_error(:ssh_command_timeout),
    do: "SSH discovery or host-key scanning exceeded its time limit."

  def format_host_error(:host_key_untrusted),
    do: "SSH host key is not trusted yet. Click Test to inspect and approve the host fingerprint."

  def format_host_error({:host_key_changed, %{actual: %{fingerprint: fp}}}),
    do:
      "SECURITY WARNING: SSH host key CHANGED (observed #{fp}). Connection refused. Verify the server before using Reset Trust."

  def format_host_error(:rex_host_identity_unpinned),
    do:
      "Rex server identity is not pinned yet. Click Test Connection and pin the observed Rex Host ID."

  def format_host_error(:local_socket_bind_failed),
    do:
      "SSH connected, but could not create the local tunnel socket. Check permissions and UID/GID ownership of /run/rexweb (e.g. uid=10001,gid=10001 in Docker Compose)."

  def format_host_error(:port_forwarding_failed),
    do:
      "SSH connected, but Unix socket forwarding failed. Verify the remote Rex socket path and that OpenSSH AllowStreamLocalForwarding is enabled."

  def format_host_error(:identity_file_not_accessible),
    do:
      "Mounted SSH key file was not found or is not readable by RexWeb. Verify the exact path (in-container path for Docker) and file ownership/permissions (0400/0600)."

  def format_host_error(:identity_file_permissions),
    do:
      "Mounted SSH key file permissions are too open. Restrict the key file to mode 0400 or 0600."

  def format_host_error(:remote_socket_discovery_failed),
    do:
      "SSH connected, but Rex socket discovery failed. Ensure 'rex' is running and on the remote PATH, or set Remote Socket explicitly."

  def format_host_error(:permission_denied),
    do:
      "SSH authentication failed (permission denied). Check SSH username, authorized_keys on the remote host, passphrase-less key (BatchMode), or SSH Agent."

  def format_host_error(:ssh_tunnel_not_started),
    do: "SSH tunnel is not connected. Click Connect or Test first."

  def format_host_error(reason) when is_atom(reason),
    do: "Host operation failed: #{reason}"

  def format_host_error(_reason),
    do: "Host operation failed."

  defp keep_or_clear(_val, _existing, clear) when clear in ["true", true], do: nil
  defp keep_or_clear(val, existing, _clear), do: keep_existing_if_blank(val, existing)

  defp keep_existing_if_blank(val, existing) when is_binary(val) do
    if String.trim(val) == "", do: existing, else: String.trim(val)
  end

  defp keep_existing_if_blank(_, existing), do: existing
end
