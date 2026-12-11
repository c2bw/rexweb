defmodule RexWeb.PropertyAndSecurityFuzzTest do
  use ExUnit.Case, async: true

  alias RexWeb.Actions.{Context, Dispatcher, Keymap}
  alias RexWeb.{DeepLink, Layout, Preferences, TerminalStreamParser}
  alias RexWeb.Transfers.Manager, as: TransferManager

  test "M23 fuzz: TerminalStreamParser never crashes or drops bytes under arbitrary chunking" do
    nonce = 17_369_438_793_951_683_789

    snapshot =
      <<"GHOSTSNP", 1::little-unsigned-16, 6::little-unsigned-16, 0::little-unsigned-32,
        0::little-unsigned-32>>

    apc = "\e_rex1;#{nonce};{\"type\":\"resize\",\"cols\":80,\"rows\":24}\e\\"
    spoofed = "\e_rex1;999999;{\"type\":\"resize\",\"cols\":1,\"rows\":1}\e\\"
    live = "hello\x1b[32mworld\x1b[0m\r\n"
    stream = snapshot <> apc <> spoofed <> live

    for chunk_size <- [1, 2, 3, 5, 7, 13, 31, byte_size(stream)] do
      chunks = chunk_binary(stream, chunk_size)

      {final_parser, events} =
        Enum.reduce(chunks, {TerminalStreamParser.new(nonce), []}, fn chunk, {p, acc} ->
          case TerminalStreamParser.feed(p, chunk) do
            {:ok, evs, next_p} ->
              {next_p, acc ++ evs}

            {:error, reason} ->
              flunk("Unexpected parser error for chunk=#{chunk_size}: #{inspect(reason)}")
          end
        end)

      assert final_parser.phase == :live
      assert Enum.any?(events, &match?({:snapshot_complete, ^snapshot}, &1))
      assert Enum.any?(events, &match?({:metadata, %{"type" => "resize", "cols" => 80}}, &1))
      refute Enum.any?(events, &match?({:metadata, %{"cols" => 1}}, &1))

      reconstructed =
        events
        |> Enum.filter(&match?({:output, _}, &1))
        |> Enum.map_join("", fn {:output, b} -> b end)

      assert reconstructed == live
    end
  end

  test "M23 fuzz: Layout.project_view handles arbitrary malformed structures without crashing" do
    malformed_inputs = [
      nil,
      %{},
      %{"session_id" => 123},
      %{"session_id" => "s1", "windows" => []},
      %{
        "session_id" => "s1",
        "windows" => [
          %{"window_id" => "w1", "layers" => [%{"kind" => "tiled", "layout" => "bad"}]}
        ]
      },
      %{
        "session_id" => "s1",
        "windows" => [
          %{
            "window_id" => "w1",
            "layers" => [
              %{
                "kind" => "floating",
                "bounds" => [-999, 999, 0, -5],
                "blocks" => [%{"block_id" => "b1", "creator_name" => "unknown.plugin"}],
                "layout" => %{"block_id" => "b1"}
              }
            ]
          }
        ]
      }
    ]

    for input <- malformed_inputs do
      result = Layout.project_view(input)
      assert is_nil(result) or is_map(result)
    end
  end

  test "M23 fuzz: security boundaries reject traversal, open redirects, dangerous URLs, and forged actions" do
    bad_paths = ["../etc/passwd", "/a/../b", "/tmp/x\0y", "relative/path", ""]

    for p <- bad_paths do
      assert {:error, _} = TransferManager.validate_remote_path(p)
    end

    bad_redirects = [
      "//evil.com",
      "https://evil.com/login",
      "http://evil.com",
      "/\\evil.com",
      "/ok\r\nX-Injected: 1",
      "javascript:alert(1)"
    ]

    for r <- bad_redirects do
      assert DeepLink.safe_return_to(r) == "/"
    end

    bad_urls = [
      "javascript:alert(1)",
      "data:text/html,<svg onload=alert(1)>",
      "file:///etc/shadow",
      "vbscript:msgbox(1)",
      "ftp://example.com/file"
    ]

    for u <- bad_urls do
      refute Preferences.safe_url?(u)
    end

    ctx =
      Context.from_assigns(%{session_token: "tok", connection_status: :connected, stale?: false})

    for bad_action <- [
          "__proto__",
          "RexEx.Control.stop",
          "pane.close;rm -rf /",
          "lua:os.execute"
        ] do
      assert {:error, :unknown_action, _} = Dispatcher.dispatch(bad_action, %{}, ctx, nil)
    end

    assert {:error, :browser_reserved} == Keymap.validate_override("Ctrl+W", "pane.close")
  end

  defp chunk_binary(<<>>, _size), do: []
  defp chunk_binary(bin, size) when byte_size(bin) <= size, do: [bin]

  defp chunk_binary(bin, size) do
    <<head::binary-size(^size), rest::binary>> = bin
    [head | chunk_binary(rest, size)]
  end
end
