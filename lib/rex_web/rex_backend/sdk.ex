defmodule RexWeb.RexBackend.SDK do
  @moduledoc """
  Production Rex backend using strictly documented public `RexEx` interfaces.
  Never calls private `RexEx.Control`, `Connection`, `Protocol`, or `TerminalStream` modules.
  """

  @behaviour RexWeb.RexBackend

  require Logger

  alias RexWeb.Config

  @impl true
  def start_client(opts \\ []) do
    if Keyword.has_key?(opts, :endpoint) do
      opts
      |> Keyword.delete(:socket)
      |> RexEx.start_link()
    else
      socket = Keyword.get(opts, :socket) || Config.rex_socket()

      rex_opts =
        opts
        |> Keyword.delete(:socket)
        |> maybe_put_socket(socket)

      RexEx.start_link(rex_opts)
    end
  end

  @impl true
  def stop_client(client) when is_pid(client) do
    if Process.alive?(client) do
      try do
        Supervisor.stop(client, :normal, 2_000)
      catch
        :exit, _ -> :ok
      end
    end

    :ok
  end

  @impl true
  def await_ready(client, opts \\ [timeout: 5_000]) do
    RexEx.await_ready(client, opts)
  end

  @impl true
  def readiness(client, opts \\ [timeout: 2_000]) do
    case RexEx.Server.readiness(client, opts) do
      {:ok, _version} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def server_version(client), do: RexEx.Server.version(client)

  @impl true
  def server_status(client), do: RexEx.Server.status(client)

  # --- Sessions ---

  @impl true
  def list_sessions(client) do
    case RexEx.Sessions.list(client) do
      {:ok, %{"sessions" => sessions}} when is_list(sessions) -> {:ok, sessions}
      {:ok, %{"sessions" => nil}} -> {:ok, []}
      {:ok, sessions} when is_list(sessions) -> {:ok, sessions}
      {:ok, _} -> {:ok, []}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def create_session(client, opts \\ []) do
    create_opts =
      [layout: terminal_layout(opts)]
      |> maybe_put_label(Keyword.get(opts, :label))

    case RexEx.Sessions.create(client, create_opts) do
      {:ok, %RexEx.Session{id: id} = session} ->
        {:ok,
         %{"session_id" => id, "label" => Keyword.get(opts, :label) || id, "session" => session}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def destroy_session(client, session_id) do
    case RexEx.Sessions.destroy(client, session_id, undoable: true) do
      :ok -> :ok
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def rename_session(client, session_id, label) do
    case RexEx.Sessions.set_label(client, session_id, label) do
      :ok -> :ok
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def move_session(client, session_id, before_session_id),
    do: RexEx.Sessions.move(client, session_id, before_session_id)

  @impl true
  def session_view(client, session_id) do
    RexEx.Sessions.view(client, session_id)
  end

  @impl true
  def session_blocks(client, session_id) do
    case RexEx.Sessions.blocks(client, session_id) do
      {:ok, %{"blocks" => blocks}} when is_list(blocks) -> {:ok, blocks}
      {:ok, %{"blocks" => nil}} -> {:ok, []}
      {:ok, blocks} when is_list(blocks) -> {:ok, blocks}
      {:ok, _} -> {:ok, []}
      {:error, reason} -> {:error, reason}
    end
  end

  # --- Events ---

  @impl true
  def subscribe_session(client, session_id, opts \\ []) do
    RexEx.Events.subscribe_session(client, session_id, opts)
  end

  @impl true
  def ack_event(client, ref, count \\ 1) do
    RexEx.Events.ack(client, ref, count)
  end

  @impl true
  def unsubscribe_events(client, ref) do
    RexEx.Events.unsubscribe(client, ref)
  end

  # --- Windows ---

  @impl true
  def create_window(client, session_id, opts \\ []) do
    win_opts =
      opts
      |> Keyword.take([:focus, :idempotency_key, :window_label])
      |> maybe_put_window_label(Keyword.get(opts, :label))

    client
    |> RexEx.Windows.create(session_id, terminal_layout(opts), win_opts)
    |> release_created_blocks(client)
  end

  defp maybe_put_window_label(opts, label) when is_binary(label) and byte_size(label) > 0 do
    Keyword.put_new(opts, :window_label, label)
  end

  defp maybe_put_window_label(opts, _), do: opts

  defp terminal_layout(opts) do
    cwd_opts = maybe_put_cwd([], Keyword.get(opts, :cwd))

    case Keyword.get(opts, :command) do
      nil ->
        RexEx.Layout.terminal(cwd_opts)

      command ->
        ([shell: "none", command: command, exit_on_completion: false] ++ cwd_opts)
        |> RexEx.Layout.terminal()
    end
  end

  @impl true
  def close_window(client, session_id, window_id, opts \\ []) do
    RexEx.Windows.close(client, session_id, window_id, Keyword.put_new(opts, :undoable, true))
  end

  @impl true
  def focus_window(client, session_id, window_id) do
    RexEx.Windows.focus(client, session_id, window_id)
  end

  @impl true
  def rename_window(client, session_id, window_id, label) do
    RexEx.Windows.set_label(client, session_id, window_id, label)
  end

  @impl true
  def move_window(client, session_id, window_id, before_window_id) do
    RexEx.Windows.move(client, session_id, window_id, before_window_id)
  end

  @impl true
  def transfer_window(client, session_id, window_id, destination_session_id, opts \\ []) do
    RexEx.Windows.transfer(client, session_id, window_id, destination_session_id, opts)
  end

  # --- Blocks ---

  @impl true
  def bind_target(client, session_id, block_id) do
    RexEx.Target.bind(client, session_id, block_id)
  end

  @impl true
  def split_block(client, target, direction, opts \\ [])
      when direction in [:horizontal, :vertical] do
    {cwd, split_opts} = Keyword.pop(opts, :cwd)
    layout_opts = maybe_put_cwd([], cwd)

    client
    |> RexEx.Blocks.split(target, direction, RexEx.Layout.terminal(layout_opts), split_opts)
    |> release_created_blocks(client)
  end

  # Rex makes the creating client own a block, and only the owner sets its PTY size.
  # Terminals attach through their own clients, so give up ownership before the pane
  # is announced. Otherwise their resize requests are accepted but never applied.
  defp release_created_blocks({:ok, %{blocks: blocks}} = created, client) do
    Enum.each(blocks, &release_block(client, &1))
    created
  end

  defp release_created_blocks(result, _client), do: result

  # The pane already exists, so a failed release must not report its creation as failed.
  defp release_block(client, target) do
    case RexEx.Blocks.release(client, target) do
      {:ok, _owner} -> :ok
      {:error, %{kind: kind}} -> Logger.warning("Could not release Rex block ownership: #{kind}")
    end
  end

  @impl true
  def close_block(client, target, opts \\ []) do
    RexEx.Blocks.close(client, target, Keyword.put_new(opts, :undoable, true))
  end

  @impl true
  def focus_block(client, target) do
    RexEx.Blocks.focus(client, target)
  end

  @impl true
  def rename_block(client, target, label) do
    RexEx.Blocks.set_label(client, target, label)
  end

  @impl true
  def swap_blocks(client, first, other) do
    RexEx.Blocks.swap(client, first, other)
  end

  @impl true
  def move_block(client, target, anchor, opts \\ []) do
    RexEx.Blocks.move(client, target, anchor, opts)
  end

  @impl true
  def resize_split(client, first_target, second_target, direction, ratio)
      when direction in [:horizontal, :vertical] and is_float(ratio) do
    RexEx.Blocks.resize(client, first_target, second_target, direction, ratio)
  end

  @impl true
  def zoom_block(client, target, zoom) do
    RexEx.Blocks.zoom(client, target, zoom)
  end

  # --- Floating Layers ---

  @impl true
  def float_block(client, target, bounds) do
    RexEx.Layers.float(client, target, bounds)
  end

  @impl true
  def resize_layer(client, session_id, layer_id, bounds) do
    RexEx.Layers.resize(client, session_id, layer_id, bounds)
  end

  @impl true
  def set_layer_state(client, session_id, layer_id, mode, opts \\ []) do
    RexEx.Layers.set_state(client, session_id, layer_id, mode, opts)
  end

  @impl true
  def raise_layer(client, session_id, layer_id, relative \\ nil) do
    RexEx.Layers.raise_layer(client, session_id, layer_id, relative)
  end

  @impl true
  def lower_layer(client, session_id, layer_id, relative \\ nil) do
    RexEx.Layers.lower_layer(client, session_id, layer_id, relative)
  end

  @impl true
  def close_layer(client, session_id, layer_id) do
    RexEx.Layers.close(client, session_id, layer_id)
  end

  # --- Client Metadata & Actions ---

  @impl true
  def client_keymap(client) do
    RexEx.Clients.keymap(client)
  end

  @impl true
  def undo_close(client) do
    # Reopening a pane or tab makes this client the owner again, even after a release.
    with {:ok, reopened} <- RexEx.Clients.undo_close(client) do
      release_reopened_blocks(client, reopened)
      {:ok, reopened}
    end
  end

  defp release_reopened_blocks(client, %{"session_id" => sid} = reopened)
       when is_binary(sid) and sid != "" do
    with {:ok, view} <- session_view(client, sid) do
      for window <- view["windows"] || [],
          reopened["window_id"] in [nil, "", window["window_id"]],
          layer <- window["layers"] || [],
          %{"block_id" => block_id} <- layer["blocks"] || [],
          {:ok, target} <- [bind_target(client, sid, block_id)] do
        release_block(client, target)
      end
    end

    :ok
  end

  defp release_reopened_blocks(_client, _reopened), do: :ok

  @impl true
  def reply_client_event(client, call_id, opts) do
    RexEx.Clients.reply(client, call_id, opts)
  end

  # --- Loopback Forwards & File Downloads ---

  @impl true
  def open_forward(client, opts) do
    RexEx.Forwards.open(client, opts)
  end

  @impl true
  def close_forward(client, forward) do
    RexEx.Forwards.close(client, forward)
  end

  @impl true
  def download_file(client, target, source, destination, opts \\ []) do
    RexEx.Files.download(client, target, source, destination, opts)
  end

  # --- Terminals ---

  @impl true
  def terminal_size(client, target) do
    RexEx.Terminals.size(client, target)
  end

  @impl true
  def terminal_ports(client, target) do
    RexEx.Terminals.ports(client, target)
  end

  @impl true
  def terminal_cwd(client, target) do
    case RexEx.Terminals.list_dir(client, target, ".", limit: 1) do
      {:ok, %{"status" => "ok", "path" => path}} when is_binary(path) and byte_size(path) > 0 ->
        {:ok, path}

      _ ->
        case RexEx.Terminals.pwd(client, target) do
          {:ok, %{"pwd" => raw}} when is_binary(raw) -> {:ok, normalize_terminal_pwd(raw)}
          {:ok, _} -> {:ok, nil}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  @impl true
  def request_size(client, target, cols, rows, opts \\ []) do
    RexEx.Terminals.request_size(client, target, cols, rows, opts)
  end

  @impl true
  def write(client, target, data) do
    RexEx.Terminals.write(client, target, data)
  end

  @impl true
  def paste(client, target, text) do
    RexEx.Terminals.paste(client, target, text)
  end

  @impl true
  def subscribe_stream(client, target, opts \\ []) do
    RexEx.Terminals.subscribe_stream(client, target, opts)
  end

  @impl true
  def ack_stream(subscription, count \\ 1) do
    RexEx.Terminals.ack_stream(subscription, count)
  end

  @impl true
  def unsubscribe_stream(subscription) do
    RexEx.Terminals.unsubscribe_stream(subscription)
  end

  @impl true
  def program_status(client, target) do
    RexEx.ProgramStatus.index(client, target)
  end

  defp maybe_put_socket(opts, nil), do: opts
  defp maybe_put_socket(opts, ""), do: opts
  defp maybe_put_socket(opts, socket), do: Keyword.put(opts, :socket, socket)

  defp maybe_put_label(opts, label) when is_binary(label) and byte_size(label) > 0 do
    Keyword.put(opts, :label, label)
  end

  defp maybe_put_label(opts, _), do: opts

  defp maybe_put_cwd(opts, cwd) when is_binary(cwd) and byte_size(cwd) > 0 do
    Keyword.put(opts, :cwd, cwd)
  end

  defp maybe_put_cwd(opts, _), do: opts

  @doc false
  def normalize_terminal_pwd(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    cond do
      trimmed == "" ->
        nil

      String.starts_with?(trimmed, "file://") ->
        case URI.parse(trimmed) do
          %URI{path: path} when is_binary(path) and byte_size(path) > 0 ->
            decoded =
              try do
                URI.decode(path)
              rescue
                ArgumentError -> path
              end

            if byte_size(decoded) > 0, do: decoded, else: nil

          _ ->
            nil
        end

      true ->
        trimmed
    end
  end

  def normalize_terminal_pwd(_), do: nil
end
