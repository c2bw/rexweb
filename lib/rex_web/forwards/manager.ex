defmodule RexWeb.Forwards.Manager do
  @moduledoc """
  Owned IPv4 loopback port-forward manager backed by `RexWeb.Forwards.Worker`
  and `RexEx.Forwards.open/2` / `close/2` (P0 #2 / M16).

  Security invariants:
  - Permits literal `127.0.0.1` loopback addresses ONLY; rejects `0.0.0.0`, `::`,
    wildcards, or non-loopback destinations.
  - Reports `:active` and the actual allocated listener port ONLY after
    `RexEx.Forwards.open/2` succeeds.
  - Enforces bounded active forward count (`@max_forwards`), monitors worker
    processes, tracks cleanup uncertainty (`:cleanup_unknown`), and closes all
    forwards owned by a session immediately on logout.
  - Reverse forwarding and same-origin browser preview remain explicitly disabled.
  """

  use GenServer

  alias RexWeb.{Config, Forwards.Worker, HostRegistry}

  @max_forwards 8

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @spec validate_loopback_spec(map()) :: {:ok, map()} | {:error, atom()}
  def validate_loopback_spec(attrs) when is_map(attrs) do
    host_id = Map.get(attrs, :host_id) || Map.get(attrs, "host_id") || "local"
    session_id = Map.get(attrs, :session_id) || Map.get(attrs, "session_id")
    listen_host = Map.get(attrs, :listen_host) || Map.get(attrs, "listen_host") || "127.0.0.1"
    target_host = Map.get(attrs, :target_host) || Map.get(attrs, "target_host") || "127.0.0.1"
    target_port = Map.get(attrs, :target_port) || Map.get(attrs, "target_port")
    listen_port = Map.get(attrs, :listen_port) || Map.get(attrs, "listen_port") || 0

    direction =
      case Map.get(attrs, :direction) || Map.get(attrs, "direction") || :local do
        "local" -> :local
        other -> other
      end

    cond do
      direction != :local ->
        {:error, :reverse_forwarding_unsupported}

      not (is_binary(host_id) and byte_size(host_id) > 0) ->
        {:error, :invalid_host_id}

      listen_host != "127.0.0.1" or target_host != "127.0.0.1" ->
        {:error, :loopback_only_policy}

      not (is_binary(session_id) and byte_size(session_id) > 0) ->
        {:error, :invalid_session}

      not (is_integer(target_port) and target_port in 1..65535) ->
        {:error, :invalid_target_port}

      not (is_integer(listen_port) and listen_port in 0..65535) ->
        {:error, :invalid_listen_port}

      true ->
        {:ok,
         %{
           host_id: host_id,
           session_id: session_id,
           listen_host: "127.0.0.1",
           listen_port: listen_port,
           target_host: "127.0.0.1",
           target_port: target_port
         }}
    end
  end

  def validate_loopback_spec(_), do: {:error, :invalid_forward_spec}

  @spec open_forward(String.t(), map(), keyword()) :: {:ok, map()} | {:error, atom()}
  def open_forward(session_token, attrs, opts \\ [])
      when is_binary(session_token) and is_map(attrs) do
    server = Keyword.get(opts, :server, __MODULE__)
    GenServer.call(server, {:open, session_token, attrs, opts}, 15_000)
  end

  @doc """
  Alias kept for backwards compatibility; opens a real supervised forward.
  """
  @spec register_forward(String.t(), map(), GenServer.server()) ::
          {:ok, map()} | {:error, atom()}
  def register_forward(session_token, attrs, server \\ __MODULE__)
      when is_binary(session_token) and is_map(attrs) do
    open_forward(session_token, attrs, server: server)
  end

  @spec list_forwards(String.t(), GenServer.server()) :: [map()]
  def list_forwards(session_token, server \\ __MODULE__) when is_binary(session_token) do
    GenServer.call(server, {:list, session_token})
  end

  @spec close_forward(String.t(), String.t(), GenServer.server()) ::
          :ok | {:error, atom()}
  def close_forward(session_token, forward_id, server \\ __MODULE__)
      when is_binary(session_token) and is_binary(forward_id) do
    GenServer.call(server, {:close, session_token, forward_id}, 10_000)
  end

  @spec revoke_session(String.t(), GenServer.server()) :: :ok
  def revoke_session(session_token, server \\ __MODULE__) when is_binary(session_token) do
    GenServer.call(server, {:revoke_session, session_token}, 10_000)
  end

  @spec tunnel_instructions(map()) :: String.t()
  def tunnel_instructions(%{listen_host: host, listen_port: port}) do
    "Access on the RexWeb host at http://#{host}:#{port}/ (or tunnel via: ssh -L #{port}:#{host}:#{port} <rexweb-host>)"
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    :ok = HostRegistry.subscribe()

    {:ok,
     %{
       forwards: %{},
       monitors: %{},
       default_backend: Keyword.get(opts, :backend)
     }}
  end

  @impl true
  def terminate(_reason, state) do
    close_records_parallel(Map.values(state.forwards))
    :ok
  end

  @impl true
  def handle_call({:open, session_token, attrs, opts}, _from, state) do
    with {:ok, spec} <- validate_loopback_spec(attrs),
         {:ok, %{revision: revision}} <- HostRegistry.fetch_enabled(spec.host_id),
         true <- active_count(state.forwards) < @max_forwards do
      id = "fwd-" <> Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)
      backend = Keyword.get(opts, :backend) || state.default_backend || Config.rex_backend()

      case start_worker(id, spec, revision, backend) do
        {:ok, worker_pid, info} ->
          mon = Process.monitor(worker_pid)

          record =
            Map.merge(spec, %{
              id: id,
              session_token: session_token,
              host_revision: revision,
              worker_pid: worker_pid,
              listen_host: info.listen_host,
              listen_port: info.listen_port,
              status: :active,
              cleanup_status: :owned,
              closed_at: nil
            })

          monitors = Map.put(state.monitors, mon, id)

          {:reply, {:ok, public_record(record)},
           %{state | forwards: Map.put(state.forwards, id, record), monitors: monitors}}

        {:error, reason} ->
          {:reply, {:error, reason}, state}
      end
    else
      false -> {:reply, {:error, :forward_limit_reached}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:list, session_token}, _from, state) do
    list =
      state.forwards
      |> Map.values()
      |> Enum.filter(&(&1.session_token == session_token))
      |> Enum.map(&public_record/1)

    {:reply, list, state}
  end

  def handle_call({:close, session_token, forward_id}, _from, state) do
    case Map.get(state.forwards, forward_id) do
      %{session_token: ^session_token} = record ->
        result = stop_forward_record(record)

        case result do
          :ok ->
            {:reply, :ok, %{state | forwards: Map.delete(state.forwards, forward_id)}}

          {:error, :cleanup_unknown} ->
            updated = %{
              record
              | status: :closed,
                cleanup_status: :cleanup_unknown,
                worker_pid: nil,
                closed_at: System.monotonic_time()
            }

            {:reply, {:error, :cleanup_unknown},
             %{
               state
               | forwards: prune_closed_forwards(Map.put(state.forwards, forward_id, updated))
             }}

          {:error, reason} ->
            {:reply, {:error, reason},
             %{state | forwards: Map.delete(state.forwards, forward_id)}}
        end

      nil ->
        {:reply, {:error, :not_found}, state}

      _other ->
        {:reply, {:error, :unauthorized}, state}
    end
  end

  def handle_call({:revoke_session, session_token}, _from, state) do
    {to_close, kept} =
      Enum.split_with(state.forwards, fn {_id, rec} -> rec.session_token == session_token end)

    close_records_parallel(Enum.map(to_close, &elem(&1, 1)))
    {:reply, :ok, %{state | forwards: Map.new(kept)}}
  end

  @impl true
  def handle_info({:host_profile_changed, id, revision}, state) do
    {obsolete, kept} =
      Enum.split_with(state.forwards, fn {_id, forward} ->
        forward.host_id == id and forward.host_revision == revision
      end)

    close_records_parallel(Enum.map(obsolete, &elem(&1, 1)))
    {:noreply, %{state | forwards: Map.new(kept)}}
  end

  @impl true
  def handle_info({:forward_closed, forward_id, _reason, cleanup_status}, state) do
    case Map.get(state.forwards, forward_id) do
      nil ->
        {:noreply, state}

      rec ->
        forwards =
          if cleanup_status == :cleanup_unknown do
            updated = %{
              rec
              | status: :closed,
                cleanup_status: cleanup_status,
                worker_pid: nil,
                closed_at: System.monotonic_time()
            }

            prune_closed_forwards(Map.put(state.forwards, forward_id, updated))
          else
            Map.delete(state.forwards, forward_id)
          end

        {:noreply, %{state | forwards: forwards}}
    end
  end

  def handle_info({:DOWN, mon, :process, _pid, _reason}, state) do
    case Map.pop(state.monitors, mon) do
      {nil, _} ->
        {:noreply, state}

      {forward_id, monitors} ->
        forwards =
          case Map.get(state.forwards, forward_id) do
            %{status: :active} = rec ->
              prune_closed_forwards(
                Map.put(state.forwards, forward_id, %{
                  rec
                  | status: :closed,
                    cleanup_status: :cleanup_unknown,
                    worker_pid: nil,
                    closed_at: System.monotonic_time()
                })
              )

            _ ->
              state.forwards
          end

        {:noreply, %{state | forwards: forwards, monitors: monitors}}
    end
  end

  def handle_info({:EXIT, _pid, _reason}, state) do
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp start_worker(id, spec, revision, backend) do
    case Worker.start_link(
           manager_pid: self(),
           forward_id: id,
           spec: spec,
           expected_revision: revision,
           backend: backend
         ) do
      {:ok, pid} ->
        {:ok, pid, Worker.info(pid)}

      {:error, {:open_failed, %{outcome: :outcome_unknown}}} ->
        {:error, :outcome_unknown}

      {:error, {:open_failed, %{kind: kind}}} ->
        {:error, kind}

      {:error, {:open_failed, reason}} ->
        {:error, reason}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp close_records_parallel([]), do: :ok

  defp close_records_parallel(records) do
    records
    |> Task.async_stream(&stop_forward_record/1,
      max_concurrency: @max_forwards,
      timeout: 5_500,
      on_timeout: :kill_task
    )
    |> Stream.run()
  end

  defp stop_forward_record(%{worker_pid: pid, cleanup_status: cleanup_status}) when is_pid(pid) do
    if Process.alive?(pid) do
      try do
        Worker.close(pid)
      catch
        :exit, _ -> {:error, :cleanup_unknown}
      end
    else
      if cleanup_status == :closed, do: :ok, else: {:error, :cleanup_unknown}
    end
  end

  defp stop_forward_record(%{cleanup_status: :cleanup_unknown}), do: {:error, :cleanup_unknown}
  defp stop_forward_record(_), do: :ok

  defp active_count(forwards) do
    Enum.count(forwards, fn {_id, r} -> r.status == :active end)
  end

  defp prune_closed_forwards(forwards) do
    closed =
      forwards
      |> Enum.filter(fn {_id, r} -> r.status == :closed end)
      |> Enum.sort_by(fn {_id, r} -> Map.get(r, :closed_at, 0) end, :asc)

    if length(closed) > 20 do
      to_drop = closed |> Enum.take(length(closed) - 20) |> Enum.map(&elem(&1, 0))
      Map.drop(forwards, to_drop)
    else
      forwards
    end
  end

  defp public_record(rec) do
    rec
    |> Map.drop([:session_token, :worker_pid, :host_revision, :closed_at])
    |> Map.put(:instructions, tunnel_instructions(rec))
  end
end
