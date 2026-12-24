defmodule RexWeb.SSHTrustAndTunnelTest do
  use ExUnit.Case, async: true

  alias RexWeb.HostProfile
  alias RexWeb.SSH.{Trust, Tunnel}

  test "M29 Tunnel builds strict structured OpenSSH arguments without shell interpolation" do
    {:ok, profile} =
      HostProfile.new(%{
        id: "prod-1",
        name: "Prod 1",
        kind: :ssh,
        ssh_host: "10.20.30.40",
        ssh_user: "rexop",
        ssh_port: 2222,
        remote_socket_path: "/run/user/1000/rex/rex.sock",
        identity_file: "/run/secrets/prod_key",
        known_hosts_path: "/var/lib/rexweb/known_hosts",
        expected_host_id: "rex-prod-1"
      })

    args =
      Tunnel.build_ssh_args(
        profile,
        "/run/rexweb/bridge-prod-1.sock",
        "/run/user/1000/rex/rex.sock",
        "/var/lib/rexweb/known_hosts"
      )

    assert "-F" in args
    assert "/dev/null" in args
    assert "-N" in args
    assert "-T" in args
    assert "StrictHostKeyChecking=yes" in args
    assert "BatchMode=yes" in args
    refute "ClearAllForwardings=yes" in args
    assert "ForwardAgent=no" in args
    assert "ForwardX11=no" in args
    assert "PermitLocalCommand=no" in args
    assert "ControlMaster=no" in args
    assert "ControlPath=none" in args
    assert "ExitOnForwardFailure=yes" in args
    assert "IdentitiesOnly=yes" in args
    assert "UserKnownHostsFile=/var/lib/rexweb/known_hosts" in args
    assert "GlobalKnownHostsFile=/dev/null" in args
    assert "/run/rexweb/bridge-prod-1.sock:/run/user/1000/rex/rex.sock" in args
    assert Enum.take(args, -2) == ["--", "rexop@10.20.30.40"]

    disc_args = Tunnel.build_discovery_args(profile, "/var/lib/rexweb/known_hosts")
    assert "-F" in disc_args
    assert "ClearAllForwardings=yes" in disc_args
    assert "StrictHostKeyChecking=yes" in disc_args

    assert Enum.take(disc_args, -6) == [
             "--",
             "rexop@10.20.30.40",
             "rex",
             "server",
             "status",
             "--json"
           ]
  end

  test "M30 Trust enforces explicit approval, 0600 permissions, conflict refusal, and reset" do
    dir = Path.join(System.tmp_dir!(), "rexweb-trust-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    kh_path = Path.join(dir, "known_hosts")

    key_a = %{
      host: "build.internal",
      port: 2222,
      key_type: "ssh-ed25519",
      fingerprint: "SHA256:aaa",
      entry_line: "[build.internal]:2222 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKeyAAAA"
    }

    key_b = %{
      host: "build.internal",
      port: 2222,
      key_type: "ssh-ed25519",
      fingerprint: "SHA256:bbb",
      entry_line: "[build.internal]:2222 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKeyBBBB"
    }

    assert Trust.lookup_known_keys("build.internal", 2222, kh_path) == []
    assert :ok == Trust.approve_host_key(key_a, kh_path)

    {:ok, %{mode: mode}} = File.stat(kh_path)
    assert Bitwise.band(mode, 0o077) == 0

    assert [line] = Trust.lookup_known_keys("build.internal", 2222, kh_path)
    assert line == key_a.entry_line

    # Refuses to silently overwrite pinned key with a different key
    assert {:error, :host_key_already_pinned} == Trust.approve_host_key(key_b, kh_path)

    # Explicit trust reset clears the entry and allows re-approval
    assert :ok == Trust.reset_host_key("build.internal", 2222, kh_path)
    assert Trust.lookup_known_keys("build.internal", 2222, kh_path) == []
    assert :ok == Trust.approve_host_key(key_b, kh_path)
    assert [key_b.entry_line] == Trust.lookup_known_keys("build.internal", 2222, kh_path)
  end

  test "an obsolete SSH key or Rex identity cannot be approved after credentials change" do
    registry =
      start_supervised!({RexWeb.HostRegistry, name: :revision_test_registry, profiles: []})

    dir = Path.join(System.tmp_dir!(), "rexweb-revision-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    path = Path.join(dir, "known_hosts")

    attrs = %{
      id: "ssh",
      name: "SSH",
      kind: :ssh,
      ssh_host: "localhost",
      ssh_user: "operator",
      identity_file: "/keys/a",
      known_hosts_path: path
    }

    assert {:ok, profile} = RexWeb.HostRegistry.put_profile(attrs, registry)

    assert {:ok, %{revision: same}} =
             RexWeb.HostRegistry.put_profile(%{attrs | name: "Renamed"}, registry)

    assert same == profile.revision

    key = %{
      host: "localhost",
      port: 22,
      revision: profile.revision,
      entry_line: "localhost ssh-ed25519 YWJj"
    }

    assert {:ok, changed} =
             RexWeb.HostRegistry.put_profile(%{attrs | identity_file: "/keys/b"}, registry)

    refute changed.revision == profile.revision

    assert {:error, :host_reconfigured} =
             RexWeb.SSH.Manager.approve_host_key("ssh", key, registry: registry)

    assert {:error, :host_reconfigured} =
             RexWeb.HostRegistry.put_profile_if_current(
               Map.put(attrs, :expected_host_id, "stale"),
               profile.revision,
               registry
             )

    refute File.exists?(path)
  end

  test "SSH commands enforce an elapsed deadline and cancel the subprocess" do
    assert ["-s", "KILL", "5.0", "/usr/bin/ssh-keyscan", "-T", "5", "--", "host"] ==
             RexWeb.SSH.Command.build_args(5_000, "/usr/bin/ssh-keyscan", [
               "-T",
               "5",
               "--",
               "host"
             ])

    assert ["-s", "KILL", "0.075", "/bin/sleep", "30"] ==
             RexWeb.SSH.Command.build_args(75, "/bin/sleep", ["30"])

    assert {:error, :ssh_command_timeout} =
             RexWeb.SSH.Command.run(System.find_executable("sleep"), ["30"], 75)

    parent = self()

    {pid, monitor} =
      spawn_monitor(fn ->
        result = RexWeb.SSH.Command.run(System.find_executable("sleep"), ["30"], 10_000)
        send(parent, {:result, result})
      end)

    send(pid, :cancel_ssh_command)
    assert_receive {:result, {:error, :ssh_command_cancelled}}, 2_000
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}
  end

  test "Tunnel.classify_ssh_exit distinguishes local socket bind, key access, and forwarding errors from auth failure" do
    assert :local_socket_bind_failed ==
             Tunnel.classify_ssh_exit(
               255,
               "unix_listener: cannot bind to path /run/rexweb/bridge-1.sock: Permission denied\nCould not request local forwarding.\n"
             )

    assert :identity_file_not_accessible ==
             Tunnel.classify_ssh_exit(
               255,
               "Warning: Identity file /run/keys/missing not accessible: No such file or directory.\nuser@host: Permission denied (publickey).\n"
             )

    assert :identity_file_permissions ==
             Tunnel.classify_ssh_exit(
               255,
               "Permissions 0644 for '/run/keys/key' are too open.\nWARNING: UNPROTECTED PRIVATE KEY FILE!\nuser@host: Permission denied (publickey).\n"
             )

    assert :port_forwarding_failed ==
             Tunnel.classify_ssh_exit(
               255,
               "channel 0: open failed: administratively prohibited: open failed\nCould not request local forwarding.\n"
             )

    assert :permission_denied ==
             Tunnel.classify_ssh_exit(255, "raven@raven.lan: Permission denied (publickey).\n")

    assert :host_key_verification_failed ==
             Tunnel.classify_ssh_exit(255, "Host key verification failed.\n")
  end

  test "Trust classifies ssh-keyscan DNS and transport errors instead of collapsing them to ssh_keyscan_failed" do
    assert :dns_resolution_failed ==
             Trust.classify_keyscan_exit(
               1,
               "getaddrinfo raven.lan: Name or service not known\n"
             )

    assert :dns_resolution_failed ==
             Trust.classify_keyscan_exit(
               1,
               "getaddrinfo raven.lan: Temporary failure in name resolution\n"
             )

    assert :dns_resolution_failed ==
             Trust.classify_keyscan_exit(
               1,
               "getaddrinfo raven.lan: Name does not resolve\n"
             )

    assert :connection_refused ==
             Trust.classify_keyscan_exit(1, "connect (raven.lan): Connection refused\n")

    assert :ssh_connection_timeout ==
             Trust.classify_keyscan_exit(1, "connect (raven.lan): Connection timed out\n")

    assert :ssh_keyscan_failed == Trust.classify_keyscan_exit(1, "")

    dir = Path.join(System.tmp_dir!(), "rexweb-keyscan-dns-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    fake_keyscan = Path.join(dir, "fake-keyscan")

    File.write!(fake_keyscan, """
    #!/bin/sh
    echo "getaddrinfo raven.lan: Name or service not known" >&2
    exit 1
    """)

    File.chmod!(fake_keyscan, 0o700)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :dns_resolution_failed} =
                 Trust.probe_host_keys("raven.lan", 22, keyscan_bin: fake_keyscan)
      end)

    assert log =~ "reason=dns_resolution_failed"
    refute log =~ "Name or service not known"
  end

  test "Trust rejects newline injection and invalid keys, preserves multi-host lines, and handles comments" do
    dir = Path.join(System.tmp_dir!(), "rexweb-trust-sec-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    kh_path = Path.join(dir, "known_hosts")

    assert {:error, :invalid_host_key} ==
             Trust.approve_host_key(
               %{
                 host: "build.internal",
                 port: 22,
                 entry_line: "build.internal ssh-ed25519 YWJj\n* ssh-ed25519 YWJj"
               },
               kh_path
             )

    assert {:error, :invalid_host_key} ==
             Trust.approve_host_key(
               %{host: "build.internal", port: 22, entry_line: "build.internal ssh-dss YWJj"},
               kh_path
             )

    assert {:error, :invalid_host_key} ==
             Trust.approve_host_key(
               %{host: "build.internal", port: 22, entry_line: "build.internal ssh-ed25519 !!!"},
               kh_path
             )

    # Multi-host line with trailing comment
    File.write!(kh_path, "host-a,host-b ssh-ed25519 YWJj trailing-comment\n")
    assert length(Trust.lookup_known_keys("host-a", 22, kh_path)) == 1
    assert :ok == Trust.reset_host_key("host-a", 22, kh_path)
    assert Trust.lookup_known_keys("host-a", 22, kh_path) == []
    assert [remaining] = Trust.lookup_known_keys("host-b", 22, kh_path)
    assert remaining == "host-b ssh-ed25519 YWJj trailing-comment"
  end

  test "HostProfile rejects colons/whitespace in SSH remote_socket_path and allows blank ssh_port" do
    assert {:error, :invalid_ssh_profile} ==
             HostProfile.new(%{
               id: "bad-fwd",
               name: "Bad Fwd",
               kind: :ssh,
               ssh_host: "host.internal",
               remote_socket_path: "/run/x:127.0.0.1:8080"
             })

    assert {:error, :invalid_ssh_profile} ==
             HostProfile.new(%{
               id: "bad-kh",
               name: "Bad KH",
               kind: :ssh,
               ssh_host: "host.internal",
               known_hosts_path: "/tmp/my known_hosts"
             })

    assert {:ok, %HostProfile{ssh_port: 22, expected_host_id: nil}} =
             HostProfile.new(%{
               id: "ok-ssh",
               name: "OK SSH",
               kind: :ssh,
               ssh_host: "host.internal",
               ssh_port: "",
               use_ssh_agent: "true"
             })

    assert {:ok, %HostProfile{expected_host_id: nil}} =
             HostProfile.new(%{
               id: "ok-local",
               name: "OK Local",
               kind: :local_unix,
               socket_path: "/tmp/a..b.sock",
               expected_host_id: "ignored"
             })
  end
end
