defmodule RexWebWeb.HealthController do
  @moduledoc """
  Liveness (`/healthz`) and Rex backend readiness (`/readyz`) endpoints.

  Distinguishes Phoenix application liveness from Rex backend connectivity
  without exposing private workspace state, socket paths, or session counts.
  """

  use RexWebWeb, :controller

  alias RexWeb.{Config, HostRegistry}

  def show(conn, _params) do
    version = Application.spec(:rex_web, :vsn) |> to_string()

    conn
    |> put_resp_header("cache-control", "no-store")
    |> json(%{status: "ok", check: "liveness", app: "rex_web", version: version})
  end

  def ready(conn, _params) do
    backend = Config.rex_backend()

    case check_default_host(backend) do
      :ok ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> json(%{status: "ready", check: "readiness", rex_backend: "connected"})

      {:error, :no_default_host} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> put_status(:service_unavailable)
        |> json(%{status: "unavailable", check: "readiness", rex_backend: "unconfigured"})

      {:error, _reason} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> put_status(:service_unavailable)
        |> json(%{status: "unavailable", check: "readiness", rex_backend: "disconnected"})
    end
  end

  defp check_default_host(backend) do
    case HostRegistry.default_host_id() do
      nil ->
        {:error, :no_default_host}

      host_id ->
        with {:ok, client_opts} <- HostRegistry.client_opts(host_id),
             {:ok, client} <- backend.start_client(client_opts) do
          try do
            if backend == RexWeb.RexBackend.SDK do
              case RexEx.Server.readiness(client, timeout: 2_000) do
                {:ok, _version} -> :ok
                {:error, reason} -> {:error, reason}
              end
            else
              backend.await_ready(client, timeout: 2_000)
            end
          after
            _ = backend.stop_client(client)
          end
        end
    end
  end
end
