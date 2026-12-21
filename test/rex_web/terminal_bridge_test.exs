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

  defmodule SlowWriteBackend do
    def start_client(_opts), do: RexWeb.RexBackend.Fake.start_client([])
    def stop_client(c), do: RexWeb.RexBackend.Fake.stop_client(c)
    def await_ready(c, o), do: RexWeb.RexBackend.Fake.await_ready(c, o)
    def bind_target(c, s, b), do: RexWeb.RexBackend.Fake.bind_target(c, s, b)
    def terminal_size(c, t), do: RexWeb.RexBackend.Fake.terminal_size(c, t)
    def subscribe_stream(c, t, o), do: RexWeb.RexBackend.Fake.subscribe_stream(c, t, o)
    def ack_stream(s, n), do: RexWeb.RexBackend.Fake.ack_stream(s, n)
    def unsubscribe_stream(s), do: RexWeb.RexBackend.Fake.unsubscribe_stream(s)

    def write(_client, _target, data) do
      pid = :persistent_term.get({__MODULE__, :gate_pid})
      send(pid, {:write_started, self()})

      receive do
        :finish_write -> {:ok, byte_size(data)}
      after
        2_000 -> {:error, :timeout}
      end
    end
  end

  test "TerminalBridge processes browser ACKs while a write RPC is in flight" do
    :persistent_term.put({SlowWriteBackend, :gate_pid}, self())
    on_exit(fn -> :persistent_term.erase({SlowWriteBackend, :gate_pid}) end)

    {:ok, bridge} =
      TerminalBridge.start_link(
        backend: SlowWriteBackend,
        socket_pid: self(),
        rex_session_id: "session:fake-1",
        block_id: "block:fake-term-1",
        generation: 1
      )

    assert_receive {:fake_subscribed, ^bridge, ref, _target}
    send(bridge, {:rex_ex, ref, {:ready, %{channel_nonce: 42, starts_at: :beginning}}})
    send(bridge, {:rex_ex, ref, {:data, minimal_snapshot()}})
    assert_receive {:bridge_binary, <<1, 1::big-64, _::binary>>}
    TerminalBridge.browser_ack(bridge, 1)
    assert_receive {:fake_ack_stream, ^ref, 1}

    # Dispatch a slow write; while it is blocked, live output and browser_ack must proceed
    TerminalBridge.dispatch_input(bridge, "slow")
    assert_receive {:write_started, writer_pid}, 1_000

    send(bridge, {:rex_ex, ref, {:data, "while-writing"}})
    assert_receive {:bridge_binary, <<2, 2::big-64, "while-writing">>}, 1_000
    TerminalBridge.browser_ack(bridge, 2)
    assert_receive {:fake_ack_stream, ^ref, 1}, 1_000

    TerminalBridge.dispatch_input(bridge, "queued")
    TerminalBridge.set_writable(bridge, false)
    assert_receive {:bridge_control, %{type: "input_result", error: "read_only"}}
    send(writer_pid, :finish_write)
    assert_receive {:bridge_control, %{type: "input_result", ok: true}}, 1_000
    refute_receive {:write_started, _}
    GenServer.stop(bridge)
  end

  test "queue bounds, resize coalescing and expired work" do
    s = %TerminalBridge{
      rpc_worker: :busy,
      writable: true,
      socket_pid: self(),
      snapshot_seq: 1,
      acked_seq: 1
    }

    now = System.monotonic_time(:millisecond)

    {:noreply, _} =
      TerminalBridge.handle_cast({:dispatch_input, "expired", now - 6000}, %{s | rpc_worker: nil})

    assert_receive {:bridge_control, %{error: "queue_timeout"}}

    paste = String.duplicate("x", RexWeb.Config.limit(:max_paste_bytes))
    {:noreply, first} = TerminalBridge.handle_cast({:dispatch_paste, paste, now}, s)
    {:noreply, full} = TerminalBridge.handle_cast({:dispatch_paste, paste, now}, first)
    assert {:noreply, ^full} = TerminalBridge.handle_cast({:dispatch_input, "x", now}, full)
    assert_receive {:bridge_control, %{error: "queue_full"}}

    s =
      Enum.reduce(1..100, s, fn _, acc ->
        {:noreply, next} = TerminalBridge.handle_cast({:dispatch_resize, 80, 24, [], now}, acc)
        next
      end)

    assert :queue.len(s.rpc_queue) == 1

    s =
      Enum.reduce(1..64, s, fn _, acc ->
        {:noreply, next} = TerminalBridge.handle_cast({:dispatch_input, "a", now}, acc)
        next
      end)

    assert :queue.len(s.rpc_queue) == 64
    assert_receive {:bridge_control, %{error: "queue_full"}}
    {:noreply, s} = TerminalBridge.handle_cast({:set_writable, false}, s)
    assert :queue.is_empty(s.rpc_queue)
    assert s.rpc_bytes == 0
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
