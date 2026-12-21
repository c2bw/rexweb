defmodule RexWeb.Forwards.Worker do
  @moduledoc """
  Supervised per-forward owner process that owns a dedicated `RexEx` client and
  `RexEx.Forwards` handle for one operator-requested IPv4 loopback forward.

  Invariants:
  - Connects strictly to the resolved `host_id` socket via `RexWeb.HostRegistry`
    (never falls back to another host).
  - Opens the listener via `RexBackend.open_forward/2` synchronously before
    reporting `:active` and the actual allocated port.
  - Handles `{:rex_ex_forward, pid, {:closed, reason, cleanup}}` notifications
    and reports `:cleanup_unknown` explicitly without replaying.
  - Closes the forward and stops its dedicated `RexEx` client on termination.
  """

  use GenServer

  alias RexWeb.{Config, HostRegistry}

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, timeout: 12_000)
  end

  def info(worker), do: GenServer.call(worker, :info, 5_000)
  def close(worker), do: GenServer.call(worker, :close, 5_000)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    backend = Keyword.get(opts, :backend, Config.rex_backend())
    manager_pid = Keyword.fetch!(opts, :manager_pid)
    forward_id = Keyword.fetch!(opts, :forward_id)
    spec = Keyword.fetch!(opts, :spec)
    expected_revision = Keyword.get(opts, :expected_revision)

    case resolve_client_opts(spec.host_id, expected_revision) do
      {:ok, client_opts} ->
        case backend.start_client(client_opts) do
          {:ok, client} ->
            with :ok <- backend.await_ready(client, timeout: 5_000),
                 {:ok, handle} <-
                   backend.open_forward(client,
                     session_id: spec.session_id,
                     direction: :local,
                     listen: {spec.listen_host, spec.listen_port},
                     destination: {spec.target_host, spec.target_port}
                   ) do
              {actual_host, actual_port} = handle.address

              {:ok,
               %{
                 backend: backend,
                 manager_pid: manager_pid,
                 forward_id: forward_id,
                 client: client,
                 handle: handle,
                 spec: %{spec | listen_host: actual_host, listen_port: actual_port},
                 status: :active,
                 cleanup_status: :owned,
                 closed?: false
               }}
            else
              {:error, reason} ->
                stop_client_safe(backend, client)
                {:stop, {:open_failed, reason}}
            end

          {:error, reason} ->
            {:stop, {:open_failed, reason}}
        end

      {:error, reason} ->
        {:stop, {:open_failed, reason}}
    end
  end

  @impl true
  def handle_call(:info, _from, state) do
    {:reply,
     %{
       listen_host: state.spec.listen_host,
       listen_port: state.spec.listen_port,
       target_host: state.spec.target_host,
       target_port: state.spec.target_port,
       status: state.status,
       cleanup_status: state.cleanup_status
     }, state}
  end

  def handle_call(:close, _from, state) do
    {result, state} = do_close(state)
    {:stop, :normal, result, state}
  end

  @impl true
  def handle_info({:rex_ex_forward, _pid, {:closed, reason, cleanup}}, state) do
    cleanup_status = normalize_cleanup(cleanup)

    send(
      state.manager_pid,
      {:forward_closed, state.forward_id, reason, cleanup_status}
    )

    state = %{state | status: :closed, cleanup_status: cleanup_status, closed?: true}
    stop_client_safe(state.backend, state.client)
    {:stop, :normal, state}
  end

  def handle_info({:EXIT, pid, reason}, %{manager_pid: pid} = state) do
    _ = do_close(state)
    {:stop, {:manager_exited, reason}, %{state | closed?: true}}
  end

  def handle_info({:EXIT, pid, reason}, %{client: pid} = state) do
    cleanup_status = :cleanup_unknown

    send(
      state.manager_pid,
      {:forward_closed, state.forward_id, {:client_exited, reason}, cleanup_status}
    )

    state = %{state | status: :closed, cleanup_status: cleanup_status, closed?: true}
    {:stop, :normal, state}
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if not state.closed? do
      _ = do_close(state)
    end

    :ok
  end

  defp do_close(%{closed?: true} = state), do: {:ok, state}

  defp do_close(state) do
    result =
      case state.backend.close_forward(state.client, state.handle) do
        :ok -> :ok
        {:error, %{kind: :cleanup_unknown}} -> {:error, :cleanup_unknown}
        {:error, %{outcome: :outcome_unknown}} -> {:error, :cleanup_unknown}
        {:error, reason} -> {:error, reason}
      end

    stop_client_safe(state.backend, state.client)
    cleanup = if result == :ok, do: :closed, else: :cleanup_unknown
    {result, %{state | closed?: true, status: :closed, cleanup_status: cleanup}}
  end

  defp stop_client_safe(backend, client) when is_pid(client) do
    try do
      backend.stop_client(client)
    catch
      _, _ -> :ok
    end
  end

  defp stop_client_safe(_, _), do: :ok

  defp resolve_client_opts(host_id, nil) do
    HostRegistry.client_opts(host_id)
  end

  defp resolve_client_opts(host_id, expected_revision) do
    case HostRegistry.connection_opts(host_id) do
      {:ok, client_opts, ^expected_revision} -> {:ok, client_opts}
      {:ok, _client_opts, _other_revision} -> {:error, :host_profile_changed}
      {:error, reason} -> {:error, reason}
    end
  end

  defp normalize_cleanup(:ok), do: :closed
  defp normalize_cleanup({:cleanup_unknown, _}), do: :cleanup_unknown
  defp normalize_cleanup(:cleanup_unknown), do: :cleanup_unknown
  defp normalize_cleanup(_), do: :cleanup_unknown
end
