defmodule RexWebWeb.Plugs.TerminalWsPlug do
  @moduledoc """
  HTTP upgrade gate for `/ws/terminal`.

  Enforces before WebSocket upgrade:
  1. Valid Host header.
  2. Exact `Origin` header match against configured `allowed_origins` (rejects
     missing, `null`, or mismatched origins).
  3. Authenticated, non-revoked session cookie.
  4. Upgrades via `WebSockAdapter` with subprotocol `rexweb.terminal.v1`.
  """

  import Plug.Conn

  alias RexWeb.{Auth, Config}
  alias RexWebWeb.Sockets.TerminalSocket

  def init(opts), do: opts

  def call(conn, _opts) do
    with :ok <- check_host(conn),
         :ok <- check_origin(conn),
         {:ok, session_token} <- check_session(conn) do
      conn
      |> maybe_select_subprotocol()
      |> WebSockAdapter.upgrade(TerminalSocket, %{session_token: session_token},
        timeout: 60_000,
        max_frame_size: TerminalSocket.max_json_bytes()
      )
      |> halt()
    else
      {:error, status, msg} ->
        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(status, msg)
        |> halt()
    end
  end

  defp check_host(conn) do
    if conn.host in Config.allowed_hosts() do
      :ok
    else
      {:error, 403, "Forbidden host"}
    end
  end

  defp check_origin(conn) do
    case get_req_header(conn, "origin") do
      [origin] when is_binary(origin) and origin != "" and origin != "null" ->
        if origin in Config.allowed_origins() do
          :ok
        else
          {:error, 403, "Forbidden origin"}
        end

      _ ->
        {:error, 403, "Missing or invalid origin"}
    end
  end

  defp check_session(conn) do
    token = get_session(conn, :session_token)

    if is_binary(token) and Auth.valid_session?(token) do
      {:ok, token}
    else
      {:error, 401, "Unauthorized"}
    end
  end

  defp maybe_select_subprotocol(conn) do
    case get_req_header(conn, "sec-websocket-protocol") do
      [_ | _] = headers ->
        protocols =
          headers
          |> Enum.flat_map(&String.split(&1, ","))
          |> Enum.map(&String.trim/1)

        if "rexweb.terminal.v1" in protocols do
          put_resp_header(conn, "sec-websocket-protocol", "rexweb.terminal.v1")
        else
          conn
        end

      _ ->
        conn
    end
  end
end
