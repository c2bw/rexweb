defmodule RexWeb.RexBackend.Fake do
  @moduledoc """
  Deterministic in-memory fake implementing `RexWeb.RexBackend` for unit and
  integration tests without requiring a live Rex server.
  """

  @behaviour RexWeb.RexBackend

  @impl true
  def start_client(opts) do
    test_pid = Keyword.get(opts, :test_pid) || Application.get_env(:rex_web, :fake_test_pid)

    pid =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    if is_pid(test_pid), do: send(test_pid, {:fake_client_started, pid})
    {:ok, pid}
  end

  @impl true
  def stop_client(client) when is_pid(client) do
    test_pid = Application.get_env(:rex_web, :fake_test_pid)
    send(client, :stop)
    if is_pid(test_pid), do: send(test_pid, {:fake_client_stopped, client})
    :ok
  end

  @impl true
  def await_ready(_client, _opts), do: :ok

  @impl true
  def readiness(client, opts), do: await_ready(client, opts)

  @impl true
  def server_version(_client) do
    {:ok, %{"rex_version" => "1.0.1-fake", "api_revision" => 31}}
  end

  @impl true
  def server_status(_client) do
    {:ok, %{"api_revision" => 31, "session_count" => 1}}
  end

  @impl true
  def list_sessions(_client) do
    {:ok,
     [
       %{"session_id" => "session:fake-1", "label" => "fake-session"}
     ]}
  end

  @impl true
  def create_session(_client, opts) do
    label = Keyword.get(opts, :label) || "new-session"
    {:ok, %{"session_id" => "session:fake-new", "label" => label}}
  end

  @impl true
  def destroy_session(_client, _session_id), do: :ok

  @impl true
  def rename_session(_client, _session_id, _label), do: :ok

  @impl true
  def move_session(_client, _session_id, _before_session_id), do: :ok

  @impl true
  def session_view(_client, session_id) do
    {:ok, fake_view(session_id)}
  end

  @impl true
  def session_blocks(_client, "session:fake-1") do
    {:ok,
     [
       %{
         "block_id" => "block:fake-term-1",
         "label" => "shell",
         "creator_name" => "com.superlogical.terminal",
         "flavor" => "com.superlogical.terminal.shell"
       }
     ]}
  end

  def session_blocks(_client, _other), do: {:ok, []}

  @impl true
  def subscribe_session(_client, session_id, _opts) do
    ref = make_ref()
    {:ok, ref, %{event_seq: 1, client_id: "client:fake", view: fake_view(session_id)}}
  end

  @impl true
  def ack_event(_client, _ref, _count), do: :ok

  @impl true
  def unsubscribe_events(_client, _ref), do: :ok

  @impl true
  def create_window(_client, _session_id, _opts), do: {:ok, %{"window_id" => "window:fake-2"}}

  @impl true
  def close_window(_client, _session_id, _window_id), do: {:ok, %{"revision" => 2}}

  @impl true
  def focus_window(_client, _session_id, _window_id), do: {:ok, %{"revision" => 2}}

  @impl true
  def rename_window(_client, _session_id, _window_id, _label), do: {:ok, %{"revision" => 2}}

  @impl true
  def move_window(_client, _session_id, _window_id, _before_window_id),
    do: {:ok, %{"revision" => 2}}

  @impl true
  def transfer_window(_client, _session_id, _window_id, _dest, _opts),
    do: {:ok, %{source_revision: 2, destination_revision: 2}}

  @impl true
  def bind_target(_client, session_id, block_id) do
    {:ok, %{session_id: session_id, block_id: block_id}}
  end

  @impl true
  def split_block(_client, target, direction, opts) do
    if pid = Application.get_env(:rex_web, :fake_test_pid) do
      send(pid, {:fake_split_block, target, direction, opts})
    end

    case {Application.get_env(:rex_web, :fake_split_fail_with_cwd), Keyword.has_key?(opts, :cwd)} do
      {true, true} ->
        {:error, :invalid_cwd}

      _ ->
        {:ok, %{data: %{"block_ids" => ["block:fake-term-2"], "revision" => 2}, blocks: []}}
    end
  end

  @impl true
  def close_block(_client, _target), do: {:ok, %{"revision" => 2}}

  @impl true
  def rename_block(_client, _target, _label), do: {:ok, 2}

  @impl true
  def swap_blocks(_client, _first, _other), do: {:ok, 2}

  @impl true
  def move_block(_client, _target, _anchor, _opts),
    do: {:ok, %{"created_split_id" => "split:fake-move", "revision" => 2}}

  @impl true
  def float_block(_client, _target, _bounds), do: {:ok, %{id: "layer:fake-float", revision: 2}}

  @impl true
  def resize_layer(_client, _sid, _lid, _bounds), do: {:ok, 2}

  @impl true
  def set_layer_state(_client, _sid, _lid, _mode, _opts), do: {:ok, 2}

  @impl true
  def raise_layer(_client, _sid, _lid, _relative), do: {:ok, 2}

  @impl true
  def lower_layer(_client, _sid, _lid, _relative), do: {:ok, 2}

  @impl true
  def close_layer(_client, _sid, _lid), do: {:ok, 2}

  @impl true
  def client_keymap(_client), do: {:ok, %{"bindings" => [], "diagnostics" => [], "config" => %{}}}

  @impl true
  def open_forward(_client, opts) do
    {host, listen_port} = Keyword.get(opts, :listen, {"127.0.0.1", 0})
    actual_port = if listen_port == 0, do: 41_234, else: listen_port

    {:ok,
     %{
       pid: self(),
       address: {host, actual_port},
       target: %{session_id: Keyword.get(opts, :session_id), block_id: "block:fake-fwd"}
     }}
  end

  @impl true
  def close_forward(_client, forward) do
    if pid = Application.get_env(:rex_web, :fake_test_pid) do
      send(pid, {:fake_forward_closed, forward})
    end

    case Application.get_env(:rex_web, :fake_close_forward_result, :ok) do
      fun when is_function(fun, 1) -> fun.(forward)
      result -> result
    end
  end

  @impl true
  def download_file(_client, _target, _source, destination, _opts) do
    data = "fake-downloaded-bytes"
    File.write!(destination, data)
    sha = :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)
    {:ok, %{bytes: byte_size(data), sha256: sha}}
  end

  @impl true
  def focus_block(_client, _target), do: {:ok, %{"revision" => 2}}

  @impl true
  def resize_split(_client, _first, _second, _direction, _ratio), do: {:ok, %{"revision" => 2}}

  @impl true
  def zoom_block(_client, _target, _zoom), do: {:ok, %{"revision" => 2}}

  @impl true
  def terminal_size(_client, _target) do
    {:ok, %{"columns" => 80, "rows" => 24, "cell_width_px" => 8, "cell_height_px" => 16}}
  end

  @impl true
  def request_size(_client, target, cols, rows, opts) do
    if pid = Application.get_env(:rex_web, :fake_test_pid) do
      send(pid, {:fake_request_size, target, cols, rows, opts})
    end

    {:ok, :resized}
  end

  @impl true
  def write(_client, target, data) do
    if pid = Application.get_env(:rex_web, :fake_test_pid) do
      send(pid, {:fake_write, target, data})
    end

    {:ok, byte_size(data)}
  end

  @impl true
  def paste(_client, target, text) do
    if pid = Application.get_env(:rex_web, :fake_test_pid) do
      send(pid, {:fake_paste, target, text})
    end

    {:ok, :pasted}
  end

  @impl true
  def subscribe_stream(_client, target, _opts) do
    ref = make_ref()
    sub = {self(), ref}

    if pid = Application.get_env(:rex_web, :fake_test_pid) do
      send(pid, {:fake_subscribed, self(), ref, target})
    end

    {:ok, sub}
  end

  @impl true
  def ack_stream({_owner, ref}, count) do
    if pid = Application.get_env(:rex_web, :fake_test_pid) do
      send(pid, {:fake_ack_stream, ref, count})
    end

    :ok
  end

  @impl true
  def unsubscribe_stream({_owner, ref}) do
    if pid = Application.get_env(:rex_web, :fake_test_pid) do
      send(pid, {:fake_unsubscribed, ref})
    end

    :ok
  end

  @impl true
  def program_status(client, _target),
    do: {:ok, :persistent_term.get({__MODULE__, :program_status, client}, %{})}

  @impl true
  def undo_close(_client),
    do:
      {:ok,
       %{
         "session_id" => "session:fake-1",
         "window_id" => "window:fake-1",
         "block_id" => "block:fake-term-1"
       }}

  @impl true
  def reply_client_event(_client, _call_id, _opts), do: :ok

  @impl true
  def terminal_ports(_client, _target),
    do: {:ok, %{"status" => "ok", "ports" => [], "processes" => []}}

  @impl true
  def terminal_cwd(_client, _target) do
    {:ok, Application.get_env(:rex_web, :fake_terminal_cwd)}
  end

  defp fake_view(session_id) do
    %{
      "session_id" => session_id,
      "label" => "fake-session",
      "revision" => 1,
      "active_window_id" => "window:fake-1",
      "windows" => [
        %{
          "window_id" => "window:fake-1",
          "label" => "Window 1",
          "focused_block_id" => "block:fake-term-1",
          "layers" => [
            %{
              "layer_id" => "layer:fake-1",
              "kind" => "tiled",
              "bounds" => [0, 0, 1, 1],
              "blocks" => [
                %{
                  "block_id" => "block:fake-term-1",
                  "label" => "shell",
                  "creator_name" => "com.superlogical.terminal",
                  "flavor" => "com.superlogical.terminal.shell"
                }
              ],
              "layout" => %{
                "block_id" => "block:fake-term-1",
                "rect" => [0, 0, 1, 1]
              }
            }
          ]
        }
      ]
    }
  end
end
