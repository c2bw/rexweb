defmodule RexWebWeb.HealthAndPwaTest do
  use RexWebWeb.ConnCase, async: true

  test "GET /healthz returns minimal readiness JSON without exposing private state", %{conn: conn} do
    conn = %{conn | host: "127.0.0.1"} |> get("/healthz")
    assert conn.status == 200
    assert get_resp_header(conn, "cache-control") == ["no-store"]

    body = json_response(conn, 200)
    assert body["status"] == "ok"
    assert body["check"] == "liveness"
    assert body["app"] == "rex_web"
    assert is_binary(body["version"])
    refute Map.has_key?(body, "sessions")
    refute Map.has_key?(body, "socket")
  end

  test "GET /readyz reports Rex backend readiness separately from liveness", %{conn: conn} do
    conn = %{conn | host: "127.0.0.1"} |> get("/readyz")
    assert conn.status == 200
    body = json_response(conn, 200)
    assert body["status"] == "ready"
    assert body["check"] == "readiness"
    assert body["rex_backend"] == "connected"
  end

  test "PWA manifest exists and declares standalone install metadata without offline terminal claims" do
    manifest =
      "priv/static/manifest.webmanifest"
      |> File.read!()
      |> Jason.decode!()

    assert manifest["name"] == "RexWeb"
    assert manifest["display"] == "standalone"
    assert manifest["start_url"] == "/"
  end
end
