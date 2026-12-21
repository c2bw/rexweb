defmodule RexWeb.TerminalStreamParserTest do
  use ExUnit.Case, async: true

  alias RexWeb.TerminalStreamParser

  # High 64-bit unsigned integer (> 2^53 - 1, unsafe as IEEE-754 float)
  @nonce 17_369_438_793_951_683_789

  defp build_synthetic_snapshot(payload_records \\ [{1, "TERM"}, {5, <<>>}]) do
    header = <<"GHOSTSNP", 1::little-unsigned-16>>

    records =
      for {type, payload} <- payload_records ++ [{6, <<>>}], into: <<>> do
        <<type::little-unsigned-16, byte_size(payload)::little-unsigned-32, 0::little-unsigned-32,
          payload::binary>>
      end

    header <> records
  end

  defp rex_apc(nonce, map) do
    <<0x1B, ?_, "rex1;", Integer.to_string(nonce)::binary, ";", Jason.encode!(map)::binary, 0x1B,
      ?\\>>
  end

  test "parses snapshot boundary and subsequent resize APC + live output" do
    snap = build_synthetic_snapshot()
    resize = rex_apc(@nonce, %{"type" => "resize", "cols" => 100, "rows" => 30, "owner" => nil})
    live = "hello \e[31mred\e[0m world\r\n"

    parser = TerminalStreamParser.new(@nonce)
    {:ok, events, _parser} = TerminalStreamParser.feed(parser, snap <> resize <> live)

    assert [
             {:snapshot_complete, ^snap},
             {:metadata, %{"type" => "resize", "cols" => 100, "rows" => 30, "owner" => nil}},
             {:output, ^live}
           ] = events

    combined_output = for {:output, b} <- events, into: <<>>, do: b
    assert combined_output == live
  end

  test "handles 1-byte arbitrary fragmentation across snapshot, APC, and UTF-8" do
    snap = build_synthetic_snapshot([{1, "ABCDE"}, {3, "0123456789"}])
    resize = rex_apc(@nonce, %{"type" => "resize", "cols" => 80, "rows" => 24})
    unicode = "日本語 🚀 café\r\n"
    stream = snap <> resize <> unicode

    parser = TerminalStreamParser.new(@nonce)

    {events, _final_parser} =
      stream
      |> :binary.bin_to_list()
      |> Enum.reduce({[], parser}, fn byte, {acc, p} ->
        {:ok, evs, p2} = TerminalStreamParser.feed(p, <<byte>>)
        {acc ++ evs, p2}
      end)

    assert Enum.any?(events, &match?({:snapshot_complete, ^snap}, &1))

    assert Enum.any?(
             events,
             &match?({:metadata, %{"type" => "resize", "cols" => 80, "rows" => 24}}, &1)
           )

    out = for {:output, b} <- events, into: <<>>, do: b
    assert out == unicode
  end

  test "ignores spoofed APC with mismatching 64-bit nonce (differing only in low bit)" do
    spoofed_nonce = @nonce - 1
    spoofed = rex_apc(spoofed_nonce, %{"type" => "resize", "cols" => 999, "rows" => 999})
    legit = rex_apc(@nonce, %{"type" => "resize", "cols" => 90, "rows" => 25})

    parser = TerminalStreamParser.new(@nonce, starts_at: :live)
    {:ok, events, _p} = TerminalStreamParser.feed(parser, "before" <> spoofed <> legit <> "after")

    metadata = for {:metadata, m} <- events, do: m
    assert metadata == [%{"type" => "resize", "cols" => 90, "rows" => 25}]

    out = for {:output, b} <- events, into: <<>>, do: b
    assert out == "beforeafter"
  end

  test "preserves ordinary non-Rex APC, OSC, and CSI sequences byte-for-byte" do
    non_rex = "\e_Gkey=val\e\\\e]0;Window Title\a\e[1;32mOK\e[0m"
    parser = TerminalStreamParser.new(@nonce, starts_at: :live)
    {:ok, events, _p} = TerminalStreamParser.feed(parser, non_rex)

    out = for {:output, b} <- events, into: <<>>, do: b
    assert out == non_rex
  end

  test "rejects oversized snapshots explicitly before buffering unbounded bytes" do
    big_snap = build_synthetic_snapshot([{3, :binary.copy("X", 2048)}])
    parser = TerminalStreamParser.new(@nonce, max_snapshot_bytes: 512)

    assert {:error, :snapshot_too_large} = TerminalStreamParser.feed(parser, big_snap)
  end

  test "rejects an incompatible snapshot version before emitting output" do
    assert {:error, {:unsupported_snapshot_version, 2}} =
             TerminalStreamParser.feed(
               TerminalStreamParser.new(@nonce),
               <<"GHOSTSNP", 2::little-16>>
             )
  end

  test "rejects invalid snapshot magic" do
    parser = TerminalStreamParser.new(@nonce)

    assert {:error, :invalid_snapshot_magic} =
             TerminalStreamParser.feed(parser, "NOT_A_SNAPSHOT_HEADER")
  end

  test "rejects a FINISH header with a payload before parsing any later output" do
    snapshot = <<"GHOSTSNP", 1::little-16, 6::little-16, 1::little-32, 0::little-32, "x">>

    assert {:error, :invalid_snapshot_finish} =
             TerminalStreamParser.feed(TerminalStreamParser.new(@nonce), snapshot)
  end

  test "rejects oversized or interrupted Rex APC instead of discarding unframed bytes" do
    parser = TerminalStreamParser.new(@nonce, starts_at: :live)
    prefix = "\e_rex1;#{@nonce};"

    assert {:error, :apc_too_large} =
             TerminalStreamParser.feed(parser, prefix <> :binary.copy("x", 65_536))

    assert {:error, :invalid_rex_apc} =
             TerminalStreamParser.feed(parser, prefix <> "{" <> "\e[1m")
  end

  test "flushes unterminated non-authentic ESC _ rex1; text without stalling live output" do
    parser = TerminalStreamParser.new(@nonce, starts_at: :live)
    sample = "\e_rex1;not-a-nonce\r\nprompt$ "

    {:ok, events, next_parser} = TerminalStreamParser.feed(parser, sample)
    out = for {:output, b} <- events, into: <<>>, do: b
    assert out == sample
    assert next_parser.buffer == <<>>
  end
end
