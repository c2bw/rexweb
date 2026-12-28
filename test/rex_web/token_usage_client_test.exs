defmodule RexWeb.TokenUsageClientTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias RexWeb.FakeTokenFlow
  alias RexWeb.TokenUsage.{Client, Counts, Now, Secret, Settings, Usage}

  @ranges ~w(5m 30m 1h 6h 24h 7d 30d 1y)
  # Short enough to wait for, long enough for a busy machine.
  @short 250

  @ipv6? (case :gen_tcp.listen(0, [:inet6, ip: {0, 0, 0, 0, 0, 0, 0, 1}]) do
            {:ok, socket} -> :gen_tcp.close(socket) == :ok
            {:error, _} -> false
          end)

  setup do
    fake = start_supervised!(FakeTokenFlow)
    %{fake: fake, settings: FakeTokenFlow.settings(fake)}
  end

  # Every call must leave the caller as it was.
  defp now(settings, opts \\ []), do: clean(fn -> Client.now(settings, opts) end)

  defp usage(settings, range, opts \\ []),
    do: clean(fn -> Client.usage(settings, range, opts) end)

  defp clean(fun) do
    links = links()
    result = fun.()
    assert links() == links
    assert Process.info(self(), :messages) == {:messages, []}
    assert Process.info(self(), :monitors) == {:monitors, []}
    result
  end

  defp links, do: self() |> Process.info(:links) |> elem(1) |> Enum.sort()

  defp now_with(ctx, reply, opts \\ []) do
    FakeTokenFlow.reply(ctx.fake, :now, reply)
    now(ctx.settings, opts)
  end

  defp usage_with(ctx, changes) do
    FakeTokenFlow.reply(ctx.fake, "1h", FakeTokenFlow.usage("1h", changes))
    usage(ctx.settings, "1h")
  end

  defp timed(fun) do
    {microseconds, result} = :timer.tc(fun)
    {div(microseconds, 1_000), result}
  end

  defp assert_all_closed(fake, tries \\ 100) do
    cond do
      FakeTokenFlow.connections(fake) == 0 -> :ok
      tries == 0 -> flunk("a connection is still open")
      true -> Process.sleep(10) && assert_all_closed(fake, tries - 1)
    end
  end

  describe "good replies" do
    test "now", ctx do
      assert {:ok, %Now{} = now} = now(ctx.settings)
      assert_in_delta now.at, System.os_time(:second), 5
      assert now.rates["claude"] == %{input: 151.2, output: 28.5}
      assert now.readers == %{"claude" => :ok, "codex" => :ok, "agy" => :not_found}
      assert now.store == :ok
      assert now.importing? == false
      assert_all_closed(ctx.fake)
    end

    test "usage of every range", ctx do
      assert Usage.ranges() == @ranges

      for range <- @ranges do
        assert {:ok, %Usage{range: ^range} = usage} = usage(ctx.settings, range)
        assert length(usage.bars) in 24..52
        assert hd(usage.bars).start == usage.from
        assert List.last(usage.bars).start + usage.bar_seconds == usage.to

        for harness <- ~w(claude codex agy) do
          sum = usage.bars |> Enum.map(&Counts.usage(&1.harnesses[harness])) |> Enum.sum()
          assert Counts.usage(usage.totals[harness]) == sum

          for bar <- usage.bars do
            of_models = for {_, counts} <- bar.models[harness], do: Counts.usage(counts)
            assert Enum.sum(of_models) == Counts.usage(bar.harnesses[harness])
          end
        end
      end

      assert Enum.map(FakeTokenFlow.requests(ctx.fake), & &1.query["range"]) == @ranges
    end

    test "models may be missing, and an odd name costs only the name", ctx do
      counts = %{input: 1, cache_write: 2, cache_read: 3, output: 4}
      span = [from: 0, to: 3_600, bar_seconds: 10]
      bar = &%{start: &1, harnesses: %{"a" => counts}}
      names = ["gpt-6.2 <b>", "", "a\nb", "\e[31m", "a\u202Eb", String.duplicate("x", 256)]
      models = %{"a" => for(name <- names, do: Map.put(counts, :model, name))}

      assert {:ok, %{bars: [%{models: nil}, %{models: %{"a" => models}}]}} =
               usage_with(ctx, span ++ [bars: [bar.(0), Map.put(bar.(10), :models, models)]])

      assert Enum.map(models, &elem(&1, 0)) == ["gpt-6.2 <b>" | List.duplicate("unknown", 5)]
      assert Enum.all?(models, fn {_, counts} -> Counts.usage(counts) == 7 end)
    end

    test "derived counts leave cache reads out" do
      counts = %Counts{input: 1, cache_write: 20, cache_read: 300, output: 4_000}
      assert Counts.new_input(counts) == 21
      assert Counts.usage(counts) == 4_021
    end

    test "failing states, an unknown harness and unknown keys", ctx do
      failing = %{state: "failing", reason: "unexpected_format"}

      reply =
        FakeTokenFlow.now(
          rates: %{"new-one_2" => %{input: 1, output: -0.0, extra: "x"}},
          readers: %{"claude" => failing, "new-one_2" => %{state: "ok", extra: 1}},
          store: %{state: "failing", reason: "enospc"},
          importing: true,
          unknown: [%{"a" => nil}]
        )

      assert {:ok, now} = now_with(ctx, reply)
      assert now.rates === %{"new-one_2" => %{input: 1.0, output: +0.0}}
      assert now.readers == %{"claude" => {:failing, "unexpected_format"}, "new-one_2" => :ok}
      assert now.store == {:failing, "enospc"}
      assert now.importing?
      refute Map.has_key?(now, :unknown)
    end

    test "no usage at all and the largest one", ctx do
      assert {:ok, %{bars: [], totals: %{}}} = usage_with(ctx, bars: [], totals: %{})

      counts = %{input: 2 ** 62, cache_write: 1, cache_read: 0, output: 2 ** 62}
      names = for i <- 1..16, do: String.duplicate("h", 30) <> String.pad_leading("#{i}", 2, "0")
      harnesses = Map.new(names, &{&1, counts})
      bars = for i <- 0..399, do: %{start: i * 10, harnesses: harnesses}
      changes = [from: 0, to: 4_000, bar_seconds: 10, bars: bars, totals: harnesses]
      assert {:ok, usage} = usage_with(ctx, changes)
      assert length(usage.bars) == 400
    end

    test "chunked, in pieces, until the end of the connection, and after an early hint", ctx do
      body = Jason.encode!(FakeTokenFlow.now())
      {a, b} = String.split_at(body, 40)
      chunk = &(Integer.to_string(byte_size(&1), 16) <> "\r\n" <> &1 <> "\r\n")
      chunked = "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n"

      for raw <- [
            chunked <> chunk.(a) <> chunk.(b) <> "0\r\n\r\n",
            "HTTP/1.1 200 OK\r\n\r\n" <> body,
            "HTTP/1.0 200 OK\r\n\r\n" <> body,
            "HTTP/1.1 103 Early Hints\r\nlink: </x>\r\n\r\nHTTP/1.1 200 OK\r\n\r\n" <> body
          ] do
        assert {:ok, %Now{}} = now_with(ctx, {:raw, raw})
      end

      assert {:ok, %Now{}} = now_with(ctx, {:drip, 0, :default})
      assert {:ok, %Now{}} = now_with(ctx, {:delay, 50, :default})
    end
  end

  describe "the request" do
    test "asks once, with the token and without compression", ctx do
      assert {:ok, _} = now(ctx.settings)

      assert [%{method: "GET", path: "/v1/now", query: query} = request] =
               FakeTokenFlow.requests(ctx.fake)

      assert query == %{}
      assert request.headers["authorization"] == "Bearer " <> FakeTokenFlow.token(ctx.fake)
      assert request.headers["accept-encoding"] == "identity"
      assert request.headers["host"] == "127.0.0.1:#{FakeTokenFlow.port(ctx.fake)}"
    end

    test "keeps the path of the URL", ctx do
      settings = %{ctx.settings | url: ctx.settings.url <> "/tokens"}
      assert {:ok, _} = now(settings)
      assert {:ok, _} = usage(settings, "7d")

      assert [%{path: "/tokens/v1/now"}, %{path: "/tokens/v1/usage", query: %{"range" => "7d"}}] =
               FakeTokenFlow.requests(ctx.fake)
    end

    test "only known ranges can be asked for", ctx do
      assert_raise FunctionClauseError, fn -> Client.usage(ctx.settings, "2h") end
      assert FakeTokenFlow.requests(ctx.fake) == []
    end
  end

  describe "statuses" do
    test "each has its reason, whatever the body", ctx do
      for {status, reason} <- [
            {401, :unauthorized},
            {503, :unavailable},
            {500, :unavailable},
            # From a reverse proxy, while token_flow is down or asked too often.
            {502, :unavailable},
            {504, :unavailable},
            {429, :unavailable},
            {201, :not_token_flow},
            {204, :not_token_flow},
            {400, :not_token_flow},
            {403, :not_token_flow},
            {404, :not_token_flow},
            {501, :not_token_flow}
          ] do
        assert {status, {:error, reason}} ==
                 {status, now_with(ctx, {status, FakeTokenFlow.now()})}
      end
    end

    test "a wrong token is unauthorized", ctx do
      settings = %{ctx.settings | token: Secret.wrap(String.duplicate("x", 32))}
      assert {:error, :unauthorized} = now(settings)
    end

    test "the reason comes with the status, without waiting for the rest", ctx do
      for {status, reason} <- [{"401", :unauthorized}, {"302", :not_token_flow}] do
        raw =
          "HTTP/1.1 #{status} x\r\ncontent-length: 9999\r\n\r\n" <> String.duplicate(" ", 9_999)

        assert {:error, ^reason} = now_with(ctx, {:drip, 5, {:raw, raw}}, timeout: 4_000)
      end
    end

    test "a redirect is not followed", ctx do
      other = start_supervised!({FakeTokenFlow, id: :other})
      url = FakeTokenFlow.url(other) <> "/v1/now"

      for status <- [301, 302, 303, 307, 308] do
        assert {:error, :not_token_flow} = now_with(ctx, {status, [{"location", url}], ""})
      end

      assert {:error, :not_token_flow} = now_with(ctx, {:redirect, url})
      assert FakeTokenFlow.requests(other) == []
      assert length(FakeTokenFlow.requests(ctx.fake)) == 6
    end
  end

  describe "something else than token_flow's JSON" do
    test "in place of the reply", ctx do
      for reply <- [
            {200, "<!doctype html><title>Hi</title>"},
            {200, ""},
            {200, "null"},
            {200, "[]"},
            {200, ~s({"status":"ok"})},
            {200, <<255, 0>>},
            {200, String.duplicate("[", 900_000)},
            {200, ~s({"at":) <> String.duplicate("9", 900_000) <> "}"},
            {200, ~s({"at":1e999})},
            {200, FakeTokenFlow.usage("1h")},
            {:raw, "SSH-2.0-OpenSSH_10.0\r\n"},
            {:raw, "HTTP/2 200\r\n\r\n"},
            {:raw, "HTTP/1.1 200 OK\r\nbad header\r\n\r\n"},
            {:raw, "HTTP/1.1 200 OK\r\ncontent-length: -1\r\n\r\n"},
            {:raw, "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\nzz\r\n"},
            {:raw, "HTTP/1.1 101 Switching Protocols\r\n\r\n"}
          ] do
        {ms, result} = timed(fn -> now_with(ctx, reply) end)
        assert {reply, result} == {reply, {:error, :not_token_flow}}
        assert ms < 2_000
      end
    end

    test "in a field of now", ctx do
      rate = %{input: 1, output: 1}
      many = Map.new(1..17, &{"h#{&1}", rate})

      for changes <- [
            [at: nil],
            [at: 1.5],
            [at: "1"],
            [at: 10 ** 15],
            [rates: nil],
            [rates: []],
            [rates: many],
            [rates: %{"Claude" => rate}],
            [rates: %{"" => rate}],
            [rates: %{"a\n" => rate}],
            [rates: %{String.duplicate("a", 33) => rate}],
            [rates: %{"a" => 1}],
            [rates: %{"a" => %{input: 1}}],
            [rates: %{"a" => %{input: -0.1, output: 1}}],
            [rates: %{"a" => %{input: 1, output: "1"}}],
            [rates: %{"a" => %{input: 1, output: 1.0e300}}],
            [rates: %{"a" => %{input: 1, output: 10 ** 400}}],
            [readers: nil],
            [readers: %{"a" => "ok"}],
            [readers: %{"a" => %{state: "fine"}}],
            [readers: %{"a" => %{state: "failing"}}],
            [readers: %{"A" => %{state: "ok"}}],
            [store: nil],
            [store: %{state: "failing", reason: "<b>"}],
            [store: %{state: "failing", reason: ""}],
            [store: %{state: "failing", reason: String.duplicate("a", 65)}],
            [store: %{state: "failing", reason: 1}],
            [importing: nil],
            [importing: "false"]
          ] do
        assert {changes, {:error, :not_token_flow}} ==
                 {changes, now_with(ctx, FakeTokenFlow.now(changes))}
      end

      for key <- [:at, :rates, :readers, :store, :importing] do
        assert {key, {:error, :not_token_flow}} ==
                 {key, now_with(ctx, Map.delete(FakeTokenFlow.now(), key))}
      end
    end

    test "in a field of usage", ctx do
      zero = %{input: 0, cache_write: 0, cache_read: 0, output: 0}
      bar = &%{start: &1, harnesses: %{"a" => zero}}
      span = [from: 0, to: 3_600, bar_seconds: 10]

      assert {:ok, _} = usage_with(ctx, span ++ [bars: [bar.(0), bar.(10)]])

      for changes <- [
            [range: "6h"],
            [range: nil],
            [from: "0"],
            [from: 3_600],
            [to: 3_600.0],
            [bar_seconds: 0],
            [bar_seconds: -10],
            [bar_seconds: 10.0],
            [bar_seconds: 3_601],
            [totals: nil],
            [totals: %{"a" => %{zero | input: -1}}],
            [totals: %{"a" => %{zero | cache_read: 1.0}}],
            [totals: %{"a" => %{zero | output: 2 ** 63}}],
            [totals: %{"a" => Map.delete(zero, :cache_write)}],
            [totals: Map.new(1..17, &{"h#{&1}", zero})],
            [bars: nil],
            [bars: %{}],
            [bars: [1]],
            [bars: [%{start: 0}]],
            [bars: [%{start: 0.0, harnesses: %{}}]],
            [bars: [%{start: nil, harnesses: %{}}]],
            [bars: [%{start: 0, harnesses: %{"a" => %{zero | output: "1"}}}]],
            [bars: [Map.put(bar.(0), :models, [])]],
            [bars: [Map.put(bar.(0), :models, %{"a" => %{}})]],
            [bars: [Map.put(bar.(0), :models, %{"a" => [zero]})]],
            [bars: [Map.put(bar.(0), :models, %{"a" => [%{model: "m"}]})]],
            [bars: [Map.put(bar.(0), :models, %{"A B" => []})]],
            [bars: [bar.(10), bar.(0)]],
            [bars: [bar.(10), bar.(10)]],
            [bars: [bar.(-10)]],
            [bars: [bar.(3_600)]],
            # The bar would end after `to`.
            [bars: [bar.(3_595)]],
            [bars: Enum.map(0..400, bar)],
            # Far too long or short for an hour.
            [to: 36_000],
            [to: 300]
          ] do
        changes = Keyword.merge(span ++ [bars: []], changes)
        assert {changes, {:error, :not_token_flow}} == {changes, usage_with(ctx, changes)}
      end

      for key <- [:range, :from, :to, :bar_seconds, :totals, :bars, :readers, :store, :importing] do
        FakeTokenFlow.reply(ctx.fake, "1h", Map.delete(FakeTokenFlow.usage("1h"), key))
        assert {key, {:error, :not_token_flow}} == {key, usage(ctx.settings, "1h")}
      end
    end

    test "in the times of usage, for every range" do
      last = 253_402_300_799

      for range <- @ranges do
        good = range |> FakeTokenFlow.usage() |> Jason.encode!() |> Jason.decode!()
        %{"from" => from, "to" => to} = good
        span = to - from

        shift = fn by ->
          bars = Enum.map(good["bars"], &%{&1 | "start" => &1["start"] + by})
          %{good | "from" => from + by, "to" => to + by, "bars" => bars}
        end

        # A clock that is wrong is no reason to refuse it, as long as the times exist.
        for by <- [0, -to, last - to], do: assert({:ok, _} = Usage.cast(shift.(by), range))
        assert Usage.cast(shift.(last - to + 1), range) == :error

        # The end of the newest bar is no time any more.
        late = %{shift.(last - to + 1) | "to" => last}
        assert Usage.cast(late, range) == :error

        assert Usage.cast(%{good | "from" => from - 2 * span}, range) == :error
        assert Usage.cast(%{good | "bars" => [], "from" => to - div(span, 3)}, range) == :error
      end
    end

    test "names become no atoms", ctx do
      name = "never_an_atom_#{System.unique_integer([:positive])}"
      changes = [rates: %{name => %{input: 1, output: 1}}, readers: %{name => %{state: "ok"}}]
      assert {:ok, _} = now_with(ctx, FakeTokenFlow.now(changes))
      assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
    end
  end

  describe "size" do
    test "up to 1 MB is read", ctx do
      body = Jason.encode!(FakeTokenFlow.now())
      fill = &(body <> String.duplicate(" ", &1 - byte_size(body)))

      assert {:ok, _} = now_with(ctx, {200, fill.(1_000_000)})
      assert {:error, :too_large} = now_with(ctx, {200, fill.(1_000_001)})

      assert {:error, :too_large} =
               now_with(ctx, {:raw, "HTTP/1.1 200 OK\r\n\r\n" <> fill.(1_000_001)})
    end

    test "up to 20,000 pieces are read", ctx do
      body = Jason.encode!(FakeTokenFlow.now())
      header = "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n"
      # The body itself is one piece, and each space is another.
      chunk = Integer.to_string(byte_size(body), 16) <> "\r\n" <> body <> "\r\n"
      raw = &{:raw, header <> chunk <> String.duplicate("1\r\n \r\n", &1 - 1) <> "0\r\n\r\n"}

      assert {:ok, _} = now_with(ctx, raw.(19_000))
      assert {:error, :too_large} = now_with(ctx, raw.(20_001))

      {ms, result} = timed(fn -> now_with(ctx, raw.(900_000)) end)
      assert result == {:error, :too_large}
      assert ms < 2_000
    end

    test "a large content-length is enough", ctx do
      # The rest never comes, so without that check this would time out.
      raw = "HTTP/1.1 200 OK\r\ncontent-length: 1000001\r\n\r\n"
      slow = {:drip, 5, {:raw, raw <> String.duplicate(" ", 10_000)}}
      assert {:error, :too_large} = now_with(ctx, slow, timeout: 4_000)
    end

    test "a reply without end", ctx do
      assert {:error, :too_large} = now_with(ctx, {:endless, String.duplicate(" ", 10_000)})
      assert_all_closed(ctx.fake)
    end

    test "large headers", ctx do
      for raw <- [
            "HTTP/1.1 200 OK\r\nx: " <> String.duplicate("a", 20_000),
            "HTTP/1.1 200 OK\r\n" <> String.duplicate("x: a\r\n", 5_000),
            "HTTP/1.1 200 " <> String.duplicate("a", 20_000)
          ] do
        assert {:error, :too_large} = now_with(ctx, {:raw, raw})
      end
    end
  end

  describe "time" do
    test "8 seconds are the default" do
      assert Client.default_timeout() == 8_000
    end

    test "one deadline covers a reply that is late, slow or never comes", ctx do
      for reply <- [
            :hang,
            {:delay, 5_000, :default},
            {:drip, 20, :default},
            {:drip, 20, {:raw, String.duplicate("HTTP/1.1 103 x\r\n\r\n", 100)}}
          ] do
        {ms, result} = timed(fn -> now_with(ctx, reply, timeout: @short) end)
        assert {reply, result} == {reply, {:error, :timeout}}
        assert ms in @short..(@short + 1_000)
      end

      FakeTokenFlow.reply(ctx.fake, :now, :hang)
      assert {:error, :timeout} = now(ctx.settings, timeout: @short)
    end

    test "after a timeout the connection is closed", ctx do
      assert {:error, :timeout} = now_with(ctx, :hang, timeout: @short)
      assert_all_closed(ctx.fake)
    end

    test "a caller that traps exits gets no message, and one that ends stops the request", ctx do
      Process.flag(:trap_exit, true)
      assert {:ok, _} = now(ctx.settings)
      assert {:error, :timeout} = now_with(ctx, :hang, timeout: @short)
      assert_all_closed(ctx.fake)

      caller = spawn(fn -> Client.now(ctx.settings) end)
      wait_until(fn -> FakeTokenFlow.connections(ctx.fake) == 1 end)
      Process.exit(caller, :shutdown)
      assert_all_closed(ctx.fake)
    end

    test "a slow name lookup and a slow TLS handshake count too", ctx do
      settings = %{ctx.settings | url: "http://box.internal:1"}
      slow = fn _name, _family -> Process.sleep(:infinity) end

      {ms, result} = timed(fn -> now(settings, timeout: @short, lookup: slow) end)
      assert result == {:error, :timeout}
      assert ms < @short + 1_000

      {:ok, silent} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
      {:ok, port} = :inet.port(silent)
      handshake_timeout(%{ctx.settings | url: "https://127.0.0.1:#{port}"}, silent, @short)
    end

    # The server gets the start of the handshake, never answers, and sees the connection
    # close. On a busy machine the deadline can pass before anything was sent. That has to end
    # the same way, but proves nothing about a handshake, so there is another try with more time.
    defp handshake_timeout(settings, silent, timeout) do
      {ms, result} = timed(fn -> now(settings, timeout: timeout) end)
      assert result == {:error, :timeout}
      assert ms < timeout + 1_000

      if received(silent) == "" do
        assert timeout < 8_000, "the handshake never started"
        handshake_timeout(settings, silent, 2 * timeout)
      end
    end

    # What came until the connection closed. A TLS alert can come before the end.
    defp received(silent) do
      # The client is done, so if it connected at all, it is in the queue.
      case :gen_tcp.accept(silent, 0) do
        {:ok, peer} ->
          received = drain(peer, "")
          assert received == "" or match?(<<22, _::binary>>, received)
          received

        {:error, :timeout} ->
          ""
      end
    end

    defp drain(peer, received) do
      case :gen_tcp.recv(peer, 0, 1_000) do
        {:ok, data} ->
          drain(peer, received <> data)

        {:error, reason} ->
          assert reason == :closed
          received
      end
    end
  end

  describe "connecting" do
    test "a closed port, an unknown name and a connection that ends early", ctx do
      stop_supervised!(FakeTokenFlow)
      assert {:error, :unreachable} = now(ctx.settings)

      settings = %{ctx.settings | url: "http://box.internal"}
      nothing = fn "box.internal", _family -> {:error, :nxdomain} end
      assert {:error, :unreachable} = now(settings, lookup: nothing)

      fake = start_supervised!(FakeTokenFlow)
      cut = {:raw, "HTTP/1.1 200 OK\r\ncontent-length: 100\r\n\r\n{"}

      for reply <- [:close, {:raw, "HTTP/1.1 2"}, cut] do
        FakeTokenFlow.reply(fake, :all, reply)
        assert {:error, :unreachable} = now(FakeTokenFlow.settings(fake))
      end
    end

    test "tries the other addresses of a name, also behind one that doesn't answer", ctx do
      port = FakeTokenFlow.port(ctx.fake)
      settings = %{ctx.settings | url: "http://box.internal:#{port}"}
      lookup = &fn "box.internal", family -> Map.get(&1, family, {:error, :nxdomain}) end
      good = {127, 0, 0, 1}

      refused = %{inet: {:ok, [{127, 0, 0, 3}, good]}}
      assert {:ok, _} = now(settings, lookup: lookup.(refused))

      silent = {127, 0, 0, 2}
      fill_backlog(silent, port)
      opts = [timeout: 900, lookup: lookup.(%{inet: {:ok, [silent, good]}})]
      assert {:ok, _} = now(settings, opts)

      opts = [timeout: 900, lookup: lookup.(%{inet: {:ok, List.duplicate(silent, 10)}})]
      {ms, result} = timed(fn -> now(settings, opts) end)
      assert result == {:error, :timeout}
      assert ms < 1_900

      assert [%{headers: %{"host" => host}} | _] = FakeTokenFlow.requests(ctx.fake)
      assert host == "box.internal:#{port}"
    end

    # A listener that accepts nothing: once its queue is full, connecting just hangs.
    defp fill_backlog(ip, port) do
      {:ok, _} = :gen_tcp.listen(port, ip: ip, backlog: 0, reuseaddr: true)
      connect = fn _ -> :gen_tcp.connect(ip, port, [], 50) end
      assert Enum.any?(1..10, &(connect.(&1) == {:error, :timeout}))
    end

    unless @ipv6?, do: @tag(skip: "this machine has no IPv6")

    test "IPv6, as an address and as a name" do
      fake = start_supervised!({FakeTokenFlow, id: :ipv6, ip: {0, 0, 0, 0, 0, 0, 0, 1}})
      settings = FakeTokenFlow.settings(fake)
      port = FakeTokenFlow.port(fake)
      assert settings.url == "http://[::1]:#{port}"
      assert {:ok, _} = now(settings)
      assert [%{headers: %{"host" => host}}] = FakeTokenFlow.requests(fake)
      assert host == "[::1]:#{port}"

      only_v6 = fn
        _, :inet -> {:error, :nxdomain}
        _, :inet6 -> {:ok, [{0, 0, 0, 0, 0, 0, 0, 1}]}
      end

      assert {:ok, _} = now(%{settings | url: "http://box:#{port}"}, lookup: only_v6)
    end

    test "a real lookup finds localhost", ctx do
      port = FakeTokenFlow.port(ctx.fake)
      assert {:ok, _} = now(%{ctx.settings | url: "http://localhost:#{port}"})
    end
  end

  describe "HTTPS" do
    setup do
      %{fake: start_supervised!({FakeTokenFlow, id: :tls, tls: true})}
    end

    test "works with a trusted certificate for the name or address", ctx do
      settings = FakeTokenFlow.settings(ctx.fake)
      opts = [cacerts: FakeTokenFlow.cacerts(ctx.fake)]
      assert "https://127.0.0.1:" <> port = settings.url
      assert {:ok, _} = now(settings, opts)
      assert {:ok, _} = now(%{settings | url: "https://localhost:#{port}"}, opts)
      assert {:ok, _} = now(%{settings | url: "https://localhost.:#{port}"}, opts)
      assert_all_closed(ctx.fake)
    end

    test "refuses an unknown authority and another name", ctx do
      settings = FakeTokenFlow.settings(ctx.fake)
      assert {:error, :tls} = now(settings)

      other =
        start_supervised!({FakeTokenFlow, id: :other, tls: [{:dNSName, ~c"other.internal"}]})

      settings = FakeTokenFlow.settings(other)
      lookup = fn _name, _family -> {:ok, [{127, 0, 0, 1}]} end
      opts = [cacerts: FakeTokenFlow.cacerts(other), lookup: lookup]
      port = FakeTokenFlow.port(other)

      assert {:error, :tls} = now(settings, opts)
      assert {:error, :tls} = now(%{settings | url: "https://box.internal:#{port}"}, opts)
      assert Enum.flat_map([ctx.fake, other], &FakeTokenFlow.requests/1) == []

      assert {:ok, _} = now(%{settings | url: "https://other.internal:#{port}"}, opts)
    end

    test "a server without HTTPS", ctx do
      for answer <- ["", "HTTP/1.1 400 Bad Request\r\n\r\n"] do
        {:ok, listener} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
        {:ok, port} = :inet.port(listener)

        # Not linked, as its end would change the links of this process.
        spawn(fn ->
          {:ok, socket} = :gen_tcp.accept(listener)
          {:ok, _hello} = :gen_tcp.recv(socket, 0)
          :gen_tcp.send(socket, answer)
          :gen_tcp.close(socket)
        end)

        assert {:error, :tls} = now(%{ctx.settings | url: "https://127.0.0.1:#{port}"})
      end
    end

    test "a closed port is unreachable, also with https" do
      stop_supervised!(:tls)
      {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(socket)
      :gen_tcp.close(socket)

      settings = %Settings{
        host_id: "a",
        url: "https://127.0.0.1:#{port}",
        token: Secret.wrap("t"),
        source: :saved
      }

      assert {:error, :unreachable} = now(settings)
    end

    test "a deadline ends an established connection too", ctx do
      FakeTokenFlow.reply(ctx.fake, :all, :hang)
      opts = [cacerts: FakeTokenFlow.cacerts(ctx.fake), timeout: @short * 2]
      assert {:error, :timeout} = now(FakeTokenFlow.settings(ctx.fake), opts)
      assert_all_closed(ctx.fake)
    end
  end

  describe "secrecy" do
    test "nothing from the reply or about the token is logged", ctx do
      token = FakeTokenFlow.token(ctx.fake)

      log =
        capture_log(fn ->
          for reply <- [{200, "secret-reply " <> token}, {:raw, token}, {500, token}, :close] do
            assert {:error, reason} = now_with(ctx, reply)
            assert is_atom(reason)
          end
        end)

      refute log =~ "secret-reply"
      refute log =~ token
    end

    test "a token that no header can hold gives a plain error", ctx do
      settings = %{ctx.settings | token: Secret.wrap("line\r\nbreak")}
      assert {:error, :not_token_flow} = now(settings)
      assert_all_closed(ctx.fake)
    end

    test "a crash inside the client shows no token", ctx do
      token = FakeTokenFlow.token(ctx.fake)
      # Not a string, so building the header raises with this value in the stack trace.
      settings = %{ctx.settings | token: %Secret{reveal: fn -> {:broken, token} end}}

      {{error, stacktrace}, log} =
        with_log(fn ->
          try do
            Client.now(settings)
            flunk("this should have crashed")
          rescue
            error in RuntimeError -> {error, __STACKTRACE__}
          end
        end)

      shown = Exception.format(:error, error, stacktrace)
      assert shown =~ "token_flow client"
      assert shown =~ "client.ex"
      refute shown =~ token
      refute inspect({error, stacktrace}, limit: :infinity, printable_limit: :infinity) =~ token
      refute log =~ token
      assert Process.info(self(), :messages) == {:messages, []}

      # The same in a process that nobody rescues, which logs its call and its error.
      log =
        capture_log(fn ->
          {:ok, pid} = Task.start(Client, :now, [settings])
          ref = Process.monitor(pid)
          assert_receive {:DOWN, ^ref, :process, ^pid, _}, 2_000
        end)

      assert log =~ "token_flow client"
      refute log =~ token
    end
  end

  defp wait_until(fun, tries \\ 200) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("waited too long")
      true -> Process.sleep(10) && wait_until(fun, tries - 1)
    end
  end
end

defmodule RexWeb.TokenUsageClientLogTest do
  # Not async, because the log level is that of all processes.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias RexWeb.FakeTokenFlow
  alias RexWeb.TokenUsage.Client

  test "a refused certificate logs nothing, at any level" do
    fake = start_supervised!({FakeTokenFlow, tls: true})
    level = Logger.level()
    on_exit(fn -> Logger.configure(level: level) end)
    Logger.configure(level: :debug)

    log =
      capture_log(fn ->
        assert {:error, :tls} = Client.now(FakeTokenFlow.settings(fake))
      end)

    assert log == ""
  end
end
