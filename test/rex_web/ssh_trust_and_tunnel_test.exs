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

    assert "-N" in args
    assert "-T" in args
    assert "StrictHostKeyChecking=yes" in args
    assert "BatchMode=yes" in args
    assert "ExitOnForwardFailure=yes" in args
    assert "IdentitiesOnly=yes" in args
    assert "UserKnownHostsFile=/var/lib/rexweb/known_hosts" in args
    assert "GlobalKnownHostsFile=/dev/null" in args
    assert "/run/rexweb/bridge-prod-1.sock:/run/user/1000/rex/rex.sock" in args
    assert List.last(args) == "rexop@10.20.30.40"

    disc_args = Tunnel.build_discovery_args(profile, "/var/lib/rexweb/known_hosts")
    assert "StrictHostKeyChecking=yes" in disc_args
    assert Enum.take(disc_args, -5) == ["rexop@10.20.30.40", "rex", "server", "status", "--json"]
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
      entry_line: "[build.internal]:2222 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKeyA"
    }

    key_b = %{
      host: "build.internal",
      port: 2222,
      key_type: "ssh-ed25519",
      fingerprint: "SHA256:bbb",
      entry_line: "[build.internal]:2222 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKeyB"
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
end
