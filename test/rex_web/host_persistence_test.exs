defmodule RexWeb.HostPersistenceTest do
  use ExUnit.Case, async: true

  alias RexWeb.{HostProfile, HostRegistry}

  defp tmp_db_path do
    dir = Path.join(System.tmp_dir!(), "rexweb-m27-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    Path.join(dir, "rexweb.db")
  end

  test "M27 HostProfile validates :ssh profiles, rejects inline private keys/secrets, and hides sensitive paths" do
    # Valid SSH profile with mounted key path reference
    assert {:ok, %HostProfile{kind: :ssh, ssh_port: 2222} = p} =
             HostProfile.new(%{
               id: "remote-a",
               name: "Remote Build Box",
               kind: :ssh,
               ssh_host: "build.internal",
               ssh_user: "rexop",
               ssh_port: 2222,
               remote_socket_path: "/run/user/1000/rex/rex.sock",
               identity_file: "/run/secrets/id_ed25519",
               known_hosts_path: "/var/lib/rexweb/known_hosts",
               expected_host_id: "rex-host-uuid-1",
               use_ssh_agent: false
             })

    pub = HostProfile.public_summary(p, "remote-a")
    assert pub.id == "remote-a"
    assert pub.default? == true
    assert pub.ssh_host == "build.internal"
    assert pub.ssh_user == "rexop"
    assert pub.ssh_port == 2222
    assert pub.has_identity_file == true
    assert pub.has_remote_socket_path == true
    assert pub.has_expected_host_id == true
    refute Map.has_key?(pub, :identity_file)
    refute Map.has_key?(pub, :known_hosts_path)
    refute Map.has_key?(pub, :remote_socket_path)
    refute Map.has_key?(pub, :socket_path)

    # Rejects inline private keys, passwords, passphrases, and PEM blobs in any field
    for bad <- [
          %{id: "s1", name: "S1", kind: :ssh, ssh_host: "h1", private_key: "secret"},
          %{id: "s2", name: "S2", kind: :ssh, ssh_host: "h1", password: "pw"},
          %{id: "s3", name: "S3", kind: :ssh, ssh_host: "h1", passphrase: "pp"},
          %{
            id: "s4",
            name: "S4",
            kind: :ssh,
            ssh_host: "h1",
            identity_file: "-----BEGIN OPENSSH PRIVATE KEY-----\n..."
          }
        ] do
      assert {:error, :private_key_not_allowed_in_profile} == HostProfile.new(bad)
    end

    # Rejects OpenSSH option injection via leading dashes and path traversal
    assert {:error, :invalid_ssh_profile} ==
             HostProfile.new(%{
               id: "inj",
               name: "Inj",
               kind: :ssh,
               ssh_host: "-oProxyCommand=id"
             })

    assert {:error, :invalid_ssh_profile} ==
             HostProfile.new(%{
               id: "inj-u",
               name: "InjU",
               kind: :ssh,
               ssh_host: "valid.host",
               ssh_user: "-root"
             })

    assert {:error, :invalid_ssh_profile} ==
             HostProfile.new(%{
               id: "trav",
               name: "Trav",
               kind: :ssh,
               ssh_host: "valid.host",
               identity_file: "/run/secrets/../etc/shadow"
             })
  end

  test "M27 HostRegistry persists profiles, default host, and preferences in SQLite across restarts" do
    db_path = tmp_db_path()

    # Boot 1: no local host assumed; starts cleanly with empty registry
    {:ok, reg1} = HostRegistry.start_link(name: nil, db_path: db_path, no_local_host?: true)
    assert HostRegistry.list_public(reg1) == []
    assert HostRegistry.default_host_id(reg1) == nil

    # Add bridge + ssh profiles; first enabled host becomes default
    assert {:ok, _} =
             HostRegistry.put_profile(
               %{
                 id: "bridge-prod",
                 name: "Prod Bridge",
                 kind: :bridge,
                 socket_path: "/run/rexweb/prod.sock",
                 expected_host_id: "prod-host-id"
               },
               reg1
             )

    assert HostRegistry.default_host_id(reg1) == "bridge-prod"

    assert {:ok, _} =
             HostRegistry.put_profile(
               %{
                 id: "ssh-dev",
                 name: "Dev SSH",
                 kind: :ssh,
                 ssh_host: "dev.internal",
                 ssh_user: "operator",
                 ssh_port: 2200,
                 identity_file: "/run/secrets/dev_key"
               },
               reg1
             )

    assert {:error, :rex_host_identity_unpinned} == HostRegistry.client_opts("ssh-dev", reg1)
    assert :ok == HostRegistry.set_default_host("ssh-dev", reg1)
    assert HostRegistry.default_host_id(reg1) == "ssh-dev"
    assert :ok == HostRegistry.put_preference("theme", "nordic", reg1)

    GenServer.stop(reg1)

    # Verify DB file has restrictive 0600 permissions
    {:ok, %{mode: mode}} = File.stat(db_path)
    assert Bitwise.band(mode, 0o077) == 0

    # Boot 2: restart against same SQLite DB — all profiles, default host, and preferences survive
    {:ok, reg2} = HostRegistry.start_link(name: nil, db_path: db_path, no_local_host?: true)
    assert HostRegistry.default_host_id(reg2) == "ssh-dev"
    assert HostRegistry.get_preference("theme", reg2) == "nordic"

    ids = HostRegistry.list_public(reg2) |> Enum.map(& &1.id)
    assert ids == ["bridge-prod", "ssh-dev"]

    assert {:ok, ssh_loaded} = HostRegistry.fetch_enabled("ssh-dev", reg2)
    assert ssh_loaded.ssh_host == "dev.internal"
    assert ssh_loaded.ssh_port == 2200
    assert ssh_loaded.identity_file == "/run/secrets/dev_key"

    # Cannot remove current default host, but can remove non-default host
    assert {:error, :cannot_remove_default_host} == HostRegistry.remove_profile("ssh-dev", reg2)
    assert :ok == HostRegistry.remove_profile("bridge-prod", reg2)
    GenServer.stop(reg2)

    # Boot 3: deletion persisted across restart
    {:ok, reg3} = HostRegistry.start_link(name: nil, db_path: db_path, no_local_host?: true)
    assert Enum.map(HostRegistry.list_public(reg3), & &1.id) == ["ssh-dev"]
    GenServer.stop(reg3)
  end

  test "M27 declarative host configuration validates strictly and rejects invalid configs without fallback" do
    valid_decl = %{
      "default_host" => "remote-1",
      "hosts" => [
        %{
          "id" => "remote-1",
          "name" => "Remote 1",
          "kind" => "ssh",
          "ssh_host" => "10.0.0.10",
          "ssh_user" => "rex"
        },
        %{
          "id" => "bridge-1",
          "name" => "Bridge 1",
          "kind" => "bridge",
          "socket_path" => "/run/rex/bridge.sock",
          "expected_host_id" => "host-1"
        }
      ]
    }

    assert {:ok, %{profiles: [_, _], default_host: "remote-1"}} =
             HostRegistry.validate_declarative_config(valid_decl)

    db_path = tmp_db_path()

    {:ok, reg} =
      HostRegistry.start_link(
        name: nil,
        db_path: db_path,
        declarative_hosts: valid_decl,
        no_local_host?: true
      )

    assert HostRegistry.default_host_id(reg) == "remote-1"
    assert Enum.map(HostRegistry.list_public(reg), & &1.id) == ["bridge-1", "remote-1"]
    GenServer.stop(reg)

    # Duplicate host IDs rejected
    assert {:error, {:duplicate_host_id, "dup"}} =
             HostRegistry.validate_declarative_config([
               %{"id" => "dup", "name" => "A", "kind" => "local_unix"},
               %{"id" => "dup", "name" => "B", "kind" => "local_unix"}
             ])

    # Unknown default_host rejected
    assert {:error, {:unknown_default_host, "missing"}} =
             HostRegistry.validate_declarative_config(%{
               "default_host" => "missing",
               "hosts" => [%{"id" => "a", "name" => "A", "kind" => "local_unix"}]
             })

    # Disabled default_host rejected
    assert {:error, {:default_host_disabled, "a"}} =
             HostRegistry.validate_declarative_config(%{
               "default_host" => "a",
               "hosts" => [
                 %{"id" => "a", "name" => "A", "kind" => "local_unix", "enabled" => false}
               ]
             })

    # Invalid host entry fails closed
    assert {:error, :private_key_not_allowed_in_profile} =
             HostRegistry.validate_declarative_config([
               %{
                 "id" => "bad",
                 "name" => "Bad",
                 "kind" => "ssh",
                 "ssh_host" => "h",
                 "private_key" => "k"
               }
             ])
  end
end
