defmodule RexWebWeb.SessionController do
  use RexWebWeb, :controller

  alias RexWeb.Auth

  def new(conn, _params) do
    token = get_session(conn, :session_token)

    if is_binary(token) and Auth.valid_session?(token) do
      redirect(conn, to: "/")
    else
      render(conn, :new, error: nil)
    end
  end

  def create(conn, %{"username" => username, "password" => password})
      when is_binary(username) and is_binary(password) do
    rate_key = conn.remote_ip |> :inet.ntoa() |> to_string()

    case Auth.authenticate(username, password, rate_key) do
      {:ok, session_token} ->
        conn
        |> configure_session(renew: true)
        |> put_session(:session_token, session_token)
        |> redirect(to: "/")

      {:error, :rate_limited} ->
        conn
        |> put_status(429)
        |> render(:new, error: "Too many login attempts. Please wait and try again.")

      {:error, :invalid_credentials} ->
        conn
        |> put_status(401)
        |> render(:new, error: "Invalid credentials.")
    end
  end

  def create(conn, _params) do
    conn
    |> put_status(400)
    |> render(:new, error: "Invalid credentials.")
  end

  def delete(conn, _params) do
    if token = get_session(conn, :session_token) do
      Auth.revoke_session(token)
      RexWeb.Transfers.Manager.revoke_session(token)
      RexWeb.Forwards.Manager.revoke_session(token)
    end

    conn
    |> configure_session(drop: true)
    |> redirect(to: "/login")
  end
end
