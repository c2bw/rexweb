defmodule RexWeb.Activity.Service do
  @moduledoc """
  Independent, non-blocking, bounded global activity service across configured
  Rex hosts.

  Invariants:
  - `snapshot/1` always returns the cached `Reducer` immediately with zero
    network I/O on the GenServer process, so slow or unreachable hosts never
    block LiveView mount or UI rendering.
  - Host polls execute in linked/monitored background worker processes with
    bounded concurrency (`@max_concurrent_polls`) and strict per-host deadlines
    (`@default_host_timeout_ms`).
  - Distinguishes authoritative complete polls from incomplete/truncated/failed
    polls: complete polls prune deleted resources; incomplete or cap-exceeded
    polls preserve unverified entries and mark them `stale?: true`; disabled or
    removed hosts are pruned from the activity index.
  - Publishes only redacted metadata snapshots over `Phoenix.PubSub`
    (`"rexweb:activity"`), never terminal bytes, and never infers program state
    from terminal output.
  """

  use GenServer

  alias RexWeb.Activity.Reducer
  alias RexWeb.{Config, HostRegistry}

  @topic "rexweb:activity"
  @default_max_sessions_per_host 16
  @default_max_blocks_per_session 32
  @default_poll_interval_ms 15_000
  @default_host_timeout_ms 5_000
  @default_max_concurrency 4

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  def topic, do: @topic

  @spec snapshot(GenServer.server()) :: Reducer.t()
  def snapshot(server \\ __MODULE__) do
    GenServer.call(server, :snapshot)
  end

  @spec sync_host(String.t(), keyword()) :: :ok | {:error, atom()}
  def sync_host(host_id, opts \\ []) when is_binary(host_id) do
    server = Keyword.get(opts, :server, __MODULE__)
    timeout = Keyword.get(opts, :timeout, 15_000)
    GenServer.call(server, {:sync_host, host_id, opts}, timeout)
  end

  @spec sync_all(keyword()) :: :ok
  def sync_all(opts \\ []) do
    server = Keyword.get(opts, :server, __MODULE__)
    GenServer.call(server, {:sync_all, opts}, 10_000)
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    poll_interval =
      Keyword.get_lazy(opts, :poll_interval_ms, fn ->
        if Application.get_env(:rex_web, :activity_poll_enabled, false),
          do: @default_poll_interval_ms,
          else: nil
      end)

    state = %{
      reducer: Reducer.new(),
      default_backend: Keyword.get(opts, :backend),
      poll_interval_ms: poll_interval,
      host_timeout_ms: Keyword.get(opts, :host_timeout_ms, @default_host_timeout_ms),
      max_concurrency: Keyword.get(opts, :max_concurrency, @default_max_concurrency),
      max_sessions_per_host:
        Keyword.get(opts, :max_sessions_per_host, @default_max_sessions_per_host),
      max_blocks_per_session:
        Keyword.get(opts, :max_blocks_per_session, @default_max_blocks_per_session),
      poll_timer: nil,
      in_flight: %{},
      queue: :queue.new(),
      poll_cursors: %{}
    }

    {:ok, schedule_next_poll(state)}
  end

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.in_flight, fn {_host_id, job} ->
      if job.timer, do: Process.cancel_timer(job.timer)
      if is_pid(job.pid) and Process.alive?(job.pid), do: Process.exit(job.pid, :kill)
    end)

    :ok
  end

  @impl true
  def handle_call(:snapshot, _from, state) do
    {:reply, state.reducer, state}
  end

  def handle_call({:sync_host, host_id, opts}, from, state) do
    backend = Keyword.get(opts, :backend) || state.default_backend || Config.rex_backend()

    case HostRegistry.client_opts(host_id) do
      {:ok, client_opts} ->
        state = enqueue_or_attach_poll(state, host_id, client_opts, backend, from)
        {:noreply, state}

      {:error, reason} when reason in [:unknown_host, :host_disabled] ->
        next_reducer = Reducer.remove_host(state.reducer, host_id)
        broadcast(next_reducer)

        {:reply, {:error, reason},
         %{
           state
           | reducer: next_reducer,
             poll_cursors: Map.delete(state.poll_cursors, host_id)
         }}

      {:error, reason} ->
        next_reducer = Reducer.mark_host_stale(state.reducer, host_id)
        broadcast(next_reducer)
        {:reply, {:error, reason}, %{state | reducer: next_reducer}}
    end
  end

  def handle_call({:sync_all, opts}, _from, state) do
    backend = Keyword.get(opts, :backend) || state.default_backend || Config.rex_backend()
    next_state = dispatch_sync_all(state, backend)
    {:reply, :ok, next_state}
  end

  @impl true
  def handle_info(:poll_all, state) do
    backend = state.default_backend || Config.rex_backend()
    state = %{state | poll_timer: nil}
    next_state = dispatch_sync_all(state, backend)
    {:noreply, schedule_next_poll(next_state)}
  end

  def handle_info({:poll_result, host_id, pid, result}, state) do
    case Map.get(state.in_flight, host_id) do
      %{pid: ^pid} = job ->
        if job.timer, do: Process.cancel_timer(job.timer)
        Process.demonitor(job.mon, [:flush])
        state = %{state | in_flight: Map.delete(state.in_flight, host_id)}

        {reply, next_reducer, next_cursors} =
          apply_fenced_poll_result(state, host_id, job.client_opts, result)

        broadcast(next_reducer)
        reply_waiters(job.waiters, reply)
        {:noreply, drain_queue(%{state | reducer: next_reducer, poll_cursors: next_cursors})}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:poll_timeout, host_id, pid}, state) do
    case Map.get(state.in_flight, host_id) do
      %{pid: ^pid} = job ->
        Process.demonitor(job.mon, [:flush])
        if Process.alive?(pid), do: Process.exit(pid, :kill)
        state = %{state | in_flight: Map.delete(state.in_flight, host_id)}
        next_reducer = Reducer.mark_host_stale(state.reducer, host_id)
        broadcast(next_reducer)
        reply_waiters(job.waiters, {:error, :timeout})
        {:noreply, drain_queue(%{state | reducer: next_reducer})}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, mon, :process, pid, reason}, state) do
    case Enum.find(state.in_flight, fn {_hid, job} -> job.mon == mon and job.pid == pid end) do
      {host_id, job} ->
        if job.timer, do: Process.cancel_timer(job.timer)
        state = %{state | in_flight: Map.delete(state.in_flight, host_id)}

        {reply, next_reducer} =
          if reason == :normal do
            {:ok, state.reducer}
          else
            {{:error, :worker_exited}, Reducer.mark_host_stale(state.reducer, host_id)}
          end

        broadcast(next_reducer)
        reply_waiters(job.waiters, reply)
        {:noreply, drain_queue(%{state | reducer: next_reducer})}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}
  def handle_info(_other, state), do: {:noreply, state}

  # --- Async Scheduling & Concurrency Control ---

  defp dispatch_sync_all(state, backend) do
    enabled_hosts =
      HostRegistry.list_public()
      |> Enum.filter(& &1.enabled?)

    enabled_ids = MapSet.new(enabled_hosts, & &1.id)

    # Prune entries belonging to hosts that were disabled or removed from HostRegistry
    stale_or_removed_hosts =
      state.reducer.entries
      |> Map.values()
      |> Enum.map(& &1.host_id)
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(enabled_ids, &1))

    state =
      if stale_or_removed_hosts == [] do
        state
      else
        pruned =
          Enum.reduce(stale_or_removed_hosts, state.reducer, fn hid, acc ->
            Reducer.remove_host(acc, hid)
          end)

        broadcast(pruned)

        %{
          state
          | reducer: pruned,
            poll_cursors: Map.drop(state.poll_cursors, stale_or_removed_hosts)
        }
      end

    Enum.reduce(enabled_hosts, state, fn host, acc ->
      case HostRegistry.client_opts(host.id) do
        {:ok, client_opts} ->
          enqueue_or_attach_poll(acc, host.id, client_opts, backend, nil)

        {:error, reason} when reason in [:unknown_host, :host_disabled] ->
          pruned = Reducer.remove_host(acc.reducer, host.id)
          broadcast(pruned)

          %{
            acc
            | reducer: pruned,
              poll_cursors: Map.delete(acc.poll_cursors, host.id)
          }

        {:error, _reason} ->
          marked = Reducer.mark_host_stale(acc.reducer, host.id)
          broadcast(marked)
          %{acc | reducer: marked}
      end
    end)
  end

  defp enqueue_or_attach_poll(state, host_id, client_opts, backend, waiter) do
    case Map.get(state.in_flight, host_id) do
      %{client_opts: ^client_opts, waiters: waiters} = job ->
        updated_waiters = if waiter, do: [waiter | waiters], else: waiters
        %{state | in_flight: Map.put(state.in_flight, host_id, %{job | waiters: updated_waiters})}

      %{} = stale_job ->
        # Host was reconfigured while an older poll was still in-flight: cancel stale worker
        if stale_job.timer, do: Process.cancel_timer(stale_job.timer)
        Process.demonitor(stale_job.mon, [:flush])
        if Process.alive?(stale_job.pid), do: Process.exit(stale_job.pid, :kill)
        reply_waiters(stale_job.waiters, {:error, :host_reconfigured})
        pruned = Reducer.remove_host(state.reducer, host_id)
        broadcast(pruned)

        state = %{
          state
          | in_flight: Map.delete(state.in_flight, host_id),
            reducer: pruned,
            poll_cursors: Map.delete(state.poll_cursors, host_id)
        }

        if map_size(state.in_flight) < state.max_concurrency do
          start_poll_worker(state, host_id, client_opts, backend, List.wrap(waiter))
        else
          enqueue_pending(state, host_id, client_opts, backend, waiter)
        end

      nil ->
        if map_size(state.in_flight) < state.max_concurrency do
          start_poll_worker(state, host_id, client_opts, backend, List.wrap(waiter))
        else
          enqueue_pending(state, host_id, client_opts, backend, waiter)
        end
    end
  end

  defp enqueue_pending(state, host_id, client_opts, backend, waiter) do
    # Avoid duplicate queued entries for the same host_id; attach waiter if already queued
    items = :queue.to_list(state.queue)

    case Enum.find_index(items, fn {hid, _, _, _} -> hid == host_id end) do
      nil ->
        item = {host_id, client_opts, backend, List.wrap(waiter)}
        %{state | queue: :queue.in(item, state.queue)}

      idx ->
        updated =
          List.update_at(items, idx, fn {hid, copts, b, ws} ->
            {hid, copts, b, if(waiter, do: [waiter | ws], else: ws)}
          end)

        %{state | queue: :queue.from_list(updated)}
    end
  end

  defp drain_queue(state) do
    if map_size(state.in_flight) < state.max_concurrency do
      case :queue.out(state.queue) do
        {{:value, {host_id, queued_opts, backend, waiters}}, rest} ->
          state = %{state | queue: rest}

          state =
            case HostRegistry.client_opts(host_id) do
              {:ok, current_opts} ->
                state =
                  if current_opts != queued_opts do
                    pruned = Reducer.remove_host(state.reducer, host_id)
                    broadcast(pruned)

                    %{
                      state
                      | reducer: pruned,
                        poll_cursors: Map.delete(state.poll_cursors, host_id)
                    }
                  else
                    state
                  end

                if Map.has_key?(state.in_flight, host_id) do
                  Enum.reduce(waiters, state, fn w, acc ->
                    enqueue_or_attach_poll(acc, host_id, current_opts, backend, w)
                  end)
                else
                  start_poll_worker(state, host_id, current_opts, backend, waiters)
                end

              {:error, reason} when reason in [:unknown_host, :host_disabled] ->
                pruned = Reducer.remove_host(state.reducer, host_id)
                broadcast(pruned)
                reply_waiters(waiters, {:error, reason})

                %{
                  state
                  | reducer: pruned,
                    poll_cursors: Map.delete(state.poll_cursors, host_id)
                }

              {:error, reason} ->
                marked = Reducer.mark_host_stale(state.reducer, host_id)
                broadcast(marked)
                reply_waiters(waiters, {:error, reason})
                %{state | reducer: marked}
            end

          drain_queue(state)

        {:empty, _} ->
          state
      end
    else
      state
    end
  end

  defp start_poll_worker(state, host_id, client_opts, backend, waiters) do
    service_pid = self()
    timeout_ms = state.host_timeout_ms
    max_sessions = state.max_sessions_per_host
    max_blocks = state.max_blocks_per_session
    cursor = Map.get(state.poll_cursors, host_id, %{session_offset: 0, block_offsets: %{}})

    pid =
      spawn_link(fn ->
        result =
          poll_host(backend, client_opts, timeout_ms, max_sessions, max_blocks, cursor)

        send(service_pid, {:poll_result, host_id, self(), result})
      end)

    mon = Process.monitor(pid)
    timer = Process.send_after(self(), {:poll_timeout, host_id, pid}, timeout_ms)

    job = %{pid: pid, mon: mon, timer: timer, waiters: waiters, client_opts: client_opts}
    %{state | in_flight: Map.put(state.in_flight, host_id, job)}
  end

  defp apply_fenced_poll_result(state, host_id, job_client_opts, result) do
    case HostRegistry.client_opts(host_id) do
      {:ok, ^job_client_opts} ->
        case result do
          {:ok, records, complete?, next_cursor} ->
            {:ok, Reducer.reconcile_host_poll(state.reducer, host_id, records, complete?),
             Map.put(state.poll_cursors, host_id, next_cursor)}

          {:error, reason} ->
            {{:error, reason}, Reducer.mark_host_stale(state.reducer, host_id),
             state.poll_cursors}
        end

      {:ok, _reconfigured_opts} ->
        {{:error, :host_reconfigured}, Reducer.remove_host(state.reducer, host_id),
         Map.delete(state.poll_cursors, host_id)}

      {:error, reason} when reason in [:unknown_host, :host_disabled] ->
        {{:error, reason}, Reducer.remove_host(state.reducer, host_id),
         Map.delete(state.poll_cursors, host_id)}

      {:error, reason} ->
        {{:error, reason}, Reducer.mark_host_stale(state.reducer, host_id), state.poll_cursors}
    end
  end

  defp reply_waiters(waiters, reply) do
    Enum.each(waiters, fn from -> GenServer.reply(from, reply) end)
  end

  # --- Worker-Side Polling (Runs Outside GenServer) ---

  defp poll_host(backend, client_opts, timeout_ms, max_sessions, max_blocks, cursor) do
    case backend.start_client(client_opts) do
      {:ok, client} ->
        try do
          with :ok <- backend.await_ready(client, timeout: timeout_ms),
               {:ok, raw_sessions} <- backend.list_sessions(client) do
            session_offset = Map.get(cursor, :session_offset, 0)
            block_offsets = Map.get(cursor, :block_offsets, %{})

            {sessions, truncated_sessions?, next_session_offset} =
              take_fair_slice(raw_sessions, session_offset, max_sessions)

            live_session_ids =
              raw_sessions
              |> Enum.map(&(Map.get(&1, "session_id") || Map.get(&1, :id)))
              |> Enum.filter(&is_binary/1)
              |> MapSet.new()

            pruned_block_offsets =
              Map.filter(block_offsets, fn {sid, _} -> MapSet.member?(live_session_ids, sid) end)

            {records, complete?, next_block_offsets} =
              Enum.reduce(
                sessions,
                {[], not truncated_sessions?, pruned_block_offsets},
                fn s, {rec_acc, comp_acc, b_offs} ->
                  sid = Map.get(s, "session_id") || Map.get(s, :id)
                  poll_session(backend, client, sid, max_blocks, rec_acc, comp_acc, b_offs)
                end
              )

            next_cursor = %{
              session_offset: next_session_offset,
              block_offsets: next_block_offsets
            }

            {:ok, records, complete?, next_cursor}
          end
        after
          _ = backend.stop_client(client)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp poll_session(backend, client, sid, max_blocks, records, complete?, block_offsets)
       when is_binary(sid) do
    case backend.session_blocks(client, sid) do
      {:ok, blocks} when is_list(blocks) ->
        offset = Map.get(block_offsets, sid, 0)

        {sliced_blocks, truncated_blocks?, next_offset} =
          take_fair_slice(blocks, offset, max_blocks)

        next_block_offsets =
          if truncated_blocks?,
            do: Map.put(block_offsets, sid, next_offset),
            else: Map.delete(block_offsets, sid)

        {next_records, next_complete?} =
          Enum.reduce(sliced_blocks, {records, complete? and not truncated_blocks?}, fn b,
                                                                                        {rec_acc,
                                                                                         comp_acc} ->
            bid = Map.get(b, "block_id") || Map.get(b, :id)
            poll_block(backend, client, sid, bid, rec_acc, comp_acc)
          end)

        {next_records, next_complete?, next_block_offsets}

      _ ->
        {records, false, block_offsets}
    end
  end

  defp poll_session(_, _, _, _, records, complete?, block_offsets),
    do: {records, complete?, block_offsets}

  defp take_fair_slice(list, offset, limit)
       when is_list(list) and is_integer(limit) and limit > 0 do
    total = length(list)

    if total <= limit do
      {list, false, 0}
    else
      start = rem(max(offset, 0), total)
      {head_part, tail_part} = Enum.split(list, start)
      slice = Enum.take(tail_part ++ head_part, limit)
      next_offset = rem(start + limit, total)
      {slice, true, next_offset}
    end
  end

  defp take_fair_slice(list, _offset, _limit) when is_list(list), do: {list, false, 0}

  defp poll_block(backend, client, sid, bid, records, complete?)
       when is_binary(bid) do
    with {:ok, target} <- backend.bind_target(client, sid, bid),
         {:ok, status_map} when is_map(status_map) <- backend.program_status(client, target) do
      new_records =
        Enum.reduce(status_map, records, fn {prog_key, rec}, acc ->
          [{sid, bid, to_string(prog_key), rec} | acc]
        end)

      {new_records, complete?}
    else
      _ -> {records, false}
    end
  end

  defp poll_block(_, _, _, _, records, complete?), do: {records, complete?}

  defp schedule_next_poll(%{poll_interval_ms: ms} = state)
       when is_integer(ms) and ms > 0 do
    timer = Process.send_after(self(), :poll_all, ms)
    %{state | poll_timer: timer}
  end

  defp schedule_next_poll(state), do: state

  defp broadcast(reducer) do
    Phoenix.PubSub.broadcast(RexWeb.PubSub, @topic, {:global_activity_update, reducer})
  end
end
