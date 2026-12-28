defmodule RexWeb.Config do
  @moduledoc """
  Centralized runtime configuration for RexWeb.
  """

  @operator_session_ttl_seconds 7 * 24 * 60 * 60

  @default_limits %{
    max_input_bytes: 64 * 1024,
    max_paste_bytes: 256 * 1024,
    max_snapshot_bytes: 8 * 1024 * 1024,
    max_outstanding_output_bytes: 256 * 1024,
    ack_timeout_ms: 10_000,
    pre_auth_timeout_ms: 5_000,
    grant_ttl_ms: 30_000,
    max_pending_grants: 256,
    operator_session_ttl_ms: :timer.seconds(@operator_session_ttl_seconds),
    snapshot_timeout_ms: 15_000,
    min_cols: 20,
    max_cols: 300,
    min_rows: 5,
    max_rows: 120,
    max_terminal_sockets: 32
  }

  def rex_socket do
    Application.get_env(:rex_web, :rex_socket)
  end

  def data_dir do
    Application.get_env(:rex_web, :data_dir)
  end

  def db_path do
    case Application.get_env(:rex_web, :db_path) do
      path when is_binary(path) and byte_size(path) > 0 ->
        path

      _ ->
        case data_dir() do
          dir when is_binary(dir) and byte_size(dir) > 0 -> Path.join(dir, "rexweb.db")
          _ -> nil
        end
    end
  end

  @doc "Read from the configuration, as the endpoint starts after the host registry."
  def secret_key_base do
    :rex_web |> Application.get_env(RexWebWeb.Endpoint, []) |> Keyword.get(:secret_key_base)
  end

  def no_local_host? do
    Application.get_env(:rex_web, :no_local_host, false) == true
  end

  def declarative_hosts do
    Application.get_env(:rex_web, :declarative_hosts)
  end

  def rex_backend do
    Application.get_env(:rex_web, :rex_backend, RexWeb.RexBackend.SDK)
  end

  def allowed_origins do
    Application.get_env(:rex_web, :allowed_origins, [
      "http://127.0.0.1:4000",
      "http://localhost:4000"
    ])
  end

  def allowed_hosts do
    Application.get_env(:rex_web, :allowed_hosts, ["127.0.0.1", "localhost"])
  end

  def operator_username do
    Application.get_env(:rex_web, :operator_username, "operator")
  end

  def operator_password_hash do
    Application.get_env(:rex_web, :operator_password_hash)
  end

  def default_operator_session_ttl_seconds, do: @operator_session_ttl_seconds

  def terminal_scrollback_lines do
    Application.get_env(:rex_web, :terminal_scrollback_lines, 5_000)
  end

  def limits do
    overrides = Application.get_env(:rex_web, :limits, %{})
    Map.merge(@default_limits, overrides)
  end

  def limit(key), do: Map.fetch!(limits(), key)
end
