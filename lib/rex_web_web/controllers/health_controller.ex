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
    ttl_ms = Application.get_env(:rex_web, :readiness_cache_ttl_ms, 2_000)
    now = System.monotonic_time(:millisecond)
    cache_key = {__MODULE__, :readiness_cache, backend}

    case :persistent_term.get(cache_key, nil) do
      {expires_at, cached_result} when ttl_ms > 0 and expires_at > now ->
        cached_result

      _ ->
        result = probe_default_host(backend)
        if ttl_ms > 0, do: :persistent_term.put(cache_key, {now + ttl_ms, result})
        result
    end
  end

  defp probe_default_host(backend) do
    case HostRegistry.default_host_id() do
      nil ->
        {:error, :no_default_host}

      host_id ->
        parent = self()

        {pid, ref} =
          spawn_monitor(fn ->
            res =
              with {:ok, client_opts} <- HostRegistry.client_opts(host_id),
                   {:ok, client} <- backend.start_client(client_opts) do
                try do
                  backend.readiness(client, timeout: 2_000)
                after
                  _ = backend.stop_client(client)
                end
              end

            send(parent, {:readyz_probe, self(), res})
          end)

        receive do
          {:readyz_probe, ^pid, res} ->
            Process.demonitor(ref, [:flush])
            res

          {:DOWN, ^ref, :process, ^pid, _reason} ->
            {:error, :probe_crashed}
        after
          2_500 ->
            Process.demonitor(ref, [:flush])
            Process.exit(pid, :kill)
            {:error, :timeout}
        end
    end
  end
end
