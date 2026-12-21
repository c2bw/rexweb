defmodule RexWeb.HostsTransfersForwardsTest do
  use ExUnit.Case, async: true

  alias RexWeb.Forwards.Manager, as: ForwardManager
  alias RexWeb.{HostProfile, HostRegistry}
  alias RexWeb.Transfers.Manager, as: TransferManager

  test "M13/M14 HostProfile & HostRegistry allow local Unix hosts, hide socket paths, and gate remote transport" do
    assert {:error, :invalid_ssh_profile} ==
             HostProfile.new(%{id: "prod", name: "Prod", kind: :ssh})

    assert {:error, :remote_transport_blocked} ==
             HostProfile.new(%{id: "ts", name: "Tailscale", kind: :tailscale})

    assert {:error, :invalid_socket_path} ==
             HostProfile.new(%{
               id: "bad",
               name: "Bad",
               kind: :local_unix,
               socket_path: "rel.sock"
             })

    {:ok, reg} = HostRegistry.start_link(name: nil)
    assert [%{id: "local", kind: :local_unix} = pub] = HostRegistry.list_public(reg)
    refute Map.has_key?(pub, :socket_path)

    assert {:ok, _} =
             HostRegistry.put_profile(
               %{
                 id: "second",
                 name: "Second Local",
                 kind: :local_unix,
                 socket_path: "/tmp/s2.sock"
               },
               reg
             )

    assert {:ok, _} =
             HostRegistry.put_profile(
               %{
                 id: "bridge-1",
                 name: "SSH Bridge Host",
                 kind: :bridge,
                 socket_path: "/tmp/bridge.sock",
                 expected_host_id: "host-abc-123"
               },
               reg
             )

    assert {:ok, [endpoint: ep]} = HostRegistry.client_opts("bridge-1", reg)
    refute inspect(ep) =~ "host-abc-123"
    refute inspect(ep) =~ "bridge.sock"

    assert {:error, :invalid_bridge_profile} ==
             HostProfile.new(%{
               id: "bad-bridge",
               name: "No ID",
               kind: :bridge,
               socket_path: "/tmp/b.sock"
             })

    assert {:ok, %{id: "second"}} = HostRegistry.fetch_enabled("second", reg)
    assert {:error, :unknown_host} == HostRegistry.fetch_enabled("forged", reg)
    assert {:error, :cannot_remove_default_host} == HostRegistry.remove_profile("local", reg)
    assert :ok == HostRegistry.remove_profile("second", reg)
    assert {:error, :unknown_host} == HostRegistry.fetch_enabled("second", reg)
  end

  test "M15 TransferManager validates paths, enforces single-use scoped tokens, revokes on logout, and blocks uploads" do
    assert {:ok, "/var/log/app.log"} == TransferManager.validate_remote_path("/var/log/app.log")
    assert {:error, :relative_path_rejected} == TransferManager.validate_remote_path("etc/passwd")

    assert {:error, :path_traversal_rejected} ==
             TransferManager.validate_remote_path("/tmp/../etc/passwd")

    assert {:error, :invalid_path} == TransferManager.validate_remote_path("/tmp/a\0b")
    assert {:error, :uploads_blocked_in_sdk} == TransferManager.request_upload(%{})

    assert TransferManager.sanitize_filename("/tmp/report (final)../test.txt") == "test.txt"

    {:ok, mgr} = TransferManager.start_link(name: nil)
    tmp_dir = Path.join(System.tmp_dir!(), "rexweb-dl-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp_dir)
    staged = Path.join(tmp_dir, "sample.bin")
    File.write!(staged, "hello-download")

    {:ok, token} =
      TransferManager.register_staged_download("sess-tok-1", staged, "sample.bin",
        server: mgr,
        staging_dir: tmp_dir
      )

    # Wrong session cannot redeem
    assert {:error, :unauthorized} == TransferManager.redeem_download(token, "other-sess", mgr)

    # Correct session redeems atomically once
    assert {:ok, %{staged_path: ^staged, filename: "sample.bin"}} =
             TransferManager.redeem_download(token, "sess-tok-1", mgr)

    # Replay fails
    assert {:error, :invalid_or_expired_token} ==
             TransferManager.redeem_download(token, "sess-tok-1", mgr)

    File.rm_rf!(tmp_dir)

    # Independent TTL expiry cleans up staged files without any subsequent request
    exp_dir = Path.join(System.tmp_dir!(), "rexweb-dl-exp-#{System.unique_integer([:positive])}")
    File.mkdir_p!(exp_dir)
    exp_file = Path.join(exp_dir, "expire.bin")
    File.write!(exp_file, "ephemeral")

    {:ok, _exp_token} =
      TransferManager.register_staged_download("sess-tok-1", exp_file, "expire.bin",
        server: mgr,
        staging_dir: exp_dir,
        ttl_ms: 40
      )

    Process.sleep(100)
    refute File.exists?(exp_file)
    refute File.exists?(exp_dir)
  end

  test "M16 ForwardManager enforces loopback-only policy, blocks reverse forwards, and cleans up on logout" do
    assert {:error, :loopback_only_policy} ==
             ForwardManager.validate_loopback_spec(%{
               session_id: "s1",
               listen_host: "0.0.0.0",
               target_port: 3000
             })

    assert {:error, :reverse_forwarding_unsupported} ==
             ForwardManager.validate_loopback_spec(%{
               session_id: "s1",
               direction: :reverse,
               target_port: 3000
             })

    assert {:error, :invalid_host_id} ==
             ForwardManager.validate_loopback_spec(%{
               host_id: 123,
               session_id: "s1",
               target_port: 3000
             })

    prev_test_pid = Application.get_env(:rex_web, :fake_test_pid)
    Application.put_env(:rex_web, :fake_test_pid, self())

    on_exit(fn ->
      if is_nil(prev_test_pid),
        do: Application.delete_env(:rex_web, :fake_test_pid),
        else: Application.put_env(:rex_web, :fake_test_pid, prev_test_pid)
    end)

    {:ok, mgr} = ForwardManager.start_link(name: nil)

    {:ok, fwd} =
      ForwardManager.register_forward(
        "sess-tok-1",
        %{
          session_id: "s1",
          listen_port: 14000,
          target_port: 3000
        },
        mgr
      )

    assert fwd.listen_host == "127.0.0.1"
    assert fwd.instructions =~ "127.0.0.1:14000"
    assert length(ForwardManager.list_forwards("sess-tok-1", mgr)) == 1
    assert ForwardManager.list_forwards("other-sess", mgr) == []
    assert {:error, :unauthorized} == ForwardManager.close_forward("other-sess", fwd.id, mgr)

    assert :ok == ForwardManager.revoke_session("sess-tok-1", mgr)
    assert_receive {:fake_forward_closed, _}, 1_000
    assert ForwardManager.list_forwards("sess-tok-1", mgr) == []

    # Stopping the manager terminates linked workers cleanly without leaving orphans
    {:ok, _fwd2} =
      ForwardManager.register_forward(
        "sess-tok-2",
        %{session_id: "s1", listen_port: 14001, target_port: 3001},
        mgr
      )

    %{forwards: forwards_map} = :sys.get_state(mgr)
    [%{worker_pid: worker_pid}] = Map.values(forwards_map)
    worker_mon = Process.monitor(worker_pid)
    GenServer.stop(mgr)
    assert_receive {:DOWN, ^worker_mon, :process, ^worker_pid, _}, 1_000
  end

  test "Transfers.Manager rejects invalid sha256, non-binary host_id, trailing slashes, and non-ASCII filenames" do
    {:ok, mgr} = TransferManager.start_link(name: nil)

    assert {:error, :invalid_path} == TransferManager.validate_remote_path("/tmp/dir/")
    assert {:error, :invalid_path} == TransferManager.validate_remote_path("/tmp/./file")
    assert TransferManager.sanitize_filename("/tmp/café-report.txt") == "caf_-report.txt"

    assert {:error, :invalid_sha256} ==
             TransferManager.start_download(
               "sess-sha",
               %{
                 host_id: "local",
                 session_id: "s1",
                 block_id: "b1",
                 remote_path: "/tmp/a.bin",
                 sha256: "not-a-valid-sha"
               },
               server: mgr
             )

    assert {:error, :invalid_host_id} ==
             TransferManager.start_download(
               "sess-host",
               %{host_id: 42, session_id: "s1", block_id: "b1", remote_path: "/tmp/a.bin"},
               server: mgr
             )
  end

  defmodule BlockingDownloadBackend do
    def start_client(_opts) do
      # Spawn a linked fake client so killing the worker tears down the client too
      pid = spawn_link(fn -> Process.sleep(:infinity) end)
      send(:persistent_term.get({__MODULE__, :test_pid}), {:fake_client, pid})
      {:ok, pid}
    end

    def stop_client(pid) when is_pid(pid) do
      Process.exit(pid, :normal)
      :ok
    end

    def await_ready(_, _), do: :ok
    def bind_target(_, sid, bid), do: {:ok, {sid, bid}}

    def download_file(_client, _target, _remote_path, dest_path, opts) do
      test_pid = :persistent_term.get({__MODULE__, :test_pid})
      progress = Keyword.get(opts, :progress)
      send(test_pid, {:download_started, self(), progress, Path.dirname(dest_path)})

      case :persistent_term.get({__MODULE__, :mode}, :block) do
        :instant ->
          File.write!(dest_path, "ok")
          {:ok, %{bytes: 2, sha256: String.duplicate("a", 64)}}

        :block ->
          Process.sleep(:infinity)
      end
    end
  end

  test "P1 #4 Transfers.Manager cleans up worker, linked progress proxy, SDK client, and staging dir on cancel and manager stop" do
    :persistent_term.put({BlockingDownloadBackend, :test_pid}, self())
    :persistent_term.put({BlockingDownloadBackend, :mode}, :block)

    on_exit(fn ->
      :persistent_term.erase({BlockingDownloadBackend, :test_pid})
      :persistent_term.erase({BlockingDownloadBackend, :mode})
    end)

    {:ok, mgr} = TransferManager.start_link(name: nil, backend: BlockingDownloadBackend)

    {:ok, tr} =
      TransferManager.start_download(
        "sess-cancel",
        %{host_id: "local", session_id: "s1", block_id: "b1", remote_path: "/tmp/slow.bin"},
        server: mgr
      )

    assert_receive {:fake_client, client_pid}, 1_000
    assert_receive {:download_started, worker_pid, progress_pid, staging_dir}, 1_000
    assert File.dir?(staging_dir)

    client_mon = Process.monitor(client_pid)
    worker_mon = Process.monitor(worker_pid)
    progress_mon = Process.monitor(progress_pid)

    assert :ok == TransferManager.cancel_transfer("sess-cancel", tr.id, mgr)

    # Worker, linked progress proxy, and linked SDK client must all exit without leaks
    assert_receive {:DOWN, ^worker_mon, :process, ^worker_pid, _}, 1_000
    assert_receive {:DOWN, ^progress_mon, :process, ^progress_pid, _}, 1_000
    assert_receive {:DOWN, ^client_mon, :process, ^client_pid, _}, 1_000
    refute File.exists?(staging_dir)

    # Manager termination also cleans up active workers and staging directories
    {:ok, _tr2} =
      TransferManager.start_download(
        "sess-stop",
        %{host_id: "local", session_id: "s1", block_id: "b1", remote_path: "/tmp/slow2.bin"},
        server: mgr
      )

    assert_receive {:fake_client, client2}, 1_000
    assert_receive {:download_started, worker2, progress2, staging_dir2}, 1_000
    mon2 = Process.monitor(progress2)
    cmon2 = Process.monitor(client2)
    wmon2 = Process.monitor(worker2)

    GenServer.stop(mgr)
    assert_receive {:DOWN, ^wmon2, :process, ^worker2, _}, 1_000
    assert_receive {:DOWN, ^mon2, :process, ^progress2, _}, 1_000
    assert_receive {:DOWN, ^cmon2, :process, ^client2, _}, 1_000
    refute File.exists?(staging_dir2)
  end

  test "P1 #4 Transfers.Manager bounds retained transfer history across repeated transfers" do
    :persistent_term.put({BlockingDownloadBackend, :test_pid}, self())
    :persistent_term.put({BlockingDownloadBackend, :mode}, :instant)

    on_exit(fn ->
      :persistent_term.erase({BlockingDownloadBackend, :test_pid})
      :persistent_term.erase({BlockingDownloadBackend, :mode})
    end)

    {:ok, mgr} = TransferManager.start_link(name: nil, backend: BlockingDownloadBackend)

    for i <- 1..25 do
      {:ok, _tr} =
        TransferManager.start_download(
          "sess-hist",
          %{host_id: "local", session_id: "s1", block_id: "b1", remote_path: "/tmp/f#{i}.txt"},
          server: mgr,
          notify_pid: self()
        )

      assert_receive {:transfer_update, %{status: :ready, download_token: tok}}, 1_000

      assert {:ok, %{staged_path: path, dir: dir}} =
               TransferManager.redeem_download(tok, "sess-hist", mgr)

      assert_receive {:transfer_update, %{status: :downloaded, id: id, download_token: nil}}
      assert {:error, :not_cancellable} = TransferManager.cancel_transfer("sess-hist", id, mgr)
      assert File.exists?(path)
      File.rm(path)
      if dir, do: File.rm_rf(dir)
    end

    retained = TransferManager.list_transfers("sess-hist", mgr)
    assert length(retained) <= 20
  end
end
