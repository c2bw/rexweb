defmodule RexWeb.SSH.Manager do
  @moduledoc """
  Coordinates supervised per-host OpenSSH tunnels and backend connection tests
  across `:local_unix`, `:bridge`, and `:ssh` hosts (M28/M29/M30).

  - Maintains at most one managed `RexWeb.SSH.Tunnel` per `host_id`.
  - Cleans up stale tunnel sockets on startup and disconnect.
  - Exposes `test_host/2` to probe real Rex connectivity, returning negotiated
    `rex_version`, `api_revision`, and observed `host_id` (or actionable SSH
    host-key approval / error states).
  """

  use GenServer

  alias RexWeb.{Config, HostProfile, HostRegistry}
  alias RexWeb.SSH.{Trust, Tunnel}

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @spec ensure_tunnel(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def ensure_tunnel(host_id, opts \\ []) when is_binary(host_id) do
    server = Keyword.get(opts, :server, __MODULE__)
    timeout = Keyword.get(opts, :timeout, 15_000)

    deadline = System.monotonic_time(:millisecond) + timeout

    with {:ok, pid, revision} <- GenServer.call(server, {:ensure_tunnel, host_id, opts}, timeout),
         {:ok, socket} <-
           Tunnel.await_connected(pid, max(deadline - System.monotonic_time(:millisecond), 1)),
         {:ok, ^socket} <- local_socket(host_id, revision: revision, server: server) do
      {:ok, socket}
    end
  catch
    :exit, {:timeout, _} -> {:error, :connect_timeout}
    :exit, {:noproc, _} -> {:error, :host_reconfigured}
    :exit, {:shutdown, _} -> {:error, :host_reconfigured}
  end

  @spec local_socket(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def local_socket(host_id, opts \\ []) when is_binary(host_id) do
    GenServer.call(
      Keyword.get(opts, :server, __MODULE__),
      {:local_socket, host_id, opts[:revision]}
    )
  end

  @spec disconnect(String.t(), GenServer.server()) :: :ok
  def disconnect(host_id, server \\ __MODULE__) when is_binary(host_id) do
    GenServer.call(server, {:disconnect, host_id})
  end

  @spec retry(String.t(), GenServer.server()) :: :ok | {:error, term()}
  def retry(host_id, server \\ __MODULE__) when is_binary(host_id) do
    GenServer.call(server, {:retry, host_id})
  end

  @spec tunnel_status(String.t(), GenServer.server()) :: map() | nil
  def tunnel_status(host_id, server \\ __MODULE__) when is_binary(host_id) do
    GenServer.call(server, {:tunnel_status, host_id})
  end

  @spec all_statuses(GenServer.server()) :: %{String.t() => map()}
  def all_statuses(server \\ __MODULE__) do
    GenServer.call(server, :all_statuses)
  end

  @doc """
  Tests real connectivity to any configured host (`:local_unix`, `:bridge`, or `:ssh`).
  Returns `{:ok, %{rex_version, api_revision, host_id, capabilities}}` or `{:error, reason}`.
  For `:ssh` hosts whose host key is not yet approved, returns `{:pending_host_key, key_info}`.
  """
  @spec test_host(String.t(), keyword()) ::
          {:ok, map()} | {:pending_host_key, map()} | {:error, term()}
  def test_host(host_id, opts \\ []) when is_binary(host_id) do
    registry = Keyword.get(opts, :registry, HostRegistry)
    manager = Keyword.get(opts, :manager, __MODULE__)
    backend = Keyword.get(opts, :backend, Config.rex_backend())

    with {:ok, profile} <- HostRegistry.fetch_enabled(host_id, registry) do
      result =
        case profile.kind do
          :ssh -> test_ssh_host(profile, manager, backend, opts)
          _ -> probe_rex_backend(host_id, profile, registry, backend)
        end

      case HostRegistry.fetch_enabled(host_id, registry) do
        {:ok, %{revision: revision}} when revision == profile.revision -> result
        _ -> {:error, :host_reconfigured}
      end
    end
  end

  @doc """
  Explicitly approves a previously probed SSH host key for `host_id` and records
  it in the host's `known_hosts` file.
  """
  @spec approve_host_key(String.t(), map(), keyword()) :: :ok | {:error, term()}
  def approve_host_key(host_id, key_info, opts \\ [])
      when is_binary(host_id) and is_map(key_info) do
    registry = Keyword.get(opts, :registry, HostRegistry)

    case key_info do
      %{revision: revision} -> HostRegistry.approve_ssh_key(host_id, revision, key_info, registry)
      _ -> {:error, :host_reconfigured}
    end
  end

  @doc "Resets stored SSH trust and invalidates the current profile revision."
  @spec reset_host_trust(String.t(), keyword()) :: :ok | {:error, term()}
  def reset_host_trust(host_id, opts \\ []) when is_binary(host_id) do
    HostRegistry.reset_ssh_key(host_id, Keyword.get(opts, :registry, HostRegistry))
  end

  # --- GenServer Callbacks ---

  @impl true
  def init(opts) do
    {:ok, sup} = DynamicSupervisor.start_link(strategy: :one_for_one)
    :ok = HostRegistry.subscribe()

    runtime_dir =
      Keyword.get_lazy(opts, :runtime_dir, fn ->
        case File.stat("/run/rexweb") do
          {:ok, %{type: :directory}} -> "/run/rexweb"
          _ -> Path.join(System.tmp_dir!(), "rexweb-tunnels-#{:erlang.phash2(node())}")
        end
      end)

    _ = File.mkdir_p(runtime_dir)
    _ = File.chmod(runtime_dir, 0o700)

    {:ok,
     %{
       sup: sup,
       runtime_dir: runtime_dir,
       registry: Keyword.get(opts, :registry, HostRegistry),
       tunnels: %{}
     }}
  end

  @impl true
  def handle_call({:ensure_tunnel, host_id, opts}, _from, state) do
    registry = Keyword.get(opts, :registry, state.registry)

    with {:ok, %HostProfile{kind: :ssh} = profile} <-
           HostRegistry.fetch_enabled(host_id, registry),
         true <- Keyword.get(opts, :revision, profile.revision) == profile.revision do
      case state.tunnels[host_id] do
        %{pid: pid, revision: revision} when revision == profile.revision ->
          if Process.alive?(pid) do
            {:reply, {:ok, pid, revision}, state}
          else
            start_new_tunnel(profile, opts, stop_tunnel(host_id, state))
          end

        _ ->
          start_new_tunnel(profile, opts, stop_tunnel(host_id, state))
      end
    else
      {:ok, _} -> {:reply, {:error, :not_an_ssh_host}, state}
      false -> {:reply, {:error, :host_reconfigured}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:local_socket, host_id, expected}, _from, state) do
    result =
      with %{pid: pid, revision: revision} <- state.tunnels[host_id],
           {:ok, %{revision: ^revision}} <- HostRegistry.fetch_enabled(host_id, state.registry),
           true <- is_nil(expected) or expected == revision do
        case Tunnel.status(pid) do
          %{status: :connected, local_socket: sock} -> {:ok, sock}
          %{status: :error, error: err} -> {:error, err}
          %{status: status} -> {:error, {:ssh_tunnel_not_ready, status}}
        end
      else
        nil -> {:error, :ssh_tunnel_not_started}
        _ -> {:error, :host_reconfigured}
      end

    {:reply, result, state}
  catch
    :exit, _ -> {:reply, {:error, :ssh_tunnel_not_started}, state}
  end

  def handle_call({:disconnect, host_id}, _from, state) do
    state = stop_tunnel(host_id, state)
    {:reply, :ok, state}
  end

  def handle_call({:retry, host_id}, _from, state) do
    case Map.get(state.tunnels, host_id) do
      %{pid: pid} ->
        if Process.alive?(pid) do
          Tunnel.retry(pid)
          {:reply, :ok, state}
        else
          {:reply, {:error, :ssh_tunnel_not_started}, state}
        end

      nil ->
        {:reply, {:error, :ssh_tunnel_not_started}, state}
    end
  end

  def handle_call({:tunnel_status, host_id}, _from, state) do
    status =
      case Map.get(state.tunnels, host_id) do
        %{pid: pid} -> if Process.alive?(pid), do: Tunnel.status(pid), else: nil
        nil -> nil
      end

    {:reply, status, state}
  end

  def handle_call(:all_statuses, _from, state) do
    statuses =
      Enum.reduce(state.tunnels, %{}, fn {host_id, %{pid: pid}}, acc ->
        if Process.alive?(pid) do
          Map.put(acc, host_id, Tunnel.status(pid))
        else
          acc
        end
      end)

    {:reply, statuses, state}
  end

  @impl true
  def handle_info({:host_profile_changed, host_id, revision}, state) do
    case state.tunnels[host_id] do
      %{revision: ^revision} -> {:noreply, stop_tunnel(host_id, state)}
      _ -> {:noreply, state}
    end
  end

  def handle_info({:DOWN, mon, :process, pid, _reason}, state) do
    next_tunnels =
      Map.reject(state.tunnels, fn {_id, entry} -> entry.mon == mon and entry.pid == pid end)

    {:noreply, %{state | tunnels: next_tunnels}}
  end

  # --- Helpers ---

  defp start_new_tunnel(profile, opts, state) do
    child_opts =
      [profile: profile, runtime_dir: state.runtime_dir] ++
        Keyword.take(opts, [:connect_timeout_ms, :ssh_bin, :keyscan_bin])

    case DynamicSupervisor.start_child(state.sup, {Tunnel, child_opts}) do
      {:ok, pid} ->
        entry = %{pid: pid, mon: Process.monitor(pid), revision: profile.revision}
        {:reply, {:ok, pid, profile.revision}, put_in(state.tunnels[profile.id], entry)}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp stop_tunnel(host_id, state) do
    case Map.pop(state.tunnels, host_id) do
      {%{pid: pid, mon: mon}, rest} ->
        Process.demonitor(mon, [:flush])
        _ = DynamicSupervisor.terminate_child(state.sup, pid)
        %{state | tunnels: rest}

      {nil, _} ->
        state
    end
  end

  defp test_ssh_host(%HostProfile{kind: :ssh} = profile, manager, backend, opts) do
    known_hosts = Trust.known_hosts_path(profile.known_hosts_path)

    case probe_key(profile, known_hosts, opts) do
      {:pending_approval, key_info} ->
        {:pending_host_key, Map.put(key_info, :revision, profile.revision)}

      {:error, reason} ->
        {:error, reason}

      {:trusted, _key_info} ->
        case ensure_tunnel(
               profile.id,
               Keyword.merge(opts, server: manager, revision: profile.revision)
             ) do
          {:ok, local_sock} ->
            probe_bridge_socket(local_sock, profile, backend)

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp probe_key(profile, known_hosts, opts) do
    caller = self()
    registry = Keyword.get(opts, :registry, HostRegistry)

    {pid, monitor} =
      spawn_monitor(fn ->
        :ok = HostRegistry.subscribe()
        owner_monitor = Process.monitor(caller)

        result =
          with {:ok, %{revision: revision}} when revision == profile.revision <-
                 HostRegistry.fetch_enabled(profile.id, registry) do
            Trust.verify_or_probe(
              profile.ssh_host,
              profile.ssh_port,
              known_hosts,
              Keyword.merge(Keyword.take(opts, [:keyscan_bin, :timeout_ms]),
                owner_monitor: owner_monitor,
                host_revision: profile.revision
              )
            )
          else
            _ -> {:error, :host_reconfigured}
          end

        send(caller, {:ssh_key_result, self(), result})
      end)

    receive do
      {:ssh_key_result, ^pid, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^pid, _} ->
        {:error, :ssh_keyscan_failed}
    end
  end

  defp probe_rex_backend(host_id, profile, registry, backend) do
    with {:ok, client_opts} <- HostRegistry.client_opts(host_id, registry) do
      probe_with_client_opts(client_opts, profile, backend)
    end
  end

  defp probe_bridge_socket(local_sock, %HostProfile{expected_host_id: nil} = profile, backend) do
    # First-time unpinned SSH bridge: connect to discover observed Rex host_id for explicit pinning
    probe_with_client_opts([socket: local_sock], profile, backend)
  end

  defp probe_bridge_socket(
         local_sock,
         %HostProfile{expected_host_id: expected} = profile,
         backend
       ) do
    case RexEx.Endpoint.bridge(local_sock, expected, data: true) do
      {:ok, ep} -> probe_with_client_opts([endpoint: ep], profile, backend)
      {:error, reason} -> {:error, reason}
    end
  end

  defp probe_with_client_opts(client_opts, profile, backend) do
    case backend.start_client(client_opts) do
      {:ok, client} ->
        try do
          with :ok <- backend.await_ready(client, timeout: 4_000),
               {:ok, version} <- backend.server_version(client) do
            observed_host_id =
              case backend.server_status(client) do
                {:ok, status} when is_map(status) -> Map.get(status, "host_id")
                _ -> nil
              end

            {:ok,
             %{
               host_id: profile.id,
               revision: profile.revision,
               rex_version: Map.get(version, "rex_version"),
               api_revision: Map.get(version, "api_revision"),
               observed_host_id: observed_host_id,
               capabilities: profile.capabilities
             }}
          end
        after
          _ = backend.stop_client(client)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end
end
