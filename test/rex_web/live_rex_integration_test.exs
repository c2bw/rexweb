defmodule RexWeb.LiveRexIntegrationTest do
  @moduledoc """
  Opt-in integration test driven by `REXWEB_LIVE=1 node e2e/run.mjs live`.
  """

  use ExUnit.Case, async: false

  alias RexWeb.Forwards.Manager, as: ForwardManager
  alias RexWeb.{HostRegistry, RexBackend.SDK, TerminalStreamParser, WorkspaceController}
  alias RexWeb.Transfers.Manager, as: TransferManager

  @moduletag :live

  setup do
    socket = System.fetch_env!("REXWEB_REX_SOCKET")
    dir = Path.dirname(socket)

    unless System.get_env("REXWEB_LIVE") == "1" and Path.basename(socket) == "rex.sock" and
             String.starts_with?(Path.basename(dir), "rexweb-m6-") and
             match?({:ok, "rexweb-m6-" <> _}, File.read(Path.join(dir, "owned"))) do
      flunk("Run live checks through the isolated e2e/run.mjs harness")
    end

    {:ok, _} =
      HostRegistry.put_profile(%{
        id: "local",
        name: "Primary Isolated Rex",
        kind: :local_unix,
        socket_path: socket,
        enabled?: true
      })

    {:ok, client} = SDK.start_client(socket: socket)
    :ok = SDK.await_ready(client, timeout: 5_000)
    assert {:ok, %{"rex_version" => _, "api_revision" => revision}} = SDK.server_version(client)
    assert revision in [30, 31]

    on_exit(fn -> SDK.stop_client(client) end)
    %{client: client, socket: socket}
  end

  test "creates a disposable session and incrementally parses its real snapshot and resize", %{
    client: client
  } do
    {:ok, %{"session_id" => sid, "session" => session}} =
      SDK.create_session(client, label: "rexweb-m6-sdk-#{System.unique_integer([:positive])}")

    try do
      target = session.initial_windows |> hd() |> Map.fetch!(:blocks) |> hd()
      {:ok, {_owner, ref} = sub} = SDK.subscribe_stream(client, target, credit: 16)

      try do
        assert_receive {:rex_ex, ^ref, {:ready, %{channel_nonce: nonce, starts_at: :beginning}}},
                       5_000

        collect_snapshot(sub, TerminalStreamParser.new(nonce), false, false, 32)
      after
        SDK.unsubscribe_stream(sub)
      end
    after
      assert :ok = SDK.destroy_session(client, sid)
    end
  end

  test "terminal clients can size panes the workspace client splits, opens and reopens", %{
    client: client,
    socket: socket
  } do
    {:ok, %{"session_id" => sid, "session" => session}} =
      SDK.create_session(client, label: "rexweb-size-#{System.unique_integer([:positive])}")

    {:ok, terminal} = SDK.start_client(socket: socket)
    :ok = SDK.await_ready(terminal, timeout: 5_000)

    assert_resizable = fn %{block_id: block_id}, cols, rows ->
      {:ok, target} = SDK.bind_target(terminal, sid, block_id)
      assert :ok = SDK.request_size(terminal, target, cols, rows, [])

      assert {:ok, %{"columns" => ^cols, "rows" => ^rows}} =
               SDK.terminal_size(terminal, target)
    end

    try do
      first = session.initial_windows |> hd() |> Map.fetch!(:blocks) |> hd()

      {:ok, %{blocks: [split]}} = SDK.split_block(client, first, :horizontal, focus: true)
      assert_resizable.(split, 111, 33)
      {:ok, _} = SDK.close_block(client, split)
      {:ok, _} = SDK.undo_close(client)
      assert_resizable.(split, 112, 34)

      {:ok, %{id: window_id, blocks: [tab]}} = SDK.create_window(client, sid, focus: true)
      {:ok, %{blocks: [tab_split]}} = SDK.split_block(client, tab, :vertical, focus: true)
      assert_resizable.(tab, 113, 35)
      {:ok, _} = SDK.close_window(client, sid, window_id)
      {:ok, _} = SDK.undo_close(client)
      assert_resizable.(tab, 114, 36)
      assert_resizable.(tab_split, 115, 37)
    after
      SDK.stop_client(terminal)
      assert :ok = SDK.destroy_session(client, sid)
    end
  end

  test "P0 #1 routes WorkspaceController cleanly between two isolated Rex servers without silent fallback",
       %{client: client1} do
    # Start a second disposable isolated Rex server on its own temporary directory & socket
    dir2 = Path.join(System.tmp_dir!(), "rexweb-host2-#{System.unique_integer([:positive])}")
    cfg_dir2 = Path.join(dir2, "config")
    state_dir2 = Path.join(dir2, "state")
    File.mkdir_p!(cfg_dir2)
    File.mkdir_p!(state_dir2)
    cfg2 = Path.join(cfg_dir2, "init.lua")
    File.write!(cfg2, "-- Disposable RexWeb host-2 fixture\n")
    socket2 = Path.join(dir2, "rex.sock")

    rex_bin = System.find_executable("rex") || flunk("rex executable not found in PATH")

    port =
      Port.open({:spawn_executable, rex_bin}, [
        :binary,
        :exit_status,
        args: [
          "server",
          "run",
          "--listen",
          "unix://#{socket2}",
          "--config",
          cfg2,
          "--state-dir",
          state_dir2,
          "--restore=false",
          "--no-fs"
        ],
        env: [
          {~c"HOME", String.to_charlist(dir2)},
          {~c"XDG_CONFIG_HOME", String.to_charlist(cfg_dir2)},
          {~c"XDG_STATE_HOME", String.to_charlist(state_dir2)},
          {~c"XDG_RUNTIME_DIR", String.to_charlist(dir2)}
        ]
      ])

    try do
      wait_for_socket!(socket2, 50)

      {:ok, client2} = SDK.start_client(socket: socket2)
      :ok = SDK.await_ready(client2, timeout: 5_000)

      {:ok, %{"session_id" => sid1}} = SDK.create_session(client1, label: "host1-only-session")
      {:ok, %{"session_id" => sid2}} = SDK.create_session(client2, label: "host2-only-session")

      {:ok, _} =
        HostRegistry.put_profile(%{
          id: "host-two",
          name: "Second Isolated Rex",
          kind: :local_unix,
          socket_path: socket2,
          enabled?: true
        })

      try do
        {:ok, ctrl} =
          WorkspaceController.start_link(owner_pid: self(), backend: SDK, host_id: "local")

        state1 = await_connected_host(ctrl, "local")
        assert Enum.any?(state1.sessions, &(&1.id == sid1))
        refute Enum.any?(state1.sessions, &(&1.id == sid2))

        {:ok, 1} = WorkspaceController.select_host(ctrl, "host-two")
        state2 = await_connected_host(ctrl, "host-two")
        assert state2.host_generation == 1
        assert Enum.any?(state2.sessions, &(&1.id == sid2))
        refute Enum.any?(state2.sessions, &(&1.id == sid1))

        # Unknown host fails closed (never silently falls back to "local")
        {:ok, 2} = WorkspaceController.select_host(ctrl, "nonexistent-host")

        assert_receive {:workspace_state,
                        %{host_id: "nonexistent-host", connection_status: :disconnected}},
                       5_000

        GenServer.stop(ctrl)
      after
        _ = HostRegistry.remove_profile("host-two")
        _ = SDK.destroy_session(client1, sid1)
        _ = SDK.destroy_session(client2, sid2)
        _ = SDK.stop_client(client2)
      end
    after
      if Port.info(port) != nil do
        case Port.info(port, :os_pid) do
          {:os_pid, os_pid} -> System.cmd("kill", ["-TERM", Integer.to_string(os_pid)])
          _ -> :ok
        end

        Port.close(port)
      end

      File.rm_rf!(dir2)
    end
  end

  test "P0 #2 opens a real RexEx.Forwards loopback tunnel, relays TCP + half-close, and closes cleanly",
       %{client: client} do
    {:ok, %{"session_id" => sid}} =
      SDK.create_session(client, label: "rexweb-fwd-#{System.unique_integer([:positive])}")

    # Start an ephemeral IPv4 loopback TCP echo server
    {:ok, listen_sock} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true])

    {:ok, target_port} = :inet.port(listen_sock)

    echo_pid =
      spawn_link(fn ->
        case :gen_tcp.accept(listen_sock, 5_000) do
          {:ok, sock} ->
            case :gen_tcp.recv(sock, 0, 5_000) do
              {:ok, data} ->
                :ok = :gen_tcp.send(sock, "ECHO:" <> data)
                :gen_tcp.shutdown(sock, :write)
                :gen_tcp.close(sock)

              _ ->
                :gen_tcp.close(sock)
            end

          _ ->
            :ok
        end
      end)

    {:ok, mgr} = ForwardManager.start_link(name: nil, backend: SDK)

    try do
      {:ok, fwd} =
        ForwardManager.open_forward(
          "live-sess-token",
          %{host_id: "local", session_id: sid, listen_port: 0, target_port: target_port},
          server: mgr,
          backend: SDK
        )

      assert fwd.status == :active
      assert fwd.listen_host == "127.0.0.1"
      assert fwd.listen_port > 0

      # Connect through the allocated Rex loopback tunnel
      {:ok, tcp} =
        :gen_tcp.connect({127, 0, 0, 1}, fwd.listen_port, [:binary, active: false], 5_000)

      :ok = :gen_tcp.send(tcp, "ping-rexweb")
      :ok = :gen_tcp.shutdown(tcp, :write)
      assert {:ok, "ECHO:ping-rexweb"} = :gen_tcp.recv(tcp, 0, 5_000)
      :gen_tcp.close(tcp)

      # Close and verify listener is torn down
      assert :ok = ForwardManager.close_forward("live-sess-token", fwd.id, mgr)
      assert ForwardManager.list_forwards("live-sess-token", mgr) == []
      assert {:error, :econnrefused} = :gen_tcp.connect({127, 0, 0, 1}, fwd.listen_port, [], 500)
    after
      _ = ForwardManager.revoke_session("live-sess-token", mgr)
      GenServer.stop(mgr)
      :gen_tcp.close(listen_sock)
      if Process.alive?(echo_pid), do: Process.exit(echo_pid, :kill)
      assert :ok = SDK.destroy_session(client, sid)
    end
  end

  test "P0 #3 downloads a real file via RexEx.Files.download with exact bytes, SHA-256, and single-use token",
       %{client: client} do
    {:ok, %{"session_id" => sid, "session" => session}} =
      SDK.create_session(client, label: "rexweb-dl-#{System.unique_integer([:positive])}")

    block_id =
      session.initial_windows |> hd() |> Map.fetch!(:blocks) |> hd() |> Map.fetch!(:block_id)

    src_path =
      Path.join(System.tmp_dir!(), "rexweb-src-#{System.unique_integer([:positive])}.txt")

    payload = "RexWeb live download payload #{System.unique_integer([:positive])}\n"
    expected_sha = :crypto.hash(:sha256, payload) |> Base.encode16(case: :lower)
    File.write!(src_path, payload)

    {:ok, mgr} = TransferManager.start_link(name: nil, backend: SDK)

    try do
      {:ok, tr} =
        TransferManager.start_download(
          "live-dl-session",
          %{
            host_id: "local",
            session_id: sid,
            block_id: block_id,
            remote_path: src_path,
            sha256: expected_sha
          },
          server: mgr,
          backend: SDK,
          notify_pid: self()
        )

      assert tr.status == :downloading
      ready = await_transfer_ready(tr.id)
      assert ready.bytes == byte_size(payload)
      assert ready.sha256 == expected_sha
      assert is_binary(ready.download_token)

      {:ok, %{staged_path: staged, dir: dir}} =
        TransferManager.redeem_download(ready.download_token, "live-dl-session", mgr)

      assert File.read!(staged) == payload

      assert {:error, :invalid_or_expired_token} =
               TransferManager.redeem_download(ready.download_token, "live-dl-session", mgr)

      File.rm_rf!(dir)
    after
      _ = TransferManager.revoke_session("live-dl-session", mgr)
      GenServer.stop(mgr)
      File.rm(src_path)
      assert :ok = SDK.destroy_session(client, sid)
    end
  end

  test "P1 #7 verifies real pane rename, swap, tab reorder/transfer, and floating layer lifecycle",
       %{client: client} do
    {:ok, %{"session_id" => sid1, "session" => s1}} =
      SDK.create_session(client, label: "rexweb-ops-1-#{System.unique_integer([:positive])}")

    {:ok, %{"session_id" => sid2}} =
      SDK.create_session(client, label: "rexweb-ops-2-#{System.unique_integer([:positive])}")

    try do
      target1 = s1.initial_windows |> hd() |> Map.fetch!(:blocks) |> hd()
      assert {:ok, _} = SDK.rename_block(client, target1, "primary-pane")

      # Split and swap two live panes
      {:ok, %{blocks: [target2 | _]}} = SDK.split_block(client, target1, :horizontal, focus: true)
      assert {:ok, _} = SDK.swap_blocks(client, target1, target2)

      # Float and reposition a live pane, then move that same block back into the tiled tree.
      {:ok, %{id: layer_id}} = SDK.float_block(client, target2, {0.2, 0.2, 0.5, 0.5})
      assert {:ok, _} = SDK.resize_layer(client, sid1, layer_id, {0.35, 0.1, 0.5, 0.5})
      assert {:ok, floated} = SDK.session_view(client, sid1)

      assert Enum.any?(hd(floated["windows"])["layers"], fn layer ->
               layer["layer_id"] == layer_id and layer["bounds"] == [0.35, 0.1, 0.5, 0.5]
             end)

      assert {:ok, _} = SDK.set_layer_state(client, sid1, layer_id, :minimized, [])
      assert {:ok, _} = SDK.set_layer_state(client, sid1, layer_id, :normal, focus: true)
      assert {:ok, _} = SDK.move_block(client, target2, target1, direction: :horizontal)
      assert {:ok, docked} = SDK.session_view(client, sid1)
      assert [%{"kind" => "tiled", "blocks" => blocks}] = hd(docked["windows"])["layers"]
      assert Enum.any?(blocks, &(&1["block_id"] == target2.block_id))

      # Create second tab, reorder it, and transfer it to session 2
      {:ok, win2} = SDK.create_window(client, sid1, label: "transfer-tab", focus: true)
      win2_id = Map.get(win2, :id) || Map.get(win2, "window_id")
      win1_id = s1.initial_windows |> hd() |> Map.fetch!(:id)
      assert {:ok, _} = SDK.move_window(client, sid1, win2_id, win1_id)
      assert {:ok, _} = SDK.transfer_window(client, sid1, win2_id, sid2, focus: true)

      {:ok, view2} = SDK.session_view(client, sid2)
      assert Enum.any?(view2["windows"], &(&1["window_id"] == win2_id))
    after
      _ = SDK.destroy_session(client, sid1)
      _ = SDK.destroy_session(client, sid2)
    end
  end

  test "rex_ex 0.1.1 verified bridge data: true connects, streams GHOSTSNP, checks readiness, and rejects wrong host_id",
       %{client: client, socket: socket} do
    assert {:ok, %{"rex_version" => _}} = RexEx.Server.readiness(client, timeout: 2_000)
    {:ok, status} = SDK.server_status(client)
    real_host_id = Map.fetch!(status, "host_id")

    {:ok, _} =
      HostRegistry.put_profile(%{
        id: "live-bridge",
        name: "Live Bridge",
        kind: :bridge,
        socket_path: socket,
        expected_host_id: real_host_id,
        enabled?: true
      })

    {:ok, _} =
      HostRegistry.put_profile(%{
        id: "bad-bridge",
        name: "Wrong Host Bridge",
        kind: :bridge,
        socket_path: socket,
        expected_host_id: "wrong-host-id-mismatch",
        enabled?: true
      })

    try do
      # Valid bridge connects with data: true and streams a real snapshot
      {:ok, bridge_opts} = HostRegistry.client_opts("live-bridge")
      {:ok, bridge_client} = SDK.start_client(bridge_opts)

      try do
        assert {:ok, %{"rex_version" => _}} =
                 RexEx.Server.readiness(bridge_client, timeout: 5_000)

        {:ok, %{"session_id" => sid, "session" => session}} =
          SDK.create_session(bridge_client,
            label: "rexweb-bridge-#{System.unique_integer([:positive])}"
          )

        try do
          target = session.initial_windows |> hd() |> Map.fetch!(:blocks) |> hd()
          {:ok, {_owner, ref} = sub} = SDK.subscribe_stream(bridge_client, target, credit: 16)

          try do
            assert_receive {:rex_ex, ^ref,
                            {:ready, %{channel_nonce: nonce, starts_at: :beginning}}},
                           5_000

            collect_snapshot(sub, TerminalStreamParser.new(nonce), false, false, 32)
          after
            SDK.unsubscribe_stream(sub)
          end
        after
          assert :ok = SDK.destroy_session(bridge_client, sid)
        end
      after
        SDK.stop_client(bridge_client)
      end

      # Mismatching host_id fails closed before readiness
      {:ok, bad_opts} = HostRegistry.client_opts("bad-bridge")
      {:ok, bad_client} = SDK.start_client(bad_opts)

      try do
        assert {:error, %{kind: :endpoint_identity}} =
                 RexEx.Server.readiness(bad_client, timeout: 5_000)
      after
        SDK.stop_client(bad_client)
      end
    after
      _ = HostRegistry.remove_profile("live-bridge")
      _ = HostRegistry.remove_profile("bad-bridge")
    end
  end

  defp wait_for_socket!(_path, 0), do: flunk("Timed out waiting for second isolated Rex socket")

  defp wait_for_socket!(path, remaining) do
    if File.exists?(path) do
      :ok
    else
      Process.sleep(100)
      wait_for_socket!(path, remaining - 1)
    end
  end

  defp await_connected_host(ctrl, expected_host) do
    receive do
      {:workspace_state, %{host_id: ^expected_host, connection_status: :connected} = st} ->
        st

      {:workspace_state, _other} ->
        await_connected_host(ctrl, expected_host)
    after
      5_000 -> flunk("Timed out waiting for controller to connect to #{expected_host}")
    end
  end

  defp await_transfer_ready(id) do
    receive do
      {:transfer_update, %{id: ^id, status: :ready} = tr} ->
        tr

      {:transfer_update, %{id: ^id, status: :failed, error: err}} ->
        flunk("Download failed: #{err}")

      {:transfer_update, %{id: ^id}} ->
        await_transfer_ready(id)
    after
      10_000 -> flunk("Timed out waiting for live download #{id}")
    end
  end

  defp collect_snapshot(_sub, _parser, true, true, _remaining), do: :ok

  defp collect_snapshot(_sub, _parser, _snapshot?, _resize?, 0),
    do: flunk("Snapshot and resize did not complete within 32 deliveries")

  defp collect_snapshot({_owner, ref} = sub, parser, snapshot?, resize?, remaining) do
    assert_receive {:rex_ex, ^ref, {:data, chunk}}, 5_000
    {:ok, events, parser} = TerminalStreamParser.feed(parser, chunk)
    :ok = SDK.ack_stream(sub, 1)

    snapshot? =
      snapshot? or Enum.any?(events, &match?({:snapshot_complete, <<"GHOSTSNP", _::binary>>}, &1))

    resize? = resize? or Enum.any?(events, &match?({:metadata, %{"type" => "resize"}}, &1))
    collect_snapshot(sub, parser, snapshot?, resize?, remaining - 1)
  end

  test "rex_ex 0.1.2 live undo_close restores panes, tabs, and sessions with original IDs, live PIDs, and retained shell state",
       %{client: client, socket: socket} do
    dir = Path.dirname(socket)
    {:ok, %{"session_id" => sid}} = SDK.create_session(client, label: "rexweb-012-undo")
    {:ok, %{"session_id" => sid_undo}} = SDK.create_session(client, label: "rexweb-012-undo-sess")

    try do
      {:ok, ctrl} =
        WorkspaceController.start_link(
          owner_pid: self(),
          backend: SDK,
          host_id: "local",
          selected_session_id: sid
        )

      state1 = await_connected_host(ctrl, "local")
      assert state1.selected_session_id == sid
      [orig_block | _] = state1.view.windows |> hd() |> Map.fetch!(:terminal_ids)

      # Query listening ports on the live terminal
      assert {:ok, ports} = WorkspaceController.terminal_ports(ctrl, orig_block)
      assert is_list(ports)

      # 1. Pane undo-close: verify original block_id, same shell PID, and retained env var
      assert :ok = WorkspaceController.split_block(ctrl, orig_block, :horizontal)
      state2 = :sys.get_state(ctrl)
      ids2 = state2.view.windows |> hd() |> Map.fetch!(:terminal_ids)
      assert length(ids2) == 2
      [split_block] = ids2 -- [orig_block]

      pane_pid =
        probe_shell_output!(
          client,
          sid,
          split_block,
          dir,
          "export UNDO_PANE=pane_alive; echo BEFORE_PANE:$$:$UNDO_PANE",
          ~r/BEFORE_PANE:(\d+):pane_alive/
        )

      assert :ok = WorkspaceController.close_block(ctrl, split_block)
      assert {:ok, reopened_pane} = WorkspaceController.undo_close(ctrl)
      assert reopened_pane["session_id"] == sid
      assert reopened_pane["block_id"] == split_block

      after_pane_pid =
        probe_shell_output!(
          client,
          sid,
          split_block,
          dir,
          "echo AFTER_PANE:$$:$UNDO_PANE",
          ~r/AFTER_PANE:(\d+):pane_alive/
        )

      assert after_pane_pid == pane_pid

      # 2. Tab (window) undo-close: verify original window_id, block_id, same PID, and retained env var
      assert :ok = WorkspaceController.create_window(ctrl, "undo-tab")
      state_win = :sys.get_state(ctrl)
      win2 = Enum.find(state_win.view.windows, &(&1.label == "undo-tab"))
      assert win2 != nil
      [win2_block | _] = win2.terminal_ids

      win_pid =
        probe_shell_output!(
          client,
          sid,
          win2_block,
          dir,
          "export UNDO_WIN=win_alive; echo BEFORE_WIN:$$:$UNDO_WIN",
          ~r/BEFORE_WIN:(\d+):win_alive/
        )

      assert :ok = WorkspaceController.close_window(ctrl, win2.id)
      assert {:ok, reopened_win} = WorkspaceController.undo_close(ctrl)
      assert reopened_win["session_id"] == sid
      assert reopened_win["window_id"] == win2.id

      restored_win =
        :sys.get_state(ctrl).view.windows
        |> Enum.find(&(&1.id == win2.id))

      assert restored_win != nil
      assert win2_block in restored_win.terminal_ids

      after_win_pid =
        probe_shell_output!(
          client,
          sid,
          win2_block,
          dir,
          "echo AFTER_WIN:$$:$UNDO_WIN",
          ~r/AFTER_WIN:(\d+):win_alive/
        )

      assert after_win_pid == win_pid

      # 3. Session undo-close: verify original session_id, window_id, block_id, same PID, and retained env var
      assert :ok = WorkspaceController.select_session(ctrl, sid_undo)
      state_sess = :sys.get_state(ctrl)
      assert state_sess.selected_session_id == sid_undo
      orig_sess_win = hd(state_sess.view.windows)
      [orig_sess_block | _] = orig_sess_win.terminal_ids

      sess_pid =
        probe_shell_output!(
          client,
          sid_undo,
          orig_sess_block,
          dir,
          "export UNDO_SESS=sess_alive; echo BEFORE_SESS:$$:$UNDO_SESS",
          ~r/BEFORE_SESS:(\d+):sess_alive/
        )

      assert :ok = WorkspaceController.destroy_session(ctrl, sid_undo)
      assert {:ok, reopened_sess} = WorkspaceController.undo_close(ctrl)
      assert reopened_sess["session_id"] == sid_undo

      state_after_sess = :sys.get_state(ctrl)
      assert state_after_sess.selected_session_id == sid_undo
      restored_sess_win = Enum.find(state_after_sess.view.windows, &(&1.id == orig_sess_win.id))
      assert restored_sess_win != nil
      assert orig_sess_block in restored_sess_win.terminal_ids

      after_sess_pid =
        probe_shell_output!(
          client,
          sid_undo,
          orig_sess_block,
          dir,
          "echo AFTER_SESS:$$:$UNDO_SESS",
          ~r/AFTER_SESS:(\d+):sess_alive/
        )

      assert after_sess_pid == sess_pid

      GenServer.stop(ctrl)
    after
      _ = SDK.destroy_session(client, sid)
      _ = SDK.destroy_session(client, sid_undo)
    end
  end

  defp probe_shell_output!(client, session_id, block_id, dir, command, regex) do
    probe_file = Path.join(dir, "undo-probe-#{System.unique_integer([:positive])}.txt")
    {:ok, target} = SDK.bind_target(client, session_id, block_id)
    assert {:ok, _} = SDK.write(client, target, "#{command} > #{probe_file}\r")

    try do
      wait_for_probe_file!(probe_file, regex, 50)
    after
      File.rm(probe_file)
    end
  end

  defp wait_for_probe_file!(path, regex, 0) do
    content = File.read(path)
    flunk("Timed out waiting for #{inspect(regex)} in #{path}, got: #{inspect(content)}")
  end

  defp wait_for_probe_file!(path, regex, remaining) do
    case File.read(path) do
      {:ok, content} ->
        case Regex.run(regex, content) do
          [_full, captured] ->
            captured

          _ ->
            Process.sleep(100)
            wait_for_probe_file!(path, regex, remaining - 1)
        end

      _ ->
        Process.sleep(100)
        wait_for_probe_file!(path, regex, remaining - 1)
    end
  end

  test "M29/M30/M31 live managed OpenSSH Unix-to-Unix bridge: host-key approval, pinning, GHOSTSNP stream, tunnel recovery, changed-key refusal, and bad-key rejection",
       %{socket: rex_socket} do
    sshd_bin = System.find_executable("sshd")
    keygen_bin = System.find_executable("ssh-keygen")
    assert is_binary(sshd_bin) and is_binary(keygen_bin)

    dir = Path.join(System.tmp_dir!(), "rexweb-live-ssh-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)

    host_key = Path.join(dir, "ssh_host_ed25519_key")
    client_key = Path.join(dir, "client_ed25519")
    bad_key = Path.join(dir, "bad_ed25519")
    auth_keys = Path.join(dir, "authorized_keys")
    known_hosts = Path.join(dir, "known_hosts")
    sshd_cfg = Path.join(dir, "sshd_config")
    pid_file = Path.join(dir, "sshd.pid")

    {_, 0} = System.cmd(keygen_bin, ["-q", "-t", "ed25519", "-N", "", "-f", host_key])
    {_, 0} = System.cmd(keygen_bin, ["-q", "-t", "ed25519", "-N", "", "-f", client_key])
    {_, 0} = System.cmd(keygen_bin, ["-q", "-t", "ed25519", "-N", "", "-f", bad_key])
    File.cp!(client_key <> ".pub", auth_keys)
    File.chmod!(client_key, 0o600)
    File.chmod!(bad_key, 0o600)
    File.chmod!(auth_keys, 0o600)

    # Pick a free ephemeral port on 127.0.0.1
    {:ok, lsock} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, reuseaddr: true])
    {:ok, ssh_port} = :inet.port(lsock)
    :gen_tcp.close(lsock)

    File.write!(sshd_cfg, """
    Port #{ssh_port}
    ListenAddress 127.0.0.1
    HostKey #{host_key}
    PidFile #{pid_file}
    AuthorizedKeysFile #{auth_keys}
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    PubkeyAuthentication yes
    StrictModes no
    UsePAM no
    AllowTcpForwarding yes
    AllowStreamLocalForwarding yes
    StreamLocalBindUnlink yes
    PerSourcePenalties no
    Subsystem sftp internal-sftp
    """)

    sshd_port_ref =
      Port.open({:spawn_executable, sshd_bin}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["-D", "-e", "-f", sshd_cfg]
      ])

    sshd_os_pid =
      case Port.info(sshd_port_ref, :os_pid) do
        {:os_pid, p} -> p
        _ -> nil
      end

    current_user = System.get_env("USER") || elem(System.cmd("id", ["-un"]), 0) |> String.trim()

    try do
      wait_for_tcp_port!(ssh_port, 40)

      # Register unpinned SSH host profile
      {:ok, _} =
        HostRegistry.put_profile(%{
          id: "live-ssh-1",
          name: "Live SSH Rex",
          kind: :ssh,
          ssh_host: "127.0.0.1",
          ssh_user: current_user,
          ssh_port: ssh_port,
          remote_socket_path: rex_socket,
          identity_file: client_key,
          known_hosts_path: known_hosts,
          use_ssh_agent: false
        })

      # 1. First connection requires explicit SSH host-key approval (never auto-trusts)
      assert {:pending_host_key, key_info} =
               RexWeb.SSH.Manager.test_host("live-ssh-1", backend: SDK)

      assert String.starts_with?(key_info.fingerprint, "SHA256:")
      assert :ok = RexWeb.SSH.Manager.approve_host_key("live-ssh-1", key_info)

      # 2. Test connection now establishes real OpenSSH Unix-to-Unix bridge and discovers Rex host_id
      assert {:ok, %{rex_version: "1.0.1", api_revision: 31, observed_host_id: real_host_id}} =
               RexWeb.SSH.Manager.test_host("live-ssh-1", backend: SDK)

      assert is_binary(real_host_id) and byte_size(real_host_id) > 0

      # 3. Pin Rex host_id independently of SSH host key
      assert {:ok, previous_socket} = RexWeb.SSH.Manager.local_socket("live-ssh-1")

      {:ok, _} =
        HostRegistry.put_profile(%{
          id: "live-ssh-1",
          name: "Live SSH Rex",
          kind: :ssh,
          ssh_host: "127.0.0.1",
          ssh_user: current_user,
          ssh_port: ssh_port,
          remote_socket_path: rex_socket,
          identity_file: client_key,
          known_hosts_path: known_hosts,
          expected_host_id: real_host_id,
          use_ssh_agent: false
        })

      assert {:error, reason} = RexWeb.SSH.Manager.local_socket("live-ssh-1")
      assert reason in [:ssh_tunnel_not_started, :host_reconfigured]
      assert {:ok, current_socket} = RexWeb.SSH.Manager.ensure_tunnel("live-ssh-1")
      refute previous_socket == current_socket

      # 4. Stream real GHOSTSNP snapshot over the verified OpenSSH bridge & survive tunnel disconnect/reconnect
      assert {:ok, [endpoint: _] = ssh_client_opts} = HostRegistry.client_opts("live-ssh-1")
      {:ok, ssh_rex} = SDK.start_client(ssh_client_opts)
      :ok = SDK.await_ready(ssh_rex, timeout: 5_000)

      {:ok, %{"session_id" => ssh_sid, "session" => ssh_sess}} =
        SDK.create_session(ssh_rex, label: "rexweb-ssh-m31")

      try do
        target = ssh_sess.initial_windows |> hd() |> Map.fetch!(:blocks) |> hd()
        {:ok, {_owner, ref} = sub} = SDK.subscribe_stream(ssh_rex, target, credit: 16)

        try do
          assert_receive {:rex_ex, ^ref,
                          {:ready, %{channel_nonce: nonce, starts_at: :beginning}}},
                         5_000

          collect_snapshot(sub, TerminalStreamParser.new(nonce), false, false, 32)
        after
          SDK.unsubscribe_stream(sub)
        end

        SDK.stop_client(ssh_rex)

        # Disconnect & reconnect SSH tunnel: Rex session MUST still exist untouched!
        :ok = RexWeb.SSH.Manager.disconnect("live-ssh-1")
        assert {:error, :ssh_tunnel_not_started} = HostRegistry.client_opts("live-ssh-1")
        assert {:ok, _sock} = RexWeb.SSH.Manager.ensure_tunnel("live-ssh-1")
        assert {:ok, ssh_client_opts2} = HostRegistry.client_opts("live-ssh-1")

        {:ok, ssh_rex2} = SDK.start_client(ssh_client_opts2)

        try do
          :ok = SDK.await_ready(ssh_rex2, timeout: 5_000)
          {:ok, sessions} = SDK.list_sessions(ssh_rex2)
          assert Enum.any?(sessions, &(&1["session_id"] == ssh_sid))
        after
          _ = SDK.destroy_session(ssh_rex2, ssh_sid)
          SDK.stop_client(ssh_rex2)
        end
      after
        _ = SDK.stop_client(ssh_rex)
      end

      # 5. Rex host_id mismatch fails closed even over a valid SSH tunnel
      :ok = RexWeb.SSH.Manager.disconnect("live-ssh-1")

      {:ok, _} =
        HostRegistry.put_profile(%{
          id: "live-ssh-bad-id",
          name: "Bad Rex ID",
          kind: :ssh,
          ssh_host: "127.0.0.1",
          ssh_user: current_user,
          ssh_port: ssh_port,
          remote_socket_path: rex_socket,
          identity_file: client_key,
          known_hosts_path: known_hosts,
          expected_host_id: "wrong-rex-host-id",
          use_ssh_agent: false
        })

      assert {:error, %{kind: :endpoint_identity}} =
               RexWeb.SSH.Manager.test_host("live-ssh-bad-id", backend: SDK)

      # 6. Unauthorized SSH key fails closed with :permission_denied
      {:ok, _} =
        HostRegistry.put_profile(%{
          id: "live-ssh-bad-key",
          name: "Bad SSH Key",
          kind: :ssh,
          ssh_host: "127.0.0.1",
          ssh_user: current_user,
          ssh_port: ssh_port,
          remote_socket_path: rex_socket,
          identity_file: bad_key,
          known_hosts_path: known_hosts,
          use_ssh_agent: false
        })

      assert {:error, :permission_denied} = RexWeb.SSH.Manager.ensure_tunnel("live-ssh-bad-key")

      # 7. Changed SSH host key fails closed, and reset_host_trust restores approval flow
      :ok = RexWeb.SSH.Manager.disconnect("live-ssh-1")

      File.write!(
        known_hosts,
        "[127.0.0.1]:#{ssh_port} ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeChangedKey\n"
      )

      assert {:error, {:host_key_changed, _}} =
               RexWeb.SSH.Manager.test_host("live-ssh-1", backend: SDK)

      assert :ok = RexWeb.SSH.Manager.reset_host_trust("live-ssh-1")
      assert {:pending_host_key, _} = RexWeb.SSH.Manager.test_host("live-ssh-1", backend: SDK)
    after
      for id <- ["live-ssh-1", "live-ssh-bad-id", "live-ssh-bad-key"] do
        _ = RexWeb.SSH.Manager.disconnect(id)
        _ = HostRegistry.remove_profile(id)
      end

      if is_integer(sshd_os_pid),
        do: System.cmd("kill", ["-TERM", Integer.to_string(sshd_os_pid)])

      if Port.info(sshd_port_ref) != nil, do: Port.close(sshd_port_ref)
      File.rm_rf(dir)
    end
  end

  defp wait_for_tcp_port!(_port, 0), do: flunk("Timed out waiting for isolated sshd port")

  defp wait_for_tcp_port!(port, remaining) do
    case :gen_tcp.connect({127, 0, 0, 1}, port, [:binary], 200) do
      {:ok, s} ->
        :gen_tcp.close(s)
        :ok

      {:error, _} ->
        Process.sleep(100)
        wait_for_tcp_port!(port, remaining - 1)
    end
  end
end
