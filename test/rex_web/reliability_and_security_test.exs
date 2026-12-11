defmodule RexWeb.ReliabilityAndSecurityTest do
  use ExUnit.Case, async: false

  alias RexWeb.{Auth, TerminalBridge}

  setup do
    Application.put_env(:rex_web, :fake_test_pid, self())
    prev_limits = Application.get_env(:rex_web, :limits)
    prev_hash = Application.get_env(:rex_web, :operator_password_hash)

    password = "m4-test-secret-#{System.unique_integer([:positive])}"
    Application.put_env(:rex_web, :operator_password_hash, Auth.hash_password(password))

    on_exit(fn ->
      Application.delete_env(:rex_web, :fake_test_pid)

      if prev_limits,
        do: Application.put_env(:rex_web, :limits, prev_limits),
        else: Application.delete_env(:rex_web, :limits)

      Application.put_env(:rex_web, :operator_password_hash, prev_hash)
    end)

    %{password: password}
  end

  defp minimal_snapshot do
    <<"GHOSTSNP", 1::little-unsigned-16, 6::little-unsigned-16, 0::little-unsigned-32,
      0::little-unsigned-32>>
  end

  test "concurrent grant redemption race allows exactly one winner", %{password: password} do
    {:ok, token} =
      Auth.authenticate("operator", password, "race-ip-#{System.unique_integer([:positive])}")

    {:ok, %{grant: grant}} =
      Auth.issue_grant(token, %{rex_session_id: "s:race", block_id: "b:race"})

    results =
      1..10
      |> Enum.map(fn _ ->
        Task.async(fn -> Auth.redeem_grant(token, grant, self()) end)
      end)
      |> Task.await_many(5_000)

    winners = Enum.count(results, &match?({:ok, _}, &1))
    losers = Enum.count(results, &match?({:error, :invalid_grant}, &1))

    assert winners == 1
    assert losers == 9
  end

  test "slow consumer exceeding outstanding byte limit closes bridge explicitly with cleanup" do
    Application.put_env(:rex_web, :limits, %{
      max_outstanding_output_bytes: 128,
      ack_timeout_ms: 5_000
    })

    {:ok, bridge} =
      TerminalBridge.start_link(
        backend: RexWeb.RexBackend.Fake,
        socket_pid: self(),
        rex_session_id: "session:fake-1",
        block_id: "block:fake-term-1",
        writable: true,
        generation: 1
      )

    mon = Process.monitor(bridge)
    assert_receive {:fake_client_started, client_pid}
    assert_receive {:fake_subscribed, ^bridge, sub_ref, _}
    assert_receive {:bridge_control, %{type: "ready"}}

    send(bridge, {:rex_ex, sub_ref, {:ready, %{channel_nonce: 42, starts_at: :beginning}}})
    send(bridge, {:rex_ex, sub_ref, {:data, minimal_snapshot()}})
    assert_receive {:bridge_control, %{type: "snapshot_end"}}

    # Burst 256 bytes without browser ack -> exceeds 128 byte cap
    send(bridge, {:rex_ex, sub_ref, {:data, :binary.copy("A", 256)}})

    assert_receive {:bridge_error, "backpressure_overflow", _}
    refute_receive {:bridge_binary, <<2, _::binary>>}, 30
    assert_receive {:DOWN, ^mon, :process, ^bridge, :normal}
    assert_receive {:fake_unsubscribed, ^sub_ref}
    assert_receive {:fake_client_stopped, ^client_pid}
  end

  test "missing browser ack triggers ack_timeout and clean teardown" do
    Application.put_env(:rex_web, :limits, %{ack_timeout_ms: 80})

    {:ok, bridge} =
      TerminalBridge.start_link(
        backend: RexWeb.RexBackend.Fake,
        socket_pid: self(),
        rex_session_id: "session:fake-1",
        block_id: "block:fake-term-1",
        writable: true,
        generation: 1
      )

    mon = Process.monitor(bridge)
    assert_receive {:fake_client_started, client_pid}
    assert_receive {:fake_subscribed, ^bridge, sub_ref, _}
    assert_receive {:bridge_control, %{type: "ready"}}

    send(bridge, {:rex_ex, sub_ref, {:ready, %{channel_nonce: 99, starts_at: :beginning}}})
    send(bridge, {:rex_ex, sub_ref, {:data, minimal_snapshot() <> "hello"}})

    assert_receive {:bridge_error, "ack_timeout", _}, 1_000
    assert_receive {:DOWN, ^mon, :process, ^bridge, :normal}
    assert_receive {:fake_unsubscribed, ^sub_ref}
    assert_receive {:fake_client_stopped, ^client_pid}
  end

  test "read-only bridge rejects input, paste, and resize; demotion sends permission frame" do
    {:ok, bridge} =
      TerminalBridge.start_link(
        backend: RexWeb.RexBackend.Fake,
        socket_pid: self(),
        rex_session_id: "session:fake-1",
        block_id: "block:fake-term-1",
        writable: true,
        generation: 1
      )

    assert_receive {:bridge_control, %{type: "ready", writable: true}}

    # Demote via writer lease takeover
    TerminalBridge.set_writable(bridge, false)
    assert_receive {:bridge_control, %{type: "permission", writable: false}}

    assert {:error, :read_only} = TerminalBridge.send_input(bridge, "rm -rf /")
    assert {:error, :read_only} = TerminalBridge.send_paste(bridge, "pasted")
    assert {:error, :read_only} = TerminalBridge.request_resize(bridge, 100, 30)

    GenServer.stop(bridge)
  end

  test "oversized input and paste payloads are rejected before reaching RexEx" do
    Application.put_env(:rex_web, :limits, %{max_input_bytes: 16, max_paste_bytes: 32})

    {:ok, bridge} =
      TerminalBridge.start_link(
        backend: RexWeb.RexBackend.Fake,
        socket_pid: self(),
        rex_session_id: "session:fake-1",
        block_id: "block:fake-term-1",
        writable: true,
        generation: 1
      )

    assert_receive {:bridge_control, %{type: "ready"}}

    assert {:error, :input_too_large} = TerminalBridge.send_input(bridge, :binary.copy("x", 32))
    assert {:error, :paste_too_large} = TerminalBridge.send_paste(bridge, :binary.copy("y", 64))
    refute_receive {:fake_write, _, _}, 30
    refute_receive {:fake_paste, _, _}, 30

    GenServer.stop(bridge)
  end

  test "an incomplete snapshot is closed at its attachment deadline" do
    Application.put_env(:rex_web, :limits, %{snapshot_timeout_ms: 100})

    {:ok, bridge} =
      TerminalBridge.start_link(
        backend: RexWeb.RexBackend.Fake,
        socket_pid: self(),
        rex_session_id: "session:fake-1",
        block_id: "block:fake-term-1",
        generation: 1
      )

    monitor = Process.monitor(bridge)
    assert_receive {:fake_subscribed, ^bridge, ref, _target}
    send(bridge, {:rex_ex, ref, {:ready, %{channel_nonce: 42, starts_at: :beginning}}})
    send(bridge, {:rex_ex, ref, {:data, "GHOSTSNP"}})
    assert_receive {:bridge_error, "snapshot_timeout", _}, 1_000
    assert_receive {:DOWN, ^monitor, :process, ^bridge, :normal}
  end

  test "the socket rejects noncanonical or overflowing acknowledgement sequences" do
    socket = %RexWebWeb.Sockets.TerminalSocket{phase: :attached, bridge: self()}

    for seq <- [1, "0", "01", "+1", "-1", "18446744073709551616"] do
      text = Jason.encode!(%{type: "ack", seq: seq})

      assert {:push, {:text, response}, ^socket} =
               RexWebWeb.Sockets.TerminalSocket.handle_in({text, [opcode: :text]}, socket)

      assert %{"code" => "invalid_ack"} = Jason.decode!(response)
    end
  end
end
