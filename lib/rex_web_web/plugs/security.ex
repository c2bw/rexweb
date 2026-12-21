defmodule RexWebWeb.Plugs.Security do
  @moduledoc """
  Security plugs and LiveView mount hooks:
  - Strict Host header validation against configured allowed hosts.
  - Hardened CSP (local assets + `'wasm-unsafe-eval'` only, no broad `unsafe-eval`),
    clickjacking protection (`frame-ancestors 'none'`, `X-Frame-Options: DENY`),
    and `Cache-Control: no-store`.
  - Authenticated session validation against `RexWeb.Auth` (honoring immediate logout revocation).
  """

  import Plug.Conn
  import Phoenix.Controller, only: [redirect: 2]

  require Logger

  alias RexWeb.{Auth, Config, DeepLink}

  def validate_host(conn, _opts) do
    allowed = Config.allowed_hosts()

    if conn.host in allowed do
      conn
    else
      Logger.warning("Rejected Host header #{inspect(conn.host)} (allowed: #{inspect(allowed)})")

      conn
      |> put_resp_content_type("text/plain")
      |> send_resp(403, "Forbidden host")
      |> halt()
    end
  end

  def put_security_headers(conn, _opts) do
    ws_origins =
      Config.allowed_origins()
      |> Enum.map(fn origin ->
        origin
        |> String.replace_prefix("http://", "ws://")
        |> String.replace_prefix("https://", "wss://")
      end)
      |> Enum.join(" ")

    csp =
      [
        "default-src 'self'",
        "script-src 'self' 'wasm-unsafe-eval'",
        "style-src 'self' 'unsafe-inline'",
        "img-src 'self' data:",
        "font-src 'self'",
        "connect-src 'self' #{ws_origins}",
        "object-src 'none'",
        "base-uri 'self'",
        "form-action 'self'",
        "frame-ancestors 'none'"
      ]
      |> Enum.join("; ")

    conn
    |> put_resp_header("content-security-policy", csp)
    |> put_resp_header("x-frame-options", "DENY")
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header("referrer-policy", "no-referrer")
    |> put_resp_header("cache-control", "no-store, no-cache, must-revalidate, private")
  end

  def require_authenticated_session(conn, _opts) do
    token = get_session(conn, :session_token)

    if is_binary(token) and Auth.valid_session?(token) do
      assign(conn, :session_token, token)
    else
      return_to =
        if conn.method == "GET" and conn.request_path != "/" and
             not String.starts_with?(conn.request_path, "/downloads/") do
          DeepLink.safe_return_to(conn.request_path)
        end

      conn = clear_session(conn)

      conn =
        if return_to && return_to != "/", do: put_session(conn, :return_to, return_to), else: conn

      conn
      |> redirect(to: "/login")
      |> halt()
    end
  end

  def on_mount(:require_authenticated, _params, session, socket) do
    token = Map.get(session, "session_token")

    if is_binary(token) and Phoenix.LiveView.connected?(socket) do
      Phoenix.PubSub.subscribe(RexWeb.PubSub, Auth.session_topic(token))
    end

    if Auth.valid_session?(token) do
      socket =
        socket
        |> Phoenix.Component.assign(:session_token, token)
        |> Phoenix.LiveView.attach_hook(:operator_session, :handle_event, fn _, _, socket ->
          if Auth.valid_session?(socket.assigns.session_token) do
            {:cont, socket}
          else
            {:halt, Phoenix.LiveView.redirect(socket, to: "/login")}
          end
        end)
        |> Phoenix.LiveView.attach_hook(:operator_revocation, :handle_info, fn
          :operator_session_revoked, socket ->
            {:halt, Phoenix.LiveView.redirect(socket, to: "/login")}

          _, socket ->
            {:cont, socket}
        end)

      {:cont, socket}
    else
      {:halt, Phoenix.LiveView.redirect(socket, to: "/login")}
    end
  end
end
