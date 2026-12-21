defmodule RexWeb.TerminalStreamParser do
  @moduledoc """
  Incremental, bounded-memory parser for the Rex 1.0.1 (revision 31) terminal
  data stream (`rex.data.terminal.v1`).

  A fresh stream begins with a self-delimiting Ghostty binary snapshot
  (`GHOSTSNP` v1), terminated by a `FINISH` record (type `6`). Immediately
  after the `FINISH` record, live terminal bytes follow, interleaved with
  nonce-authenticated Rex APC control sequences of the form:

      ESC _ rex1;<decimal_nonce>;<json> ESC \\

  This parser:
  - Deterministically locates the exact snapshot end via `GHOSTSNP` v1 record
    framing (never by scanning for APC text inside binary snapshot bytes).
  - Enforces bounded snapshot and APC buffers (rejecting oversize snapshots
    explicitly rather than truncating).
  - Handles arbitrary chunk boundaries (including 1-byte fragmentation).
  - Preserves exact 64-bit unsigned decimal nonces as strings.
  - Ignores spoofed APC messages whose nonce does not match `channel_nonce`.
  - Preserves ordinary terminal output (including non-Rex APC/OSC/CSI sequences
    and split UTF-8 byte sequences) byte-for-byte.
  """

  @ghostsnp_magic "GHOSTSNP"
  @ghostsnp_version 1
  @ghostsnp_record_finish 6
  @ghostsnp_header_bytes 10
  @ghostsnp_record_header_bytes 10

  @rex_apc_prefix <<0x1B, ?_, "rex1;">>
  @st <<0x1B, ?\\>>
  @max_apc_bytes 64 * 1024
  @max_spoofed_apc_bytes 4 * 1024
  @max_nonce 18_446_744_073_709_551_615

  defstruct [
    :channel_nonce_str,
    :max_snapshot_bytes,
    phase: :snapshot_header,
    buffer: <<>>,
    snapshot_iodata: [],
    snapshot_bytes: 0,
    pending_record_type: nil,
    pending_record_remaining: 0
  ]

  @type event ::
          {:snapshot_complete, binary()}
          | {:output, binary()}
          | {:metadata, map()}

  @type t :: %__MODULE__{}

  @doc """
  Creates a new parser for a stream starting at `:beginning` (expects `GHOSTSNP`
  v1 snapshot followed by live stream) or `:live` (live stream only).
  """
  def new(channel_nonce, opts \\ []) do
    nonce_str = normalize_nonce(channel_nonce)
    max_snap = Keyword.get(opts, :max_snapshot_bytes, 8 * 1024 * 1024)
    starts_at = Keyword.get(opts, :starts_at, :beginning)

    phase = if starts_at == :live, do: :live, else: :snapshot_header

    %__MODULE__{
      channel_nonce_str: nonce_str,
      max_snapshot_bytes: max_snap,
      phase: phase
    }
  end

  @doc """
  Feeds a raw binary chunk into the parser.
  Returns `{:ok, events, new_state}` or `{:error, reason}`.
  """
  def feed(%__MODULE__{} = state, <<>>), do: {:ok, [], state}

  def feed(%__MODULE__{} = state, chunk) when is_binary(chunk) do
    data =
      if state.buffer == <<>> do
        chunk
      else
        state.buffer <> chunk
      end

    case parse_loop(%{state | buffer: <<>>}, data, []) do
      {:ok, events, new_state} -> {:ok, coalesce_outputs(events), new_state}
      {:error, _} = err -> err
    end
  end

  defp coalesce_outputs(events) do
    {output, events} =
      Enum.reduce(events, {[], []}, fn
        {:output, bytes}, {output, events} -> {[bytes | output], events}
        event, {output, events} -> {[], [event | emit_output(output, events)]}
      end)

    Enum.reverse(emit_output(output, events))
  end

  defp emit_output([], events), do: events

  defp emit_output(output, events),
    do: [{:output, IO.iodata_to_binary(Enum.reverse(output))} | events]

  # --- Snapshot Header Phase ---

  defp parse_loop(%__MODULE__{phase: :snapshot_header} = state, data, events) do
    if byte_size(data) < @ghostsnp_header_bytes do
      {:ok, Enum.reverse(events), %{state | buffer: data}}
    else
      case data do
        <<@ghostsnp_magic, @ghostsnp_version::little-unsigned-16, rest::binary>> ->
          header = binary_part(data, 0, @ghostsnp_header_bytes)

          if @ghostsnp_header_bytes > state.max_snapshot_bytes do
            {:error, :snapshot_too_large}
          else
            next_state = %{
              state
              | phase: :snapshot_record_header,
                snapshot_iodata: [header],
                snapshot_bytes: @ghostsnp_header_bytes
            }

            parse_loop(next_state, rest, events)
          end

        <<@ghostsnp_magic, other_ver::little-unsigned-16, _rest::binary>> ->
          {:error, {:unsupported_snapshot_version, other_ver}}

        _ ->
          {:error, :invalid_snapshot_magic}
      end
    end
  end

  # --- Snapshot Record Header Phase ---

  defp parse_loop(%__MODULE__{phase: :snapshot_record_header} = state, data, events) do
    if byte_size(data) < @ghostsnp_record_header_bytes do
      {:ok, Enum.reverse(events), %{state | buffer: data}}
    else
      <<rec_type::little-unsigned-16, rec_len::little-unsigned-32, _crc32c::little-unsigned-32,
        rest::binary>> = data

      total_needed = state.snapshot_bytes + @ghostsnp_record_header_bytes + rec_len

      cond do
        rec_type == @ghostsnp_record_finish and rec_len != 0 ->
          {:error, :invalid_snapshot_finish}

        total_needed > state.max_snapshot_bytes ->
          {:error, :snapshot_too_large}

        true ->
          rec_hdr = binary_part(data, 0, @ghostsnp_record_header_bytes)

          next_state = %{
            state
            | phase: :snapshot_record_payload,
              snapshot_iodata: [rec_hdr | state.snapshot_iodata],
              snapshot_bytes: state.snapshot_bytes + @ghostsnp_record_header_bytes,
              pending_record_type: rec_type,
              pending_record_remaining: rec_len
          }

          parse_loop(next_state, rest, events)
      end
    end
  end

  # --- Snapshot Record Payload Phase ---

  defp parse_loop(%__MODULE__{phase: :snapshot_record_payload} = state, data, events) do
    rem_needed = state.pending_record_remaining

    cond do
      rem_needed == 0 ->
        finish_record(state, data, events)

      byte_size(data) >= rem_needed ->
        <<payload::binary-size(^rem_needed), rest::binary>> = data

        next_state = %{
          state
          | snapshot_iodata: [payload | state.snapshot_iodata],
            snapshot_bytes: state.snapshot_bytes + rem_needed,
            pending_record_remaining: 0
        }

        finish_record(next_state, rest, events)

      true ->
        next_state = %{
          state
          | snapshot_iodata: [data | state.snapshot_iodata],
            snapshot_bytes: state.snapshot_bytes + byte_size(data),
            pending_record_remaining: rem_needed - byte_size(data)
        }

        {:ok, Enum.reverse(events), next_state}
    end
  end

  # --- Live Stream Phase ---

  defp parse_loop(%__MODULE__{phase: :live} = state, <<>>, events) do
    {:ok, Enum.reverse(events), state}
  end

  defp parse_loop(%__MODULE__{phase: :live} = state, data, events) do
    case :binary.match(data, <<0x1B>>) do
      :nomatch ->
        {:ok, Enum.reverse([{:output, data} | events]), state}

      {0, 1} ->
        parse_escape_at_start(state, data, events)

      {pos, 1} ->
        <<prefix::binary-size(^pos), rest::binary>> = data
        parse_escape_at_start(state, rest, [{:output, prefix} | events])
    end
  end

  defp finish_record(state, rest, events) do
    if state.pending_record_type == @ghostsnp_record_finish do
      snapshot_bin =
        state.snapshot_iodata
        |> Enum.reverse()
        |> IO.iodata_to_binary()

      next_state = %{
        state
        | phase: :live,
          snapshot_iodata: [],
          snapshot_bytes: 0,
          pending_record_type: nil,
          pending_record_remaining: 0
      }

      parse_loop(next_state, rest, [{:snapshot_complete, snapshot_bin} | events])
    else
      next_state = %{
        state
        | phase: :snapshot_record_header,
          pending_record_type: nil,
          pending_record_remaining: 0
      }

      parse_loop(next_state, rest, events)
    end
  end

  # Handles data starting with 0x1B in :live phase.
  defp parse_escape_at_start(state, data, events) do
    prefix_len = byte_size(@rex_apc_prefix)

    cond do
      byte_size(data) < prefix_len ->
        if binary_part(@rex_apc_prefix, 0, byte_size(data)) == data do
          # Could still be the start of `ESC _ rex1;`, hold in buffer
          {:ok, Enum.reverse(events), %{state | buffer: data}}
        else
          # Definitely not a Rex APC; emit the leading 0x1B and continue scanning
          <<esc::binary-size(1), rest::binary>> = data
          parse_loop(state, rest, [{:output, esc} | events])
        end

      binary_part(data, 0, prefix_len) == @rex_apc_prefix ->
        parse_rex_apc(state, data, events)

      true ->
        # Ordinary escape sequence (CSI, OSC, non-Rex APC, etc.)
        <<esc::binary-size(1), rest::binary>> = data
        parse_loop(state, rest, [{:output, esc} | events])
    end
  end

  defp parse_rex_apc(state, data, events) do
    prefix_len = byte_size(@rex_apc_prefix)
    after_prefix = binary_part(data, prefix_len, byte_size(data) - prefix_len)
    auth_prefix = state.channel_nonce_str <> ";"
    authentic? = String.starts_with?(after_prefix, auth_prefix)

    possible_authentic? =
      authentic? or
        (byte_size(after_prefix) < byte_size(auth_prefix) and
           String.starts_with?(auth_prefix, after_prefix))

    case :binary.match(after_prefix, [@st, <<0x1B>>]) do
      {body_len, 2} when prefix_len + body_len + 2 <= @max_apc_bytes ->
        <<body::binary-size(^body_len), _st::binary-size(2), rest::binary>> = after_prefix

        if authentic? or looks_like_spoofed_apc?(body) do
          events = maybe_emit_metadata(state.channel_nonce_str, body, events)
          parse_loop(state, rest, events)
        else
          <<esc::binary-size(1), rest_from_esc::binary>> = data
          parse_loop(state, rest_from_esc, [{:output, esc} | events])
        end

      {pos, 1} when pos + 1 < byte_size(after_prefix) ->
        if authentic? do
          {:error, :invalid_rex_apc}
        else
          <<esc::binary-size(1), rest::binary>> = data
          parse_loop(state, rest, [{:output, esc} | events])
        end

      _ when byte_size(data) > @max_apc_bytes ->
        if authentic? do
          {:error, :apc_too_large}
        else
          <<esc::binary-size(1), rest::binary>> = data
          parse_loop(state, rest, [{:output, esc} | events])
        end

      {_pos, 2} ->
        if authentic? do
          {:error, :apc_too_large}
        else
          <<esc::binary-size(1), rest::binary>> = data
          parse_loop(state, rest, [{:output, esc} | events])
        end

      _ ->
        cond do
          possible_authentic? ->
            {:ok, Enum.reverse(events), %{state | buffer: data}}

          byte_size(data) <= @max_spoofed_apc_bytes and possible_spoofed_apc_prefix?(after_prefix) ->
            {:ok, Enum.reverse(events), %{state | buffer: data}}

          true ->
            <<esc::binary-size(1), rest::binary>> = data
            parse_loop(state, rest, [{:output, esc} | events])
        end
    end
  end

  defp looks_like_spoofed_apc?(body) do
    case String.split(body, ";", parts: 2) do
      [nonce, payload] when byte_size(nonce) in 1..20 ->
        all_ascii_digits?(nonce) and not contains_line_control?(payload)

      _ ->
        false
    end
  end

  defp possible_spoofed_apc_prefix?(after_prefix) do
    case String.split(after_prefix, ";", parts: 2) do
      [digits] when byte_size(digits) <= 20 ->
        all_ascii_digits?(digits)

      [digits, payload] when byte_size(digits) in 1..20 ->
        all_ascii_digits?(digits) and not contains_line_control?(payload)

      _ ->
        false
    end
  end

  defp all_ascii_digits?(<<>>), do: true
  defp all_ascii_digits?(<<c, rest::binary>>) when c in ?0..?9, do: all_ascii_digits?(rest)
  defp all_ascii_digits?(_), do: false

  defp contains_line_control?(bin), do: :binary.match(bin, ["\r", "\n", <<0>>]) != :nomatch

  defp maybe_emit_metadata(expected_nonce_str, body, events) do
    case String.split(body, ";", parts: 2) do
      [nonce_str, json_str] when nonce_str == expected_nonce_str ->
        case Jason.decode(json_str) do
          {:ok, %{"type" => type} = map} when is_binary(type) ->
            [{:metadata, map} | events]

          _ ->
            events
        end

      _ ->
        # Nonce mismatch (spoofed by program output) or malformed: skip safely
        events
    end
  end

  defp normalize_nonce(n) when is_integer(n) and n in 0..@max_nonce, do: Integer.to_string(n)
  defp normalize_nonce(n) when is_binary(n) and byte_size(n) > 0, do: n
end
