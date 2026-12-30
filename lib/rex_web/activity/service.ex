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
  @default_max_sessions_per_host 64
  @default_max_blocks_per_session 32
  @default_max_blocks_per_poll 256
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

  @doc """
  Asynchronously reconciles live authoritative statuses for a single session into
  the cached reducer, fenced by `host_revision`.
  """
  @spec sync_session_statuses(String.t(), integer(), String.t(), map(), keyword()) :: :ok
  def sync_session_statuses(host_id, host_revision, session_id, statuses_by_block, opts \\ [])
      when is_binary(host_id) and is_integer(host_revision) and is_binary(session_id) and
             is_map(statuses_by_block) do
    server = Keyword.get(opts, :server, __MODULE__)

    GenServer.cast(
      server,
      {:sync_session_statuses, host_id, host_revision, session_id, statuses_by_block}
    )
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    :ok = HostRegistry.subscribe()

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
      max_blocks_per_poll: Keyword.get(opts, :max_blocks_per_poll, @default_max_blocks_per_poll),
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

    case HostRegistry.fetch_enabled(host_id) do
      {:ok, %{revision: revision}} ->
        state = enqueue_or_attach_poll(state, host_id, revision, backend, from)
        {:noreply, state}

      {:error, reason} ->
        next_reducer = Reducer.remove_host(state.reducer, host_id)
        maybe_broadcast(state.reducer, next_reducer)

        {:reply, {:error, reason},
         %{
           state
           | reducer: next_reducer,
             poll_cursors: Map.delete(state.poll_cursors, host_id)
         }}
    end
  end

  def handle_call({:sync_all, opts}, _from, state) do
    backend = Keyword.get(opts, :backend) || state.default_backend || Config.rex_backend()
    next_state = dispatch_sync_all(state, backend)
    {:reply, :ok, next_state}
  end

  @impl true
  def handle_cast(
        {:sync_session_statuses, host_id, host_revision, session_id, statuses_by_block},
        state
      ) do
    case HostRegistry.fetch_enabled(host_id) do
      {:ok, %{revision: ^host_revision}} ->
        records =
          for {block_id, status_map} <- statuses_by_block,
              is_binary(block_id) and is_map(status_map),
              {prog_key, rec} <- status_map,
              is_map(rec),
              do: {block_id, to_string(prog_key), rec}

        next_reducer = Reducer.reconcile_session(state.reducer, host_id, session_id, records)
        maybe_broadcast(state.reducer, next_reducer)
        {:noreply, %{state | reducer: next_reducer}}

      _ ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(:poll_all, state) do
    backend = state.default_backend || Config.rex_backend()
    state = %{state | poll_timer: nil}
    next_state = dispatch_sync_all(state, backend)
    {:noreply, schedule_next_poll(next_state)}
  end

  def handle_info({:host_profile_changed, host_id, revision}, state) do
    reason =
      case HostRegistry.fetch_enabled(host_id) do
        {:ok, _} -> :host_reconfigured
        {:error, err} -> err
      end

    state =
      case Map.get(state.in_flight, host_id) do
        %{revision: ^revision} = job ->
          if job.timer, do: Process.cancel_timer(job.timer)
          Process.demonitor(job.mon, [:flush])
          if Process.alive?(job.pid), do: Process.exit(job.pid, :kill)
          reply_waiters(job.waiters, {:error, reason})
          %{state | in_flight: Map.delete(state.in_flight, host_id)}

        _ ->
          state
      end

    {dropped_queue, kept_queue} =
      state.queue
      |> :queue.to_list()
      |> Enum.split_with(fn {hid, rev, _, _} -> hid == host_id and rev == revision end)

    Enum.each(dropped_queue, fn {_hid, _rev, _b, waiters} ->
      reply_waiters(waiters, {:error, reason})
    end)

    next_reducer = Reducer.remove_host(state.reducer, host_id)
    maybe_broadcast(state.reducer, next_reducer)

    state = %{
      state
      | queue: :queue.from_list(kept_queue),
        reducer: next_reducer,
        poll_cursors: Map.delete(state.poll_cursors, host_id)
    }

    {:noreply, drain_queue(state)}
  end

  def handle_info({:poll_result, host_id, pid, result}, state) do
    case Map.get(state.in_flight, host_id) do
      %{pid: ^pid} = job ->
        if job.timer, do: Process.cancel_timer(job.timer)
        Process.demonitor(job.mon, [:flush])
        state = %{state | in_flight: Map.delete(state.in_flight, host_id)}

        {reply, next_reducer, next_cursors} =
          apply_fenced_poll_result(state, host_id, job.revision, result)

        maybe_broadcast(state.reducer, next_reducer)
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
        maybe_broadcast(state.reducer, next_reducer)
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

        maybe_broadcast(state.reducer, next_reducer)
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
    initial_reducer = state.reducer

    enabled_hosts =
      HostRegistry.list_public()
      |> Enum.filter(& &1.enabled?)

    enabled_ids = MapSet.new(enabled_hosts, & &1.id)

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

        %{
          state
          | reducer: pruned,
            poll_cursors: Map.drop(state.poll_cursors, stale_or_removed_hosts)
        }
      end

    state =
      Enum.reduce(enabled_hosts, state, fn host, acc ->
        case HostRegistry.fetch_enabled(host.id) do
          {:ok, %{revision: revision}} ->
            enqueue_or_attach_poll(acc, host.id, revision, backend, nil)

          {:error, _reason} ->
            pruned = Reducer.remove_host(acc.reducer, host.id)

            %{
              acc
              | reducer: pruned,
                poll_cursors: Map.delete(acc.poll_cursors, host.id)
            }
        end
      end)

    maybe_broadcast(initial_reducer, state.reducer)
    state
  end

  defp enqueue_or_attach_poll(state, host_id, revision, backend, waiter) do
    case Map.get(state.in_flight, host_id) do
      %{revision: ^revision, waiters: waiters} = job ->
        updated_waiters = if waiter, do: [waiter | waiters], else: waiters
        %{state | in_flight: Map.put(state.in_flight, host_id, %{job | waiters: updated_waiters})}

      %{} = stale_job ->
        if stale_job.timer, do: Process.cancel_timer(stale_job.timer)
        Process.demonitor(stale_job.mon, [:flush])
        if Process.alive?(stale_job.pid), do: Process.exit(stale_job.pid, :kill)
        reply_waiters(stale_job.waiters, {:error, :host_reconfigured})
        pruned = Reducer.remove_host(state.reducer, host_id)
        maybe_broadcast(state.reducer, pruned)

        state = %{
          state
          | in_flight: Map.delete(state.in_flight, host_id),
            reducer: pruned,
            poll_cursors: Map.delete(state.poll_cursors, host_id)
        }

        if map_size(state.in_flight) < state.max_concurrency do
          start_poll_worker(state, host_id, revision, backend, List.wrap(waiter))
        else
          enqueue_pending(state, host_id, revision, backend, waiter)
        end

      nil ->
        if map_size(state.in_flight) < state.max_concurrency do
          start_poll_worker(state, host_id, revision, backend, List.wrap(waiter))
        else
          enqueue_pending(state, host_id, revision, backend, waiter)
        end
    end
  end

  defp enqueue_pending(state, host_id, revision, backend, waiter) do
    items = :queue.to_list(state.queue)

    case Enum.find_index(items, fn {hid, _, _, _} -> hid == host_id end) do
      nil ->
        item = {host_id, revision, backend, List.wrap(waiter)}
        %{state | queue: :queue.in(item, state.queue)}

      idx ->
        updated =
          List.update_at(items, idx, fn {hid, _rev, _b, ws} ->
            {hid, revision, backend, if(waiter, do: [waiter | ws], else: ws)}
          end)

        %{state | queue: :queue.from_list(updated)}
    end
  end

  defp drain_queue(state) do
    if map_size(state.in_flight) < state.max_concurrency do
      case :queue.out(state.queue) do
        {{:value, {host_id, queued_rev, backend, waiters}}, rest} ->
          state = %{state | queue: rest}

          state =
            case HostRegistry.fetch_enabled(host_id) do
              {:ok, %{revision: current_rev}} ->
                state =
                  if current_rev != queued_rev do
                    pruned = Reducer.remove_host(state.reducer, host_id)
                    maybe_broadcast(state.reducer, pruned)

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
                    enqueue_or_attach_poll(acc, host_id, current_rev, backend, w)
                  end)
                else
                  start_poll_worker(state, host_id, current_rev, backend, waiters)
                end

              {:error, reason} ->
                pruned = Reducer.remove_host(state.reducer, host_id)
                maybe_broadcast(state.reducer, pruned)
                reply_waiters(waiters, {:error, reason})

                %{
                  state
                  | reducer: pruned,
                    poll_cursors: Map.delete(state.poll_cursors, host_id)
                }
            end

          drain_queue(state)

        {:empty, _} ->
          state
      end
    else
      state
    end
  end

  defp start_poll_worker(state, host_id, revision, backend, waiters) do
    service_pid = self()
    timeout_ms = state.host_timeout_ms
    max_sessions = state.max_sessions_per_host
    max_blocks = state.max_blocks_per_session
    max_total_blocks = state.max_blocks_per_poll
    cursor = Map.get(state.poll_cursors, host_id, %{session_offset: 0, block_offsets: %{}})

    pid =
      spawn_link(fn ->
        result =
          case HostRegistry.connection_opts(host_id) do
            {:ok, client_opts, ^revision} ->
              bounded_opts =
                client_opts
                |> Keyword.put_new(:timeout, min(timeout_ms, 2_000))
                |> Keyword.put_new(:connect_timeout, min(timeout_ms, 2_000))

              poll_host(
                backend,
                bounded_opts,
                timeout_ms,
                max_sessions,
                max_blocks,
                max_total_blocks,
                cursor
              )

            {:ok, _opts, _other_rev} ->
              {:error, :host_reconfigured}

            {:error, reason} ->
              {:error, reason}
          end

        send(service_pid, {:poll_result, host_id, self(), result})
      end)

    mon = Process.monitor(pid)
    timer = Process.send_after(self(), {:poll_timeout, host_id, pid}, timeout_ms)

    job = %{pid: pid, mon: mon, timer: timer, waiters: waiters, revision: revision}
    %{state | in_flight: Map.put(state.in_flight, host_id, job)}
  end

  defp apply_fenced_poll_result(state, host_id, job_revision, result) do
    case HostRegistry.fetch_enabled(host_id) do
      {:ok, %{revision: ^job_revision}} ->
        case result do
          {:ok, records, complete?, next_cursor} ->
            {:ok, Reducer.reconcile_host_poll(state.reducer, host_id, records, complete?),
             Map.put(state.poll_cursors, host_id, next_cursor)}

          {:error, :host_reconfigured} ->
            {{:error, :host_reconfigured}, Reducer.remove_host(state.reducer, host_id),
             Map.delete(state.poll_cursors, host_id)}

          {:error, reason} ->
            {{:error, reason}, Reducer.mark_host_stale(state.reducer, host_id),
             state.poll_cursors}
        end

      {:ok, _reconfigured} ->
        {{:error, :host_reconfigured}, Reducer.remove_host(state.reducer, host_id),
         Map.delete(state.poll_cursors, host_id)}

      {:error, reason} ->
        {{:error, reason}, Reducer.remove_host(state.reducer, host_id),
         Map.delete(state.poll_cursors, host_id)}
    end
  end

  defp reply_waiters(waiters, reply) do
    Enum.each(waiters, fn from -> GenServer.reply(from, reply) end)
  end

  # --- Worker-Side Polling (Runs Outside GenServer) ---

  defp poll_host(
         backend,
         client_opts,
         timeout_ms,
         max_sessions,
         max_blocks,
         max_total_blocks,
         cursor
       ) do
    soft_deadline = System.monotonic_time(:millisecond) + max(div(timeout_ms * 4, 5), 1)

    case backend.start_client(client_opts) do
      {:ok, client} ->
        try do
          with :ok <- backend.await_ready(client, timeout: timeout_ms),
               {:ok, raw_sessions} <- backend.list_sessions(client) do
            session_offset = Map.get(cursor, :session_offset, 0)
            block_offsets = Map.get(cursor, :block_offsets, %{})

            {sessions, truncated_sessions?} =
              take_fair_slice(raw_sessions, session_offset, max_sessions)

            live_session_ids =
              raw_sessions
              |> Enum.map(&(Map.get(&1, "session_id") || Map.get(&1, :id)))
              |> Enum.filter(&is_binary/1)
              |> MapSet.new()

            pruned_block_offsets =
              Map.filter(block_offsets, fn {sid, _} -> MapSet.member?(live_session_ids, sid) end)

            {records, complete?, next_block_offsets, _budget, visited} =
              Enum.reduce_while(
                sessions,
                {[], not truncated_sessions?, pruned_block_offsets, max_total_blocks, 0},
                fn s, {rec_acc, comp_acc, b_offs, budget, visited} ->
                  if budget <= 0 or System.monotonic_time(:millisecond) >= soft_deadline do
                    {:halt, {rec_acc, false, b_offs, budget, visited}}
                  else
                    sid = Map.get(s, "session_id") || Map.get(s, :id)

                    {status, next_records, next_complete?, next_b_offs, next_budget} =
                      poll_session(
                        backend,
                        client,
                        sid,
                        min(max_blocks, budget),
                        soft_deadline,
                        rec_acc,
                        comp_acc,
                        b_offs,
                        budget
                      )

                    # A session whose panes were all cut off by the deadline goes first
                    # next time, unless it already went first (never pin the cursor).
                    if status == :starved and visited > 0 do
                      {:halt, {next_records, false, next_b_offs, next_budget, visited}}
                    else
                      {:cont,
                       {next_records, next_complete?, next_b_offs, next_budget, visited + 1}}
                    end
                  end
                end
              )

            next_cursor = %{
              session_offset: advance_offset(raw_sessions, session_offset, visited),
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

  defp poll_session(
         backend,
         client,
         sid,
         max_blocks,
         soft_deadline,
         records,
         complete?,
         block_offsets,
         budget
       )
       when is_binary(sid) do
    case backend.session_blocks(client, sid) do
      {:ok, blocks} when is_list(blocks) ->
        terminal_blocks =
          Enum.filter(blocks, fn b ->
            case Map.get(b, "creator_name") || Map.get(b, :creator_name) do
              nil -> true
              "com.superlogical.terminal" -> true
              _ -> false
            end
          end)

        offset = Map.get(block_offsets, sid, 0)

        {sliced_blocks, truncated_blocks?} = take_fair_slice(terminal_blocks, offset, max_blocks)

        {next_records, next_complete?, polled} =
          Enum.reduce_while(
            sliced_blocks,
            {records, complete? and not truncated_blocks?, 0},
            fn b, {rec_acc, comp_acc, polled} ->
              if System.monotonic_time(:millisecond) >= soft_deadline do
                {:halt, {rec_acc, false, polled}}
              else
                bid = Map.get(b, "block_id") || Map.get(b, :id)
                {r, c} = poll_block(backend, client, sid, bid, rec_acc, comp_acc)
                {:cont, {r, c, polled + 1}}
              end
            end
          )

        next_block_offsets =
          if polled < length(terminal_blocks),
            do: Map.put(block_offsets, sid, advance_offset(terminal_blocks, offset, polled)),
            else: Map.delete(block_offsets, sid)

        status = if polled == 0 and sliced_blocks != [], do: :starved, else: :polled

        {status, next_records, next_complete?, next_block_offsets, budget - polled}

      _ ->
        {:polled, records, false, block_offsets, budget}
    end
  end

  defp poll_session(_, _, _, _, _, records, complete?, block_offsets, budget),
    do: {:polled, records, complete?, block_offsets, budget}

  # Rotates `list` to start at `offset` and takes up to `limit` items. The rotation
  # applies even when everything fits, since the pane budget or the soft deadline can
  # still end a poll early. Callers advance the cursor by what they actually polled.
  defp take_fair_slice([], _offset, _limit), do: {[], false}

  defp take_fair_slice(list, offset, limit)
       when is_list(list) and is_integer(limit) and limit > 0 do
    total = length(list)
    {head_part, tail_part} = Enum.split(list, rem(max(offset, 0), total))
    {Enum.take(tail_part ++ head_part, limit), total > limit}
  end

  defp take_fair_slice(list, _offset, _limit) when is_list(list), do: {list, false}

  defp advance_offset([], _offset, _count), do: 0
  defp advance_offset(list, offset, count), do: rem(max(offset, 0) + count, length(list))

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

  defp maybe_broadcast(prev, prev), do: :ok
  defp maybe_broadcast(_prev, next), do: broadcast(next)

  defp broadcast(reducer) do
    Phoenix.PubSub.broadcast(RexWeb.PubSub, @topic, {:global_activity_update, reducer})
  end
end
