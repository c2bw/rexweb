defmodule RexWeb.RexBackend do
  @moduledoc """
  Narrow application behaviour wrapping only documented public RexEx APIs.
  Allows deterministic fake implementations in unit/integration tests without
  touching a live Rex server.
  """

  @type client :: pid()
  @type target :: term()
  @type subscription :: term()

  # Lifecycle & server introspection
  @callback start_client(keyword()) :: {:ok, client()} | {:error, term()}
  @callback stop_client(client()) :: :ok
  @callback await_ready(client(), keyword()) :: :ok | {:error, term()}
  @callback readiness(client(), keyword()) :: :ok | {:error, term()}
  @callback server_version(client()) :: {:ok, map()} | {:error, term()}
  @callback server_status(client()) :: {:ok, map()} | {:error, term()}

  # Sessions
  @callback list_sessions(client()) :: {:ok, [map()]} | {:error, term()}
  @callback create_session(client(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback destroy_session(client(), String.t()) :: :ok | {:error, term()}
  @callback rename_session(client(), String.t(), String.t()) :: :ok | {:error, term()}
  @callback move_session(client(), String.t(), String.t() | nil) :: :ok | {:error, term()}
  @callback session_view(client(), String.t()) :: {:ok, map()} | {:error, term()}
  @callback session_blocks(client(), String.t()) :: {:ok, [map()]} | {:error, term()}

  # Session events
  @callback subscribe_session(client(), String.t(), keyword()) ::
              {:ok, reference(), map()} | {:error, term()}
  @callback ack_event(client(), reference(), pos_integer()) :: :ok | {:error, term()}
  @callback unsubscribe_events(client(), reference()) :: :ok | {:error, term()}

  # Windows (tabs)
  @callback create_window(client(), String.t(), keyword()) :: {:ok, term()} | {:error, term()}
  @callback close_window(client(), String.t(), String.t()) :: {:ok, term()} | {:error, term()}
  @callback close_window(client(), String.t(), String.t(), keyword()) ::
              {:ok, term()} | {:error, term()}
  @callback focus_window(client(), String.t(), String.t()) :: {:ok, term()} | {:error, term()}
  @callback rename_window(client(), String.t(), String.t(), String.t()) ::
              {:ok, term()} | {:error, term()}
  @callback move_window(client(), String.t(), String.t(), String.t() | nil) ::
              {:ok, term()} | {:error, term()}
  @callback transfer_window(client(), String.t(), String.t(), String.t(), keyword()) ::
              {:ok, term()} | {:error, term()}

  # Blocks / splits
  @callback bind_target(client(), String.t(), String.t()) :: {:ok, target()} | {:error, term()}
  @callback split_block(client(), target(), :horizontal | :vertical, keyword()) ::
              {:ok, term()} | {:error, term()}
  @callback close_block(client(), target()) :: {:ok, term()} | {:error, term()}
  @callback close_block(client(), target(), keyword()) :: {:ok, term()} | {:error, term()}
  @callback focus_block(client(), target()) :: {:ok, term()} | {:error, term()}
  @callback rename_block(client(), target(), String.t()) :: {:ok, term()} | {:error, term()}
  @callback swap_blocks(client(), target(), target()) :: {:ok, term()} | {:error, term()}
  @callback move_block(client(), target(), target(), keyword()) ::
              {:ok, term()} | {:error, term()}
  @callback resize_split(client(), target(), target(), :horizontal | :vertical, float()) ::
              {:ok, term()} | {:error, term()}
  @callback zoom_block(client(), target(), boolean()) :: {:ok, term()} | {:error, term()}

  # Floating layers (M11)
  @callback float_block(client(), target(), {number(), number(), number(), number()}) ::
              {:ok, term()} | {:error, term()}
  @callback resize_layer(
              client(),
              String.t(),
              String.t(),
              {number(), number(), number(), number()}
            ) ::
              {:ok, term()} | {:error, term()}
  @callback set_layer_state(client(), String.t(), String.t(), :normal | :minimized, keyword()) ::
              {:ok, term()} | {:error, term()}
  @callback raise_layer(client(), String.t(), String.t(), String.t() | nil) ::
              {:ok, term()} | {:error, term()}
  @callback lower_layer(client(), String.t(), String.t(), String.t() | nil) ::
              {:ok, term()} | {:error, term()}
  @callback close_layer(client(), String.t(), String.t()) :: {:ok, term()} | {:error, term()}

  # Client metadata & actions (M9/M18 / rex_ex 0.1.2)
  @callback client_keymap(client()) :: {:ok, map()} | {:error, term()}
  @callback undo_close(client()) :: {:ok, map()} | {:error, term()}
  @callback reply_client_event(client(), String.t(), keyword()) :: :ok | {:error, term()}

  # Loopback forwards & file downloads (M15/M16)
  @callback open_forward(client(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback close_forward(client(), term()) :: :ok | {:error, term()}
  @callback download_file(client(), target(), String.t(), String.t(), keyword()) ::
              {:ok, %{bytes: non_neg_integer(), sha256: String.t()}} | {:error, term()}

  # Terminals
  @callback terminal_size(client(), target()) :: {:ok, map()} | {:error, term()}
  @callback terminal_ports(client(), target()) :: {:ok, map()} | {:error, term()}
  @callback terminal_cwd(client(), target()) :: {:ok, String.t() | nil} | {:error, term()}
  @callback request_size(client(), target(), pos_integer(), pos_integer(), keyword()) ::
              :ok | {:ok, term()} | {:error, term()}
  @callback write(client(), target(), binary()) :: {:ok, non_neg_integer()} | {:error, term()}
  @callback paste(client(), target(), binary()) :: :ok | {:ok, term()} | {:error, term()}
  @callback subscribe_stream(client(), target(), keyword()) ::
              {:ok, subscription()} | {:error, term()}
  @callback ack_stream(subscription(), pos_integer()) :: :ok | {:error, term()}
  @callback unsubscribe_stream(subscription()) :: :ok
  @callback program_status(client(), target()) :: {:ok, term()} | {:error, term()}

  @optional_callbacks close_window: 4, close_block: 3
end
