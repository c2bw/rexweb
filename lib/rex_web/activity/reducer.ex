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
    key = {host_id, session_id, block_id, program_key}
    raw_state = Map.get(record, :state) || Map.get(record, "state") || "unknown"
    summary = Map.get(record, :summary) || Map.get(record, "summary")
    seq = Map.get(record, :seq) || Map.get(record, "seq") || 0
    prev = Map.get(state.entries, key)

    if not is_nil(prev) and is_integer(seq) and is_integer(prev.seq) and seq < prev.seq do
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
        reported_at: Map.get(record, :updated_at) || Map.get(record, "updated_at"),
        updated_at: System.system_time(:second)
      }

      entries =
        state.entries
        |> Map.put(key, entry)
        |> enforce_bound()

      %{state | entries: entries, stale_hosts: MapSet.delete(state.stale_hosts, host_id)}
    end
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

    %{
      state
      | entries: entries,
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
        {put_record(red_acc, host_id, sid, bid, prog_key, rec), MapSet.put(keys_acc, k)}
      end)

    if complete? do
      entries =
        updated.entries
        |> Enum.filter(fn {k, entry} ->
          entry.host_id != host_id or MapSet.member?(live_keys, k)
        end)
        |> Map.new()

      %{
        updated
        | entries: entries,
          stale_hosts: MapSet.delete(updated.stale_hosts, host_id),
          complete_polls:
            Map.put(updated.complete_polls, host_id, System.unique_integer([:positive]))
      }
    else
      entries =
        Map.new(updated.entries, fn {k, entry} ->
          if entry.host_id == host_id and not MapSet.member?(live_keys, k) do
            {k, %{entry | stale?: true}}
          else
            {k, entry}
          end
        end)

      %{updated | entries: entries, stale_hosts: MapSet.put(updated.stale_hosts, host_id)}
    end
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
      if MapSet.member?(state.muted_keys, key),
        do: MapSet.delete(state.muted_keys, key),
        else: MapSet.put(state.muted_keys, key)

    %{state | muted_keys: muted}
  end

  @spec counts(t()) :: %{
          working: non_neg_integer(),
          attention: non_neg_integer(),
          finished: non_neg_integer()
        }
  def counts(%__MODULE__{entries: entries}) do
    Enum.reduce(entries, %{working: 0, attention: 0, finished: 0}, fn {_k, e}, acc ->
      cond do
        e.stale? -> acc
        e.group == :working -> %{acc | working: acc.working + 1}
        e.group == :attention -> %{acc | attention: acc.attention + 1}
        e.group == :finished -> %{acc | finished: acc.finished + 1}
        true -> acc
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
    |> Enum.filter(fn e ->
      (is_nil(host_filter) or e.host_id == host_filter) and
        (is_nil(group_filter) or e.group == group_filter)
    end)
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

  defp classify_group("working"), do: :working
  defp classify_group(s) when s in ["blocked", "error"], do: :attention
  defp classify_group("done"), do: :finished
  defp classify_group(_), do: :other

  defp enforce_bound(entries) when map_size(entries) <= @max_entries, do: entries

  defp enforce_bound(entries) do
    entries
    |> Enum.sort_by(fn {_k, v} -> -v.updated_at end)
    |> Enum.take(@max_entries)
    |> Map.new()
  end
end
