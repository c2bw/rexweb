defmodule RexWebWeb.SecurityTest do
  use RexWebWeb.ConnCase, async: false

  alias RexWeb.Auth

  setup do
    password = "sec-test-password-#{System.unique_integer([:positive])}"
    hash = Auth.hash_password(password)
    prev_hash = Application.get_env(:rex_web, :operator_password_hash)

    Application.put_env(:rex_web, :operator_password_hash, hash)

    on_exit(fn ->
      Application.put_env(:rex_web, :operator_password_hash, prev_hash)
    end)

    %{password: password}
  end

  test "redirects unauthenticated GET / to /login with security headers", %{conn: conn} do
    conn = %{conn | host: "127.0.0.1"} |> get("/")
    assert redirected_to(conn) == "/login"
    assert get_resp_header(conn, "x-frame-options") == ["DENY"]
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    assert [csp] = get_resp_header(conn, "content-security-policy")
    assert csp =~ "'wasm-unsafe-eval'"
    refute csp =~ "'unsafe-eval'"
  end

  test "rejects disallowed Host header (DNS rebinding protection)", %{conn: conn} do
    conn = %{conn | host: "evil.example.com"} |> get("/login")
    assert response(conn, 403) =~ "Forbidden host"
  end

  test "rejects /ws/terminal without Origin or with forged Origin", %{conn: conn} do
    conn_missing = %{conn | host: "127.0.0.1"} |> get("/ws/terminal")
    assert response(conn_missing, 403) =~ "Missing or invalid origin"

    conn_forged =
      %{conn | host: "127.0.0.1"}
      |> put_req_header("origin", "https://evil.example.com")
      |> get("/ws/terminal")

    assert response(conn_forged, 403) =~ "Forbidden origin"

    conn_unauth =
      %{conn | host: "127.0.0.1"}
      |> put_req_header("origin", "http://127.0.0.1:4002")
      |> get("/ws/terminal")

    assert response(conn_unauth, 401) =~ "Unauthorized"
  end

  test "login issues a seven-day cookie, access works, and logout revokes the session", %{
    conn: conn,
    password: password
  } do
    conn =
      %{conn | host: "127.0.0.1"}
      |> post("/login", %{"username" => "operator", "password" => password})

    assert redirected_to(conn) == "/"

    assert %{max_age: 604_800, http_only: true, same_site: "Strict"} =
             conn.resp_cookies["_rex_web_key"]

    token = get_session(conn, :session_token)
    assert Auth.valid_session?(token)

    conn2 = %{recycle(conn) | host: "127.0.0.1"} |> get("/")
    assert html_response(conn2, 200) =~ "RexWeb"

    conn3 = %{recycle(conn2) | host: "127.0.0.1"} |> post("/logout")
    assert redirected_to(conn3) == "/login"
    refute Auth.valid_session?(token)

    conn4 = %{recycle(conn3) | host: "127.0.0.1"} |> get("/")
    assert redirected_to(conn4) == "/login"
  end

  test "unauthenticated deep link preserves return_to across login", %{
    conn: conn,
    password: password
  } do
    deep_path = "/hosts/local/sessions/session:fake-1"
    conn1 = %{conn | host: "127.0.0.1"} |> get(deep_path)
    assert redirected_to(conn1) == "/login"

    conn2 =
      %{recycle(conn1) | host: "127.0.0.1"}
      |> post("/login", %{"username" => "operator", "password" => password})

    assert redirected_to(conn2) == deep_path
  end
end
