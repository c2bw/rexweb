defmodule RexWeb.SSHForwardTest do
  use ExUnit.Case, async: true
  alias RexWeb.{HostProfile, SSH.Tunnel}

  defp profile(identity \\ nil) do
    {:ok, profile} =
      HostProfile.new(%{
        id: "fixture",
        name: "Fixture",
        kind: :ssh,
        ssh_host: "127.0.0.1",
        ssh_user: "root",
        ssh_port: 2222,
        identity_file: identity,
        remote_socket_path: "/fixture/remote"
      })

    profile
  end

  defp args(identity \\ nil),
    do:
      Tunnel.build_ssh_args(
        profile(identity),
        "/fixture/local",
        "/fixture/remote",
        "/fixture/known"
      )

  test "host errors distinguish transport, tunnel and Rex failures without exposing backend output" do
    alias RexWebWeb.WorkspaceLive.HostHandlers

    reason =
      Tunnel.classify_ssh_exit(255, "connect to host fixture port 22: Connection timed out")

    assert HostHandlers.format_host_error(reason) =~ "connecting to the host"
    assert HostHandlers.format_host_error(:connect_timeout) =~ "tunnel socket"
    message = HostHandlers.format_host_error({:rex_probe_failed, "backend details"})
    assert message =~ "Rex did not respond"
    refute message =~ "backend details"
  end

  if System.find_executable("ssh") do
    test "effective OpenSSH configuration preserves only the requested socket forward" do
      {config, 0} = System.cmd("ssh", ["-G" | args()])

      assert Regex.scan(~r/^localforward .*$/m, config) == [
               ["localforward /fixture/local /fixture/remote"]
             ]

      {discovery, 0} =
        System.cmd("ssh", ["-G" | Tunnel.build_discovery_args(profile(), "/fixture/known")])

      assert discovery =~ "clearallforwardings yes"
      refute discovery =~ "localforward "
    end
  end

  if System.get_env("REXWEB_TEST_SSHD_IMAGE") do
    test "disposable sshd forwards Unix socket data in both directions" do
      args =
        Enum.map(args("/fixture/client"), fn
          "2222" -> "PORT"
          arg -> arg
        end)

      {output, status} =
        System.cmd("python3", ["test/support/ssh_forward.py", Jason.encode!(args)],
          stderr_to_stdout: true
        )

      assert status == 0, output
    end
  end
end
