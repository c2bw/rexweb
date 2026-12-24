defmodule RexWeb.Activity.Reducer do
  @moduledoc """
  Pure global program-status reducer and attention-management index (M17).

  Invariants:
  - Consumes only real `RexEx.ProgramStatus` records; never infers progress
    percentages or scrapes terminal text.
  - Bounds retained entries (`@max_entries = 200`), tracks read/mute state,
    and explicitly marks entries stale on event gaps or disconnects.
  - Notification summaries are redacted metadata only, never raw terminal output.
  """

  @max_entries 200
  @max_muted_keys 500

  defstruct entries: %{}, muted_keys: MapSet.new(), stale_hosts: MapSet.new(), complete_polls: %{}

  @type key :: {String.t(), String.t(), String.t(), String.t()}

  @type t :: %__MODULE__{
          entries: %{key() => map()},
          muted_keys: MapSet.t(key()),
          stale_hosts: MapSet.t(String.t()),
          complete_polls: %{String.t() => integer()}
        }

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @spec put_record(t(), String.t(), String.t(), String.t(), String.t(), map()) :: t()
  def put_record(%__MODULE__{} = state, host_id, session_id, block_id, program_key, record)
      when is_binary(host_id) and is_binary(session_id) and is_binary(block_id) and
             is_binary(program_key) and is_map(record) do
    do_put_record(state, host_id, session_id, block_id, program_key, record, true)
  end

  defp do_put_record(state, host_id, session_id, block_id, program_key, record, enforce?) do
    key = {host_id, session_id, block_id, program_key}
    raw_state = Map.get(record, :state) || Map.get(record, "state") || "unknown"
    summary = extract_summary(record)
    seq = Map.get(record, :seq) || Map.get(record, "seq")
    reported_at = Map.get(record, :updated_at) || Map.get(record, "updated_at")
    prev = Map.get(state.entries, key)

    if older_record?(prev, seq, reported_at) do
      state
    else
      entry = %{
        key: key,
        host_id: host_id,
        session_id: session_id,
        block_id: block_id,
        program_key: program_key,
        state: to_string(raw_state),
        group: classify_group(to_string(raw_state)),
        summary: if(is_binary(summary), do: String.slice(summary, 0, 120), else: nil),
        seq: seq,
        stale?: false,
        read?: if(prev && prev.state == to_string(raw_state), do: prev.read?, else: false),
        reported_at: reported_at,
        updated_at: System.system_time(:second),
        updated_mono: System.unique_integer([:monotonic])
      }

      entries = Map.put(state.entries, key, entry)
      entries = if enforce?, do: enforce_bound(entries), else: entries

      %{state | entries: entries, stale_hosts: MapSet.delete(state.stale_hosts, host_id)}
    end
  end

  defp extract_summary(record) do
    Enum.find_value(
      [:summary, "summary", :msg, "msg", :title, "title", :app, "app"],
      fn field ->
        case Map.get(record, field) do
          val when is_binary(val) and byte_size(val) > 0 -> val
          _ -> nil
        end
      end
    )
  end

  defp older_record?(nil, _seq, _reported_at), do: false

  defp older_record?(prev, seq, _reported_at)
       when is_integer(seq) and is_integer(prev.seq) do
    seq < prev.seq
  end

  defp older_record?(prev, _seq, reported_at) do
    RexWeb.ProgramStatus.older?(
      %{updated_at: reported_at},
      %{updated_at: prev.reported_at}
    )
  end

  @spec mark_host_stale(t(), String.t()) :: t()
  def mark_host_stale(%__MODULE__{} = state, host_id) when is_binary(host_id) do
    entries =
      Map.new(state.entries, fn {k, entry} ->
        if entry.host_id == host_id, do: {k, %{entry | stale?: true}}, else: {k, entry}
      end)

    %{state | entries: entries, stale_hosts: MapSet.put(state.stale_hosts, host_id)}
  end

  @spec remove_host(t(), String.t()) :: t()
  def remove_host(%__MODULE__{} = state, host_id) when is_binary(host_id) do
    entries =
      state.entries
      |> Enum.reject(fn {_k, entry} -> entry.host_id == host_id end)
      |> Map.new()

    muted_keys =
      state.muted_keys
      |> Enum.reject(fn {h, _s, _b, _p} -> h == host_id end)
      |> MapSet.new()

    %{
      state
      | entries: entries,
        muted_keys: muted_keys,
        stale_hosts: MapSet.delete(state.stale_hosts, host_id),
        complete_polls: Map.delete(state.complete_polls, host_id)
    }
  end

  @doc """
  Reconciles a host poll result against existing entries for `host_id`.

  - Refreshes all polled `{session_id, block_id, program_key, record}` tuples.
  - When `complete?` is `true` (authoritative full host poll), prunes any
    entries on `host_id` absent from the poll and clears the host stale flag.
  - When `complete?` is `false` (partial error or polling cap exceeded),
    preserves unverified entries on `host_id` without deleting them AND marks
    those unverified entries `stale?: true` so stale activity is not counted as
    fresh.
  """
  @spec reconcile_host_poll(
          t(),
          String.t(),
          [{String.t(), String.t(), String.t(), map()}],
          boolean()
        ) :: t()
  def reconcile_host_poll(%__MODULE__{} = state, host_id, polled_records, complete?)
      when is_binary(host_id) and is_list(polled_records) and is_boolean(complete?) do
    {updated, live_keys} =
      Enum.reduce(polled_records, {state, MapSet.new()}, fn {sid, bid, prog_key, rec},
                                                            {red_acc, keys_acc} ->
        k = {host_id, sid, bid, prog_key}

        {do_put_record(red_acc, host_id, sid, bid, prog_key, rec, false), MapSet.put(keys_acc, k)}
      end)

    if complete? do
      entries =
        updated.entries
        |> Enum.filter(fn {k, entry} ->
          entry.host_id != host_id or MapSet.member?(live_keys, k)
        end)
        |> Map.new()
        |> enforce_bound()

      %{
        updated
        | entries: entries,
          stale_hosts: MapSet.delete(updated.stale_hosts, host_id),
          complete_polls:
            Map.put(updated.complete_polls, host_id, System.unique_integer([:positive]))
      }
    else
      entries =
        updated.entries
        |> Map.new(fn {k, entry} ->
          if entry.host_id == host_id and not MapSet.member?(live_keys, k) do
            {k, %{entry | stale?: true}}
          else
            {k, entry}
          end
        end)
        |> enforce_bound()

      %{updated | entries: entries, stale_hosts: MapSet.put(updated.stale_hosts, host_id)}
    end
  end

  @doc """
  Reconciles authoritative live status records for a single `{host_id, session_id}`.

  - Refreshes all current `{block_id, program_key, record}` tuples in that session.
  - Prunes entries for `{host_id, session_id}` absent from `session_records` (such as
    removed status records or closed blocks).
  - Prunes entries on `host_id` with any `block_id` now owned by `session_id` under a
    different session (preventing double-counting after a window transfer).
  - Preserves `stale_hosts` and `complete_polls` untouched since only one session was synced.
  """
  @spec reconcile_session(
          t(),
          String.t(),
          String.t(),
          [{String.t(), String.t(), map()}]
        ) :: t()
  def reconcile_session(%__MODULE__{} = state, host_id, session_id, session_records)
      when is_binary(host_id) and is_binary(session_id) and is_list(session_records) do
    {updated, live_keys, live_blocks} =
      Enum.reduce(session_records, {state, MapSet.new(), MapSet.new()}, fn {bid, prog_key, rec},
                                                                           {red_acc, keys_acc,
                                                                            blocks_acc} ->
        k = {host_id, session_id, bid, prog_key}

        {do_put_record(red_acc, host_id, session_id, bid, prog_key, rec, false),
         MapSet.put(keys_acc, k), MapSet.put(blocks_acc, bid)}
      end)

    entries =
      updated.entries
      |> Enum.filter(fn {k, entry} ->
        cond do
          entry.host_id != host_id -> true
          entry.session_id == session_id -> MapSet.member?(live_keys, k)
          MapSet.member?(live_blocks, entry.block_id) -> false
          true -> true
        end
      end)
      |> Map.new()
      |> enforce_bound()

    %{updated | entries: entries, stale_hosts: state.stale_hosts}
  end

  @spec mark_read(t(), key()) :: t()
  def mark_read(%__MODULE__{} = state, key) do
    case Map.get(state.entries, key) do
      nil -> state
      entry -> %{state | entries: Map.put(state.entries, key, %{entry | read?: true})}
    end
  end

  @spec toggle_mute(t(), key()) :: t()
  def toggle_mute(%__MODULE__{} = state, key) do
    muted =
      if MapSet.member?(state.muted_keys, key) do
        MapSet.delete(state.muted_keys, key)
      else
        next = MapSet.put(state.muted_keys, key)

        if MapSet.size(next) > @max_muted_keys do
          next
          |> Enum.filter(&(&1 == key or Map.has_key?(state.entries, &1)))
          |> Enum.take(@max_muted_keys)
          |> MapSet.new()
        else
          next
        end
      end

    %{state | muted_keys: muted}
  end

  @spec counts(t(), keyword()) :: %{
          working: non_neg_integer(),
          attention: non_neg_integer(),
          finished: non_neg_integer()
        }
  def counts(%__MODULE__{entries: entries}, opts \\ []) do
    excluded_session = Keyword.get(opts, :exclude_session)

    entries
    |> Map.values()
    |> Enum.reject(fn e -> e.stale? or excluded_session?(e, excluded_session) end)
    |> Enum.group_by(fn e -> {e.host_id, e.session_id, e.block_id} end)
    |> Enum.reduce(%{working: 0, attention: 0, finished: 0}, fn {_pane, pane_entries}, acc ->
      case latest_pane_entry(pane_entries) do
        %{group: :working} -> %{acc | working: acc.working + 1}
        %{group: :attention} -> %{acc | attention: acc.attention + 1}
        %{group: :finished} -> %{acc | finished: acc.finished + 1}
        _ -> acc
      end
    end)
  end

  @doc """
  Computes the highest-priority non-stale program status per session on `host_id`,
  first resolving each pane's latest status and then aggregating across panes.
  """
  @spec session_statuses(t(), String.t()) :: %{String.t() => atom()}
  def session_statuses(%__MODULE__{entries: entries}, host_id) when is_binary(host_id) do
    entries
    |> Map.values()
    |> Enum.filter(fn e -> not e.stale? and e.host_id == host_id end)
    |> Enum.group_by(fn e -> {e.session_id, e.block_id} end)
    |> Enum.reduce(%{}, fn {{session_id, _block_id}, pane_entries}, acc ->
      reports =
        for e <- pane_entries,
            state = RexWeb.ProgramStatus.from_string(e.state),
            not is_nil(state),
            do: {state, e.reported_at}

      case RexWeb.ProgramStatus.latest(reports) do
        nil -> acc
        state -> Map.update(acc, session_id, [state], &[state | &1])
      end
    end)
    |> Map.new(fn {session_id, states} ->
      {session_id, RexWeb.ProgramStatus.highest(states)}
    end)
  end

  def session_statuses(_, _), do: %{}

  @spec list(t(), keyword()) :: [map()]
  def list(%__MODULE__{entries: entries, muted_keys: muted}, opts \\ []) do
    host_filter = Keyword.get(opts, :host_id)
    group_filter = Keyword.get(opts, :group)

    entries
    |> Map.values()
    |> Enum.filter(fn e -> is_nil(host_filter) or e.host_id == host_filter end)
    |> Enum.group_by(fn e -> {e.host_id, e.session_id, e.block_id} end)
    |> Enum.flat_map(fn {_pane, pane_entries} ->
      case latest_pane_entry(pane_entries) do
        nil -> []
        entry -> [entry]
      end
    end)
    |> Enum.filter(fn e -> is_nil(group_filter) or e.group == group_filter end)
    |> Enum.map(&Map.put(&1, :muted?, MapSet.member?(muted, &1.key)))
    |> Enum.sort_by(&{-&1.updated_at, &1.host_id, &1.session_id, &1.block_id})
  end

  @doc """
  Builds a safe, redacted foreground notification payload for attention states.
  Never includes terminal output or arbitrary file paths.
  """
  @spec redacted_notification(map()) :: %{title: String.t(), body: String.t()}
  def redacted_notification(%{host_id: host, session_id: sid, state: st}) do
    %{
      title: "RexWeb Activity (#{host})",
      body: "Program status changed to #{st} in session #{sid}"
    }
  end

  @type pane_key :: {String.t(), String.t()}
  @type sound_transition :: %{
          cue: String.t(),
          to_state: String.t(),
          host_id: String.t(),
          session_id: String.t(),
          block_id: String.t()
        }

  @doc """
  Returns the current non-stale status group for each tracked pane (`{host_id, block_id}`).
  Used as a baseline for detecting `working -> done` and `working -> blocked/error` transitions.
  """
  @spec pane_groups(t()) :: %{pane_key() => atom()}
  def pane_groups(%__MODULE__{entries: entries}) do
    entries
    |> Map.values()
    |> Enum.reject(& &1.stale?)
    |> Enum.group_by(fn e -> {e.host_id, e.block_id} end)
    |> Enum.reduce(%{}, fn {pane_key, pane_entries}, acc ->
      case latest_pane_entry(pane_entries) do
        %{group: group} -> Map.put(acc, pane_key, group)
        _ -> acc
      end
    end)
  end

  @doc """
  Removes all sound-tracking baselines for `host_id` (e.g. on disconnect/stale),
  preventing false transition chimes when the host reconnects.
  """
  @spec clear_host_sound_states(%{pane_key() => atom()}, String.t() | nil) ::
          %{pane_key() => atom()}
  def clear_host_sound_states(prev_groups, host_id)
      when is_map(prev_groups) and is_binary(host_id) do
    Map.reject(prev_groups, fn {{h, _bid}, _group} -> h == host_id end)
  end

  def clear_host_sound_states(prev_groups, _host_id) when is_map(prev_groups), do: prev_groups

  @doc """
  Diffs a previous pane-group baseline against an updated `Reducer` snapshot,
  emitting redacted sound transitions when a fresh, unmuted pane moves from
  `:working` to `:finished` (`"done"`) or `:attention` (`"attention"`, covering
  `blocked` and `error`).
  """
  @spec diff_sound_transitions(%{pane_key() => atom()}, t(), keyword()) ::
          {%{pane_key() => atom()}, [sound_transition()]}
  def diff_sound_transitions(prev_groups, %__MODULE__{} = next_reducer, opts \\ [])
      when is_map(prev_groups) do
    preserve_panes = Keyword.get(opts, :preserve_panes, MapSet.new())

    {next_groups, transitions} =
      next_reducer.entries
      |> Map.values()
      |> Enum.group_by(fn e -> {e.host_id, e.block_id} end)
      |> Enum.reduce({%{}, []}, fn {pane_key, pane_entries}, {groups_acc, trans_acc} ->
        case latest_pane_entry(pane_entries) do
          %{stale?: false} = entry ->
            prev_group = Map.get(prev_groups, pane_key)
            muted? = MapSet.member?(next_reducer.muted_keys, entry.key)

            trans_acc =
              if prev_group == :working and entry.group in [:finished, :attention] and not muted? do
                [
                  %{
                    cue: sound_cue(entry.group),
                    to_state: entry.state,
                    host_id: entry.host_id,
                    session_id: entry.session_id,
                    block_id: entry.block_id
                  }
                  | trans_acc
                ]
              else
                trans_acc
              end

            {Map.put(groups_acc, pane_key, entry.group), trans_acc}

          _ ->
            {groups_acc, trans_acc}
        end
      end)

    next_groups =
      Enum.reduce(prev_groups, next_groups, fn {{h, _b} = pane_key, group}, acc ->
        if not Map.has_key?(acc, pane_key) and
             MapSet.member?(preserve_panes, pane_key) and
             not MapSet.member?(next_reducer.stale_hosts, h) do
          Map.put(acc, pane_key, group)
        else
          acc
        end
      end)

    {next_groups, Enum.reverse(transitions)}
  end

  @doc """
  Diffs live active-session pane statuses (`%{block_id => atom()}`) against the
  pane-group baseline so real-time transitions emit immediately and are never
  duplicated when the matching global activity broadcast arrives.
  """
  @spec diff_session_sound_transitions(
          %{pane_key() => atom()},
          String.t() | nil,
          String.t() | nil,
          map(),
          keyword()
        ) :: {%{pane_key() => atom()}, [sound_transition()]}
  def diff_session_sound_transitions(prev_groups, host_id, session_id, pane_statuses, opts \\ [])

  def diff_session_sound_transitions(prev_groups, host_id, session_id, pane_statuses, opts)
      when is_map(prev_groups) and is_binary(host_id) and is_binary(session_id) and
             is_map(pane_statuses) do
    emit? = Keyword.get(opts, :emit?, true)
    muted_keys = Keyword.get(opts, :muted_keys, MapSet.new())
    view_block_ids = Keyword.get(opts, :view_block_ids, Map.keys(pane_statuses))

    muted_blocks =
      muted_keys
      |> Enum.reduce(MapSet.new(), fn
        {^host_id, ^session_id, bid, _prog_key}, acc -> MapSet.put(acc, bid)
        _, acc -> acc
      end)

    base_groups =
      Enum.reduce(view_block_ids, prev_groups, fn bid, acc ->
        if Map.has_key?(pane_statuses, bid), do: acc, else: Map.delete(acc, {host_id, bid})
      end)

    {next_groups, transitions} =
      Enum.reduce(pane_statuses, {base_groups, []}, fn {bid, status}, {groups_acc, trans_acc} ->
        state_str = to_string(status)
        next_group = classify_group(state_str)
        pane_key = {host_id, bid}
        prev_group = Map.get(prev_groups, pane_key)

        trans_acc =
          if emit? and prev_group == :working and next_group in [:finished, :attention] and
               not MapSet.member?(muted_blocks, bid) do
            [
              %{
                cue: sound_cue(next_group),
                to_state: state_str,
                host_id: host_id,
                session_id: session_id,
                block_id: bid
              }
              | trans_acc
            ]
          else
            trans_acc
          end

        {Map.put(groups_acc, pane_key, next_group), trans_acc}
      end)

    {next_groups, Enum.reverse(transitions)}
  end

  def diff_session_sound_transitions(prev_groups, _host_id, _session_id, _statuses, _opts)
      when is_map(prev_groups),
      do: {prev_groups, []}

  defp sound_cue(:finished), do: "done"
  defp sound_cue(:attention), do: "attention"

  defp classify_group(s) when s in ["working", "running", "busy"], do: :working

  defp classify_group(s) when s in ["blocked", "error", "waiting", "needs_input", "failed"],
    do: :attention

  defp classify_group(s) when s in ["done", "finished", "completed"], do: :finished
  defp classify_group(_), do: :other

  defp excluded_session?(entry, {host_id, session_id}),
    do: entry.host_id == host_id and entry.session_id == session_id

  defp excluded_session?(_entry, _), do: false

  defp latest_pane_entry(pane_entries) do
    candidates =
      case Enum.reject(pane_entries, & &1.stale?) do
        [] -> pane_entries
        fresh -> fresh
      end

    Enum.max_by(
      candidates,
      fn e ->
        {
          reported_timestamp(e.reported_at),
          state_priority(e.state, e.group),
          e.updated_at,
          Map.get(e, :updated_mono, 0)
        }
      end,
      fn -> nil end
    )
  end

  defp state_priority("error", _), do: 5
  defp state_priority("failed", _), do: 5
  defp state_priority(_, :attention), do: 4
  defp state_priority(_, :working), do: 3
  defp state_priority(_, :finished), do: 2
  defp state_priority("idle", _), do: 1
  defp state_priority(_, _), do: 0

  defp reported_timestamp(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, time, _} -> DateTime.to_unix(time, :microsecond)
      _ -> 0
    end
  end

  defp reported_timestamp(_), do: 0

  defp enforce_bound(entries) when map_size(entries) <= @max_entries, do: entries

  defp enforce_bound(entries) do
    entries
    |> Enum.sort_by(fn {_k, v} ->
      {if(v.stale?, do: 1, else: 0), -v.updated_at, -Map.get(v, :updated_mono, 0)}
    end)
    |> Enum.take(@max_entries)
    |> Map.new()
  end
end
