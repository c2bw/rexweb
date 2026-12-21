defmodule RexWebWeb.SessionController do
  use RexWebWeb, :controller

  alias RexWeb.{Auth, DeepLink}

  def new(conn, _params) do
    token = get_session(conn, :session_token)

    if is_binary(token) and Auth.valid_session?(token) do
      redirect(conn, to: "/")
    else
      render_sign_in(conn)
    end
  end

  def create(conn, %{"username" => username, "password" => password})
      when is_binary(username) and is_binary(password) do
    rate_key = conn.remote_ip |> :inet.ntoa() |> to_string()

    case Auth.authenticate(username, password, rate_key) do
      {:ok, session_token} ->
        destination = DeepLink.safe_return_to(get_session(conn, :return_to))

        conn
        |> configure_session(renew: true)
        |> delete_session(:return_to)
        |> put_session(:session_token, session_token)
        |> redirect(to: destination)

      {:error, :rate_limited} ->
        conn
        |> put_status(429)
        |> render_sign_in("Too many login attempts. Please wait and try again.", username)

      {:error, :invalid_credentials} ->
        conn
        |> put_status(401)
        |> render_sign_in("Invalid credentials.", username)
    end
  end

  def create(conn, _params) do
    conn
    |> put_status(400)
    |> render_sign_in("Invalid credentials.")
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

  defp render_sign_in(conn, error \\ nil, username \\ "") do
    form = Phoenix.Component.to_form(%{"username" => username}, id: "operator-sign-in")
    render(conn, :new, error: error, form: form, page_title: "Sign in")
  end
end
