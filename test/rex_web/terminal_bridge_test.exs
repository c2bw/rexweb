defmodule RexWeb.TerminalBridgeTest do
  use ExUnit.Case, async: false

  alias RexWeb.TerminalBridge

  setup do
    Application.put_env(:rex_web, :fake_test_pid, self())

    on_exit(fn ->
      Application.delete_env(:rex_web, :fake_test_pid)
    end)

    :ok
  end

  defp minimal_snapshot do
    <<"GHOSTSNP", 1::little-unsigned-16, 6::little-unsigned-16, 0::little-unsigned-32,
      0::little-unsigned-32>>
  end

  test "streams snapshot + live output and enforces end-to-end backpressure via browser ack" do
    {:ok, bridge} =
      TerminalBridge.start_link(
        backend: RexWeb.RexBackend.Fake,
        socket_pid: self(),
        rex_session_id: "session:fake-1",
        block_id: "block:fake-term-1",
        writable: true,
        generation: 1
      )

    assert_receive {:fake_client_started, client_pid}

    assert_receive {:fake_subscribed, ^bridge, sub_ref,
                    %{session_id: "session:fake-1", block_id: "block:fake-term-1"}}

    assert_receive {:bridge_control, %{type: "ready", generation: 1, cols: 80, rows: 24}}

    nonce = 12_345_678_901_234_567_890
    send(bridge, {:rex_ex, sub_ref, {:ready, %{channel_nonce: nonce, starts_at: :beginning}}})

    # Send snapshot + resize APC in one upstream chunk
    snap = minimal_snapshot()

    apc =
      <<0x1B, ?_, "rex1;", Integer.to_string(nonce)::binary,
        ";{\"type\":\"resize\",\"cols\":90,\"rows\":28}", 0x1B, ?\\>>

    send(bridge, {:rex_ex, sub_ref, {:data, snap <> apc}})

    assert_receive {:bridge_binary, <<0x01, 1::big-unsigned-64, ^snap::binary>>}
    assert_receive {:bridge_control, %{type: "snapshot_end", seq: "1"}}
    assert_receive {:bridge_control, %{type: "resize", cols: 90, rows: 28}}

    # SDK ack MUST NOT have been sent before browser ack
    refute_receive {:fake_ack_stream, ^sub_ref, _}, 50

    # Browser acks seq 1 -> SDK ack is released!
    TerminalBridge.browser_ack(bridge, 1)
    assert_receive {:fake_ack_stream, ^sub_ref, 1}

    # Live output chunk
    send(bridge, {:rex_ex, sub_ref, {:data, "hello live\r\n"}})
    assert_receive {:bridge_binary, <<0x02, 2::big-unsigned-64, "hello live\r\n">>}
    refute_receive {:fake_ack_stream, ^sub_ref, _}, 50

    # Duplicate/future acks do not release credit
    TerminalBridge.browser_ack(bridge, 1)
    TerminalBridge.browser_ack(bridge, 99)
    refute_receive {:fake_ack_stream, ^sub_ref, _}, 50

    # Valid ack releases SDK credit
    TerminalBridge.browser_ack(bridge, 2)
    assert_receive {:fake_ack_stream, ^sub_ref, 1}

    # Input & resize validation
    assert {:ok, 5} = TerminalBridge.send_input(bridge, "ls -l")
    assert_receive {:fake_write, _, "ls -l"}
    assert {:error, :invalid_utf8} = TerminalBridge.send_input(bridge, <<0xFF, 0xFE>>)

    assert {:ok, :resized} = TerminalBridge.request_resize(bridge, 120, 40)
    assert_receive {:fake_request_size, _, 120, 40, []}
    assert {:error, :dimensions_out_of_range} = TerminalBridge.request_resize(bridge, 5, 5)

    # Clean shutdown unsubscribes and stops dedicated client
    GenServer.stop(bridge)
    assert_receive {:fake_unsubscribed, ^sub_ref}
    assert_receive {:fake_client_stopped, ^client_pid}
  end

  test "stages a snapshot across more than one credit window and keeps live credit in FIFO order" do
    {bridge, ref} = start_fixture()

    record = <<1::little-16, 300::little-32, 0::little-32, :binary.copy("x", 300)::binary>>
    <<header::binary-size(10), finish::binary>> = minimal_snapshot()
    stage = header <> record

    for <<chunk::binary-size(10) <- stage>> do
      send(bridge, {:rex_ex, ref, {:data, chunk}})
      assert_receive {:fake_ack_stream, ^ref, 1}
    end

    send(bridge, {:rex_ex, ref, {:data, finish}})
    assert_receive {:bridge_binary, <<1, 1::big-64, _::binary>>}
    assert_receive {:bridge_control, %{type: "snapshot_end", seq: "1"}}
    assert {:error, :not_hydrated} = TerminalBridge.send_input(bridge, "before hydration")
    TerminalBridge.browser_ack(bridge, 1)
    assert_receive {:fake_ack_stream, ^ref, 1}

    send(bridge, {:rex_ex, ref, {:data, "output"}})

    send(
      bridge,
      {:rex_ex, ref, {:data, "\e_rex1;42;{\"type\":\"resize\",\"cols\":90,\"rows\":28}\e\\"}}
    )

    assert_receive {:bridge_binary, <<2, 2::big-64, "output">>}
    assert_receive {:bridge_control, %{type: "resize", cols: 90}}
    refute_receive {:fake_ack_stream, ^ref, _}, 30
    TerminalBridge.browser_ack(bridge, 2)
    assert_receive {:fake_ack_stream, ^ref, 2}

    GenServer.stop(bridge)
  end

  test "an upstream close drains output already sent to the browser" do
    {bridge, ref} = start_fixture()
    mon = Process.monitor(bridge)
    send(bridge, {:rex_ex, ref, {:data, minimal_snapshot() <> "last output"}})
    send(bridge, {:rex_ex, ref, :closed})
    assert_receive {:bridge_binary, <<2, 2::big-64, "last output">>}
    refute_receive {:bridge_control, %{type: "closed"}}, 30
    TerminalBridge.browser_ack(bridge, 2)
    assert_receive {:bridge_control, %{type: "closed"}}
    assert_receive {:DOWN, ^mon, :process, ^bridge, :normal}
  end

  defp start_fixture do
    {:ok, bridge} =
      TerminalBridge.start_link(
        backend: RexWeb.RexBackend.Fake,
        socket_pid: self(),
        rex_session_id: "session:fake-1",
        block_id: "block:fake-term-1",
        generation: 1
      )

    assert_receive {:fake_subscribed, ^bridge, ref, _target}
    send(bridge, {:rex_ex, ref, {:ready, %{channel_nonce: 42, starts_at: :beginning}}})
    {bridge, ref}
  end
end
