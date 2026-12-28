defmodule RexWebWeb.TokenUsageDrawerTest do
  use RexWebWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias RexWeb.{Auth, FakeTokenFlow, HostRegistry}
  alias RexWeb.TokenUsage.{Service, Usage}

  @drawer "#token-usage-drawer"
  @chart "#token-usage-chart"
  @total "#token-usage-total"
  @notes "#token-usage-notes"
  @table "#token-usage-table"
  @host_form "#token-usage-host-form"
  @range_form "#token-usage-range-form"
  @preference "token_usage_range"

  setup %{conn: conn} do
    password = "usage-drawer-#{System.unique_integer([:positive])}"
    previous = Application.get_env(:rex_web, :operator_password_hash)
    Application.put_env(:rex_web, :operator_password_hash, Auth.hash_password(password))
    HostRegistry.put_preference(@preference, nil)

    on_exit(fn ->
      Application.put_env(:rex_web, :operator_password_hash, previous)
      HostRegistry.put_preference(@preference, nil)
    end)

    flush_token_usage()

    conn =
      %{conn | host: "127.0.0.1"}
      |> post("/login", %{"username" => "operator", "password" => password})

    %{conn: %{recycle(conn) | host: "127.0.0.1"}}
  end

  ## What the service would send

  defp rate(input, output), do: %{input: input / 1, output: output / 1}

  # `hosts` is a list of `{id, name, rates}`.
  defp snapshot(hosts) do
    hosts =
      for {id, name, rates} <- hosts do
        until = rates && System.monotonic_time(:millisecond) + 30_000

        %{
          id: id,
          name: name,
          state: :pending,
          rates: rates,
          rates_until: until,
          failing_readers: [],
          same_as: nil
        }
      end

    Service.expire(%{configured?: true, rates: nil, expires_at: nil, hosts: hosts}, -(2 ** 62))
  end

  defp usage(range, harnesses, changes \\ []) do
    fake = FakeTokenFlow.usage(range)
    count = length(fake.bars)
    counts = fn n -> %{input: n, cache_write: n, cache_read: 100 * n, output: n} end

    changes =
      Map.merge(
        %{
          bars:
            for(
              bar <- fake.bars,
              do: %{
                bar
                | harnesses: Map.new(harnesses, fn {h, n} -> {h, counts.(n)} end),
                  models: nil
              }
            ),
          totals: Map.new(harnesses, fn {h, n} -> {h, counts.(n * count)} end),
          readers: Map.new(harnesses, fn {h, _} -> {h, %{state: "ok"}} end)
        },
        Map.new(changes)
      )

    {:ok, usage} =
      fake |> Map.merge(changes) |> Jason.encode!() |> Jason.decode!() |> Usage.cast(range)

    {:ok, usage}
  end

  defp by_host(results) do
    Map.new(results, fn {id, result} ->
      # These rates are old, and must never be shown.
      rates = %{"claude" => rate(4_321, 4_321)}
      {to_string(id), %{name: "Old #{id}", same_as: nil, rates: rates, result: result}}
    end)
  end

  defp show(view, hosts), do: send(view.pid, {:token_usage_snapshot, snapshot(hosts)})
  defp answer(view, range, results), do: send(view.pid, {:token_usage, range, by_host(results)})

  ## What the page shows

  @two [
    {"box", "Build Box", %{"claude" => %{input: 151.0, output: 28.0}}},
    {"lap", "Laptop", %{"codex" => %{input: 20.0, output: 4.0}}}
  ]

  defp open(conn, hosts \\ @two) do
    {:ok, view, _} = live(conn, "/")
    show(view, hosts)
    render_hook(view, "open_panel", %{"panel" => "token_usage"})
    view
  end

  defp text(view, selector) do
    view
    |> element(selector)
    |> render()
    |> String.replace(~r{<span class="sr-only">[^<]*</span>}, "")
    |> String.replace("</", " </")
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  defp attributes(view, selector, name) do
    view
    |> render()
    |> LazyHTML.from_document()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute(name)
  end

  defp select_range(view, range),
    do: view |> element(@range_form) |> render_change(%{range: range})

  defp select_host(view, host), do: view |> element(@host_form) |> render_change(%{host: host})

  defp watched(view),
    do: with({range, _} <- :sys.get_state(Service).watchers[view.pid], do: range)

  defp selected_range(view), do: attributes(view, "#{@range_form} input[checked]", "value")

  describe "the timeframe" do
    test "starts at 1h, is watched, and is remembered", %{conn: conn} do
      view = open(conn)
      assert attributes(view, "#{@range_form} input[type='radio']", "value") == Usage.ranges()
      assert has_element?(view, "#{@range_form} fieldset legend", "Timeframe")
      assert selected_range(view) == ["1h"]
      assert watched(view) == "1h"

      select_range(view, "7d")
      assert selected_range(view) == ["7d"]
      assert watched(view) == "7d"
      assert HostRegistry.get_preference(@preference) == "7d"
      assert selected_range(open(conn)) == ["7d"]
    end

    test "falls back to 1h for an unknown stored value", %{conn: conn} do
      for stored <- ["2h", 7, ["1h"], %{"range" => "7d"}] do
        HostRegistry.put_preference(@preference, stored)
        assert selected_range(open(conn)) == ["1h"]
      end
    end

    test "and the host of an event are checked first", %{conn: conn} do
      view = open(conn)

      for params <- [%{"range" => "2h"}, %{"range" => ["1h"]}, %{"range" => nil}, %{}],
          do: render_hook(view, "select_token_usage_range", params)

      for params <- [%{"host" => "nobody"}, %{"host" => ["box"]}, %{"host" => nil}, %{}],
          do: render_hook(view, "select_token_usage_host", params)

      assert watched(view) == "1h"
      assert HostRegistry.get_preference(@preference) == nil
      assert attributes(view, "#{@host_form} option[selected]", "value") == [""]

      # A drawer that is closed selects nothing.
      render_hook(view, "close_panel", %{})
      render_hook(view, "select_token_usage_range", %{"range" => "7d"})
      render_hook(view, "select_token_usage_host", %{"host" => "box"})
      assert watched(view) == nil
      assert HostRegistry.get_preference(@preference) == nil
    end

    test "keeps the old chart marked as loading, but no old number", %{conn: conn} do
      view = open(conn)
      assert text(view, @chart) =~ "Loading 1h"

      answer(view, "1h",
        box: usage("1h", %{"claude" => 1_000}),
        lap: usage("1h", %{"codex" => 1_000})
      )

      assert text(view, @total) =~ "Last 1h 180k tokens"
      refute text(view, @chart) =~ "Loading"

      select_range(view, "7d")
      assert text(view, @total) =~ "Last 7d – tokens"
      assert text(view, @chart) =~ "Loading 7d"
      assert has_element?(view, "#{@chart} [inert] [data-usage-bar]")
      assert text(view, @table) =~ "Claude 151 28 – – –"
      refute render(view) =~ "180k"

      # Late numbers of the old timeframe, and an answer that isn't one yet.
      answer(view, "1h", box: usage("1h", %{"claude" => 5_000}), lap: usage("1h", %{}))
      answer(view, "7d", box: :pending, lap: :pending)
      assert text(view, @total) =~ "Last 7d – tokens"
      assert has_element?(view, "#{@chart} [inert]")

      answer(view, "7d", box: usage("7d", %{"claude" => 10}), lap: usage("7d", %{"codex" => 10}))
      assert text(view, @total) =~ "Last 7d 1.7k tokens"
      refute has_element?(view, "#{@chart} [inert]")
      assert length(attributes(view, "[data-usage-bar]", "id")) == 28
    end
  end

  describe "watching" do
    test "ends however the drawer is closed, and no usage stays in the process", %{conn: conn} do
      closes = [
        fn view -> view |> element("#{@drawer} button[data-overlay-focus]") |> render_click() end,
        # Escape and a click beside the drawer.
        &render_hook(&1, "close_panel", %{}),
        &render_hook(&1, "open_panel", %{"panel" => "activity"}),
        &render_hook(&1, "open_activity_filtered", %{"group" => "working"}),
        &render_hook(&1, "dispatch_action", %{"action_id" => "workspace.hosts"}),
        &render_hook(&1, "select_host", %{"host_id" => "local"})
      ]

      for close <- closes do
        view = open(conn)
        answer(view, "1h", box: usage("1h", %{"claude" => 987_654}))
        assert text(view, @total) =~ "tokens"
        close.(view)

        if has_element?(view, @drawer), do: render_hook(view, "close_panel", %{})
        refute has_element?(view, @drawer)
        assert watched(view) == nil
        # Also not from an answer that was on its way.
        answer(view, "1h", box: usage("1h", %{"claude" => 987_654}))
        render(view)
        state = inspect(:sys.get_state(view.pid).socket, limit: :infinity, structs: false)
        refute state =~ "987654"
      end
    end

    test "starts again when the service has crashed", %{conn: conn} do
      view = open(conn)
      select_range(view, "6h")
      old = Process.whereis(Service)
      Process.exit(old, :kill)

      wait_until(fn ->
        new = Process.whereis(Service)
        new not in [nil, old] and watched(view) == "6h"
      end)

      # The real service has no host.
      assert text(view, @drawer) =~ "No host has a token_flow address yet."
      show(view, @two)
      assert selected_range(view) == ["6h"]
    end

    defp wait_until(check, tries \\ 200) do
      cond do
        check.() -> :ok
        tries == 0 -> flunk("did not happen in time")
        true -> Process.sleep(10) && wait_until(check, tries - 1)
      end
    end

    test "says so when the service ends", %{conn: conn} do
      view = open(conn)
      answer(view, "1h", box: usage("1h", %{"claude" => 1_000}))
      monitor = :sys.get_state(view.pid).socket.private.token_usage_panel.monitor
      send(view.pid, {:DOWN, monitor, :process, {Service, node()}, :killed})
      assert text(view, @drawer) =~ "Token usage isn't available right now."
      refute has_element?(view, @chart)
    end
  end

  describe "the host" do
    test "selects whose numbers are shown", %{conn: conn} do
      view = open(conn)

      answer(view, "1h",
        box: usage("1h", %{"claude" => 1_000}),
        lap: usage("1h", %{"codex" => 100})
      )

      assert text(view, "#{@host_form} select") == "All hosts Build Box Laptop"
      assert text(view, @total) =~ "99k tokens"
      assert text(view, "#token-usage-now") =~ "↑ 171 ↓ 32 tok/s"

      select_host(view, "lap")
      assert attributes(view, "#{@host_form} option[selected]", "value") == ["lap"]
      assert text(view, @total) =~ "9k tokens"
      assert text(view, "#token-usage-now") =~ "↑ 20 ↓ 4 tok/s"
      assert text(view, @table) =~ "Codex 20 4 6k 3k 300k"
      refute text(view, @table) =~ "Claude"
      # Nothing new was asked for.
      assert watched(view) == "1h"

      select_host(view, "")
      assert text(view, @total) =~ "99k tokens"
    end

    test "goes back to all when it disappears, and isn't remembered", %{conn: conn} do
      view = open(conn, @two ++ [{"old", "Old", nil}])
      select_host(view, "lap")
      show(view, List.delete_at(@two, 1) ++ [{"old", "Old", nil}])
      assert attributes(view, "#{@host_form} option[selected]", "value") == [""]
      select_host(view, "box")
      render_hook(view, "close_panel", %{})
      render_hook(view, "open_panel", %{"panel" => "token_usage"})
      assert attributes(view, "#{@host_form} option[selected]", "value") == [""]
    end

    test "can't be selected if there is only one", %{conn: conn} do
      view = open(conn, Enum.take(@two, 1))
      refute has_element?(view, @host_form)
      show(view, @two)
      assert has_element?(view, @host_form)
    end
  end

  describe "the numbers" do
    test "are the total with its parts, a table and exact values", %{conn: conn} do
      view = open(conn)

      answer(view, "1h",
        box: usage("1h", %{"claude" => 1_234, "agy" => 0}),
        lap: usage("1h", %{"codex" => 1})
      )

      assert text(view, @total) == "Last 1h 111k tokens 74.1k new input · 37k output"
      assert has_element?(view, "#{@total} [title='111,150 tokens']")
      assert text(view, "#{@table} thead") == "Harness Now ↑ Now ↓ New input Output Cache reads"
      assert text(view, "#{@table} tbody") == "Claude 151 28 74k 37k 3.7M Codex 20 4 60 30 3k"
      assert has_element?(view, "#{@table} td[title='3,702,000']", "3.7M")
      refute has_element?(view, @notes)
    end

    test "take the present rate only from the snapshot", %{conn: conn} do
      view = open(conn)

      answer(view, "1h",
        box: usage("1h", %{"claude" => 1_000}),
        lap: usage("1h", %{"codex" => 10})
      )

      show(view, [{"box", "Build Box", nil}, {"lap", "Laptop", %{"codex" => rate(7, 1)}}])
      assert text(view, "#token-usage-now") =~ "↑ 7 ↓ 1 tok/s"
      show(view, [{"box", "Build Box", nil}, {"lap", "Laptop", nil}])
      assert text(view, "#token-usage-now") =~ "↑ – ↓ – tok/s"
      assert text(view, "#{@table} tbody") =~ "Claude – – 60k"
      refute render(view) =~ "4.3k"
    end

    test "say beside the total that something is missing", %{conn: conn} do
      view = open(conn)
      good = usage("1h", %{"claude" => 1})
      incomplete = "tokens Incomplete"

      answer(view, "1h", box: good, lap: good)
      refute text(view, @total) =~ incomplete

      for missing <- [
            {:error, :timeout},
            usage("1h", %{"claude" => 1}, importing: true),
            usage("1h", %{"claude" => 1}, store: %{state: "failing", reason: "enospc"}),
            usage("1h", %{}, readers: %{"agy" => %{state: "failing", reason: "changed"}})
          ] do
        answer(view, "1h", box: good, lap: missing)
        assert text(view, @total) =~ incomplete
        assert has_element?(view, @notes)
        # Only what is shown counts.
        select_host(view, "box")
        refute text(view, @total) =~ incomplete
        select_host(view, "")
      end
    end
  end

  test "a host that is only slow isn't a warning beside the total", %{conn: conn} do
    view = open(conn)
    answer(view, "1h", box: usage("1h", %{"claude" => 1}), lap: :pending)
    assert text(view, @total) =~ "tokens Still loading"
    answer(view, "1h", box: usage("1h", %{"claude" => 1}, importing: true), lap: :pending)
    assert text(view, @total) =~ "tokens Incomplete"
  end

  describe "the chart by model" do
    @models "#token-usage-models"
    @models_table "#token-usage-models-table"

    # Usage whose models are the same in each bar.
    defp with_models(range, models, changes \\ []) do
      {:ok, usage} = usage(range, %{"claude" => 3}, changes)

      counts = fn
        %RexWeb.TokenUsage.Counts{} = c ->
          c

        n ->
          %RexWeb.TokenUsage.Counts{input: n, cache_write: 0, cache_read: 0, output: 0}
      end

      models =
        case models do
          %{} = by_harness ->
            Map.new(by_harness, fn {harness, list} ->
              {harness, for({name, n} <- list, do: {name, counts.(n)})}
            end)

          list when is_list(list) ->
            %{"claude" => for({name, n} <- list, do: {name, counts.(n)})}
        end

      {:ok, %{usage | bars: Enum.map(usage.bars, &%{&1 | models: models})}}
    end

    test "has the models with their totals, bars and a table right below each chart", %{
      conn: conn
    } do
      view = open(conn)

      opus = %RexWeb.TokenUsage.Counts{
        input: 4_000,
        cache_write: 1_000,
        cache_read: 50_000,
        output: 1_000
      }

      answer(view, "1h", box: with_models("1h", [{"opus", opus}, {"<i>x</i>", 3_000}]))

      assert text(view, "#token-usage-models-heading") == "Usage by model"

      assert text(view, "#{@models} [data-usage-legend]") ==
               "opus 180k <i>x</i> 90k Tokens per 2 min"

      assert text(view, "#{@models_table} thead") == "Model Total New input Output Cache reads"

      assert text(view, "#{@models_table} tbody") ==
               "opus 180k 150k 30k 1.5M <i>x</i> 90k 90k 0 0"

      assert has_element?(view, "#{@models_table} td[title='180,000']", "180k")
      assert has_element?(view, "#{@models_table} td[title='1,500,000']", "1.5M")

      assert attributes(view, "#{@models_table} tbody [data-usage-series]", "data-usage-series") ==
               ["model-1", "model-2"]

      # Each table stays inside its own section, directly below its bar chart.
      assert has_element?(view, "section[aria-labelledby='token-usage-chart-heading'] #{@table}")

      assert has_element?(
               view,
               "section[aria-labelledby='token-usage-models-heading'] #{@models_table}"
             )

      order =
        attributes(
          view,
          "#token-usage-chart, #token-usage-table, #token-usage-models, #token-usage-models-table",
          "id"
        )

      assert order == [
               "token-usage-chart",
               "token-usage-table",
               "token-usage-models",
               "token-usage-models-table"
             ]

      starts = attributes(view, "#{@chart} [data-usage-bar]", "data-start")
      assert length(starts) == 30
      assert attributes(view, "#{@models} [data-usage-bar]", "data-start") == starts

      assert hd(attributes(view, "#{@models} [data-usage-bar]", "aria-label")) =~
               ": 9k tokens. opus 6k, <i>x</i> 3k. New input 8k, output 1k, cache reads 50k."

      details = hd(attributes(view, "#{@models} [data-usage-bar]", "data-details"))
      assert [["model-1", "opus", "6k"], ["model-2", _, "3k"]] = Jason.decode!(details)["rows"]

      ids = attributes(view, "#{@drawer} [id]", "id")
      assert ids == Enum.uniq(ids)
      refute has_element?(view, "#token-usage-without-models")
    end

    test "shows every model individually in both chart and table without grouping into Other", %{
      conn: conn
    } do
      view = open(conn, [hd(@two)])
      models = for i <- 1..17, do: {"m#{i}", (18 - i) * 10}
      answer(view, "1h", box: with_models("1h", models))

      legend = text(view, "#{@models} [data-usage-legend]")
      refute legend =~ "Other"
      assert legend =~ "m1 5.1k"
      assert legend =~ "m15 900"
      assert legend =~ "m16 600"
      assert legend =~ "m17 300"

      expected_series = for(i <- 1..15, do: "model-#{i}") ++ ["other", "other"]

      assert attributes(
               view,
               "#{@models} [data-usage-legend] [data-usage-series]",
               "data-usage-series"
             ) == expected_series

      assert attributes(view, "#{@models_table} tbody [data-usage-series]", "data-usage-series") ==
               expected_series

      assert text(view, "#{@models_table} tbody") =~
               "m15 900 900 0 0 m16 600 600 0 0 m17 300 300 0 0"
    end

    test "keeps colours and stays while another timeframe loads, clearing old table numbers", %{
      conn: conn
    } do
      view = open(conn, [hd(@two)])
      answer(view, "1h", box: with_models("1h", [{"opus", 2}, {"haiku", 1}]))
      assert text(view, "#{@models_table} tbody") == "opus 60 60 0 0 haiku 30 30 0 0"

      select_range(view, "24h")
      assert has_element?(view, "#{@models}[data-range='1h'] [inert] [data-usage-bar]")
      assert text(view, "#{@models_table} tbody") == "opus – – – – haiku – – – –"

      answer(view, "24h", box: with_models("24h", [{"haiku", 5}, {"new", 1}]))
      assert has_element?(view, "#{@models}[data-range='24h']")

      assert attributes(
               view,
               "#{@models} [data-usage-legend] [data-usage-series]",
               "data-usage-series"
             ) ==
               ["model-2", "model-3"]

      assert attributes(view, "#{@models_table} tbody [data-usage-series]", "data-usage-series") ==
               ["model-2", "model-3"]

      assert text(view, "#{@models_table} tbody") == "haiku 120 120 0 0 new 24 24 0 0"
    end

    test "marks model rows of a failing harness incomplete and hides zeros", %{conn: conn} do
      view = open(conn, [hd(@two)])

      readers = %{
        "claude" => %{state: "failing", reason: "unexpected_format"},
        "codex" => %{state: "ok"}
      }

      answer(view, "1h",
        box:
          with_models("1h", %{"claude" => [{"opus", 2}], "codex" => [{"gpt", 1}]},
            readers: readers
          )
      )

      assert text(view, "#{@models_table} tbody") ==
               "opus incomplete 60 60 – – gpt 30 30 0 0"
    end

    test "is left out for a token_flow that is too old, which is said", %{conn: conn} do
      view = open(conn)
      answer(view, "1h", box: with_models("1h", [{"opus", 2}]), lap: usage("1h", %{"codex" => 1}))
      assert has_element?(view, @models)
      assert has_element?(view, @models_table)
      assert text(view, "#token-usage-without-models") =~ "Update token_flow on Laptop to see"

      answer(view, "1h", box: usage("1h", %{"claude" => 1}), lap: usage("1h", %{"codex" => 1}))
      refute has_element?(view, @models)
      refute has_element?(view, @models_table)
      assert text(view, "#token-usage-without-models") =~ "on Build Box, Laptop to see"

      # Without any usage there is nothing to miss.
      answer(view, "1h", box: usage("1h", %{"claude" => 0}), lap: usage("1h", %{}))
      refute has_element?(view, @models_table)
      refute has_element?(view, "#token-usage-without-models")
    end
  end

  describe "the chart" do
    test "has a legend, one unit, UTC times and a summary of each bar", %{conn: conn} do
      view = open(conn)

      answer(view, "1h",
        box: usage("1h", %{"claude" => 1_000, "codex" => 100}),
        lap: usage("1h", %{})
      )

      assert text(view, "#{@chart} [data-usage-legend]") == "Claude Codex Tokens per 2 min"
      assert length(attributes(view, "[data-usage-bar]", "id")) == 30
      # One tab stop.
      assert Enum.frequencies(attributes(view, "[data-usage-bar]", "tabindex")) == %{
               "-1" => 29,
               "0" => 1
             }

      assert length(attributes(view, "[data-usage-bar] [data-usage-series]", "data-usage-series")) ==
               60

      labels = attributes(view, "[data-usage-bar]", "aria-label")

      assert hd(labels) =~
               ~r/^\d\d:\d\d – \d\d:\d\d UTC: 3\.3k tokens\. Claude 3k, Codex 300\. New input 2\.2k, output 1\.1k, cache reads 110k\.$/

      assert List.last(labels) =~ ~r/ UTC, so far: 3\.3k tokens\./
      assert [_, _] = attributes(view, "#{@chart} time[data-usage-time='minute']", "datetime")
      assert text(view, "#{@chart} [data-usage-axis]") =~ ~r/^\d\d:\d\d UTC \d\d:\d\d UTC now$/

      details = view |> attributes("[data-usage-bar]", "data-details") |> hd() |> Jason.decode!()

      assert details == %{
               "rows" => [["claude", "Claude", "3k"], ["codex", "Codex", "300"]],
               "total" => "3.3k",
               "input" => "2.2k",
               "output" => "1.1k",
               "cache_read" => "110k",
               "so_far" => false
             }
    end

    test "follows UTC from 7 days on, and says so", %{conn: conn} do
      view = open(conn)

      for {range, unit, span} <- [
            {"7d", "Tokens per 6 hours", ~r/^[A-Z][a-z]{2} \d+, \d\d:00 – \d\d:00 UTC$/},
            {"30d", "Tokens per day", ~r/^[A-Z][a-z]{2} \d+$/},
            {"1y", "Tokens per week", ~r/^[A-Z][a-z]{2} \d+ – [A-Z][a-z]{2} \d+, \d{4}$/}
          ] do
        select_range(view, range)
        answer(view, range, box: usage(range, %{"claude" => 1}), lap: usage(range, %{}))
        assert text(view, "#{@chart} [data-usage-legend]") =~ unit
        assert text(view, @chart) =~ "UTC days"
        # The hook changes only those that have a kind.
        refute has_element?(view, "#{@chart} [data-usage-time]")
        for text <- attributes(view, "[data-usage-bar]", "data-span"), do: assert(text =~ span)
      end

      select_range(view, "24h")
      answer(view, "24h", box: usage("24h", %{"claude" => 1}), lap: usage("24h", %{}))
      refute text(view, @chart) =~ "UTC days"
      assert text(view, "#{@chart} [data-usage-legend]") =~ "Tokens per hour"
    end

    test "shows unknown harnesses by their names", %{conn: conn} do
      view = open(conn)
      box = usage("1h", %{"claude" => 5, "newbie" => 3, "zed" => 2})
      answer(view, "1h", box: box, lap: usage("1h", %{}))
      assert text(view, "#{@chart} [data-usage-legend]") =~ "Claude Other (newbie, zed)"

      assert hd(attributes(view, "[data-usage-bar]", "aria-label")) =~
               "Claude 15, newbie 9, zed 6."

      assert text(view, @table) =~ "newbie"
      answer(view, "1h", box: usage("1h", %{"newbie" => 3}), lap: usage("1h", %{}))
      assert text(view, "#{@chart} [data-usage-legend]") =~ ~r/^newbie Tokens/
    end

    test "is replaced by words if there is nothing to draw", %{conn: conn} do
      view = open(conn)
      answer(view, "1h", box: usage("1h", %{"claude" => 0}), lap: usage("1h", %{}))
      assert text(view, @chart) == "No usage in this timeframe."
      assert text(view, @total) =~ "Last 1h 0 tokens"
      # Claude still has a rate.
      assert text(view, "#{@table} tbody") == "Claude 151 28 0 0 0 Codex 20 4 0 0 0"

      show(view, [{"box", "Build Box", nil}, {"lap", "Laptop", nil}])
      refute has_element?(view, @table)

      answer(view, "1h", box: {:error, :unreachable}, lap: {:error, :timeout})
      assert text(view, @chart) == "No numbers right now. The notes below say why."
      assert text(view, @total) =~ "Last 1h – tokens"
    end
  end

  describe "the notes" do
    test "say in plain words what is missing", %{conn: conn} do
      view = open(conn)
      good = usage("1h", %{"claude" => 1})
      harness = %{"claude" => 1}

      for {result, note} <- [
            {{:error, :unreachable}, "Build Box doesn't answer, so its usage is missing."},
            {{:error, :timeout}, "Build Box doesn't answer, so its usage is missing."},
            {{:error, :unavailable},
             "token_flow on Build Box isn't ready or isn't running, so its usage is missing."},
            {{:error, :tls},
             "The certificate of Build Box isn't trusted, so its usage is missing."},
            {{:error, :not_token_flow},
             "Something other than token_flow answers for Build Box, so its usage is missing."},
            {{:error, :unauthorized},
             "token_flow on Build Box refuses the token. Enter it again in Hosts & Activity."},
            {{:error, :token_unreadable},
             "The saved token of Build Box can't be read any more. Enter it again in Hosts & Activity."},
            {:pending, "Still waiting for the usage of Build Box."},
            {usage("1h", harness, importing: true), "Build Box is still importing older usage."},
            {usage("1h", harness, store: %{state: "failing", reason: "enospc"}),
             "token_flow on Build Box can't store new counts (disk full)."},
            {usage("1h", harness,
               readers: %{"agy" => %{state: "failing", reason: "unexpected_format"}}
             ), "AGY on Build Box can't be read (unexpected format)."}
          ] do
        answer(view, "1h", box: result, lap: good)
        assert text(view, "#{@notes} ul") == note

        button? = has_element?(view, "#{@notes} button[phx-value-panel='activity']")
        assert button? == String.contains?(note, "Hosts &")
      end
    end

    test "a reader that fails never looks like zero", %{conn: conn} do
      rates = %{"claude" => rate(151, 28), "agy" => rate(0, 0)}
      view = open(conn, [{"box", "Build Box", rates}])
      readers = %{"agy" => %{state: "failing", reason: "unexpected_format"}}
      answer(view, "1h", box: usage("1h", %{"claude" => 1, "agy" => 0}, readers: readers))

      assert text(view, "#{@table} tbody") ==
               "Claude 151 28 60 30 3k AGY incomplete – – – – –"

      assert text(view, "#{@chart} [data-usage-legend]") =~ ~r/^Claude Tokens/
      refute hd(attributes(view, "[data-usage-bar]", "aria-label")) =~ "AGY"
      assert hd(attributes(view, "[data-usage-bar]", "aria-label")) =~ ": 3 tokens. Claude 3. "

      # What was counted before is still shown.
      show(view, [{"box", "Build Box", %{rates | "agy" => rate(3, 0)}}])
      answer(view, "1h", box: usage("1h", %{"claude" => 1, "agy" => 2}, readers: readers))
      assert text(view, "#{@table} tbody") =~ "AGY incomplete 3 – 120 60 6k"
    end

    test "nor do the numbers at the top, if nothing else was used", %{conn: conn} do
      view = open(conn, [{"box", "Build Box", %{"agy" => rate(0, 0)}}])
      readers = %{"agy" => %{state: "failing", reason: "unexpected_format"}}
      answer(view, "1h", box: usage("1h", %{"agy" => 0}, readers: readers))
      assert text(view, "#token-usage-now") =~ "↑ – ↓ – tok/s"
      assert text(view, @total) == "Last 1h – tokens Incomplete – new input · – output"
      assert text(view, @chart) == "No numbers right now. The notes below say why."
    end

    test "nor does an empty bar, for the tooltip and for screen readers", %{conn: conn} do
      view = open(conn, [{"box", "Build Box", nil}, {"lap", "Laptop", nil}])
      {:ok, laptop} = usage("1h", %{"claude" => 1})
      [first | bars] = laptop.bars
      laptop = {:ok, %{laptop | bars: [%{first | harnesses: %{}} | bars]}}
      failing = %{"agy" => %{state: "failing", reason: "unexpected_format"}}

      empty = fn ->
        [label | _] = attributes(view, "[data-usage-bar]", "aria-label")
        [details | _] = attributes(view, "[data-usage-bar]", "data-details")
        details = Jason.decode!(details)
        assert details["rows"] == []
        [_, summary] = String.split(label, "UTC: ")
        {summary, Enum.map(~w(total input output cache_read), &details[&1])}
      end

      answer(view, "1h", box: usage("1h", %{}, readers: failing), lap: laptop)

      assert empty.() ==
               {"– tokens. New input –, output –, cache reads –.", ["–", "–", "–", "–"]}

      # The reader fails on the other host, which isn't shown.
      select_host(view, "lap")

      assert empty.() ==
               {"0 tokens. New input 0, output 0, cache reads 0.", ["0", "0", "0", "0"]}
    end

    test "the present rate follows the readers of now, also before any usage", %{conn: conn} do
      view = open(conn, [])
      hosts = snapshot([{"box", "Build Box", %{"agy" => rate(0, 0)}}])
      hosts = %{hosts | hosts: Enum.map(hosts.hosts, &Map.put(&1, :failing_readers, ["agy"]))}
      send(view.pid, {:token_usage_snapshot, Service.expire(hosts, -(2 ** 62))})

      assert text(view, "#token-usage-now") =~ "↑ – ↓ – tok/s"
      assert text(view, "#{@table} tbody") == "AGY incomplete – – – – –"
    end

    test "a host is only missing if no other one with its URL answers", %{conn: conn} do
      rates = %{"claude" => rate(1, 1)}
      view = open(conn, [])
      hosts = snapshot([{"a", "A", rates}, {"b", "B", rates}, {"c", "C", rates}])
      twin = fn host -> if host.id == "b", do: %{host | same_as: "a"}, else: host end
      hosts = %{hosts | hosts: Enum.map(hosts.hosts, twin)}
      send(view.pid, {:token_usage_snapshot, hosts})

      good = usage("1h", %{"claude" => 1})
      answer(view, "1h", a: good, b: {:error, :timeout}, c: {:error, :unreachable})

      assert text(view, "#{@notes} ul") ==
               "B doesn't answer. C doesn't answer, so its usage is missing."

      # Only C lacks something, and it is just slow.
      answer(view, "1h", a: good, b: {:error, :timeout}, c: :pending)
      assert text(view, @total) =~ "Still loading"

      answer(view, "1h", a: {:error, :tls}, b: {:error, :timeout}, c: good)

      assert text(view, "#{@notes} ul") ==
               "The certificate of A isn't trusted, so its usage is missing. " <>
                 "B doesn't answer, so its usage is missing."
    end

    test "name all hosts whose clocks differ in one line", %{conn: conn} do
      view = open(conn)
      {:ok, late} = usage("1h", %{"claude" => 1})
      shift = fn bar -> %{bar | start: bar.start - 7_200} end

      late = %{
        late
        | from: late.from - 7_200,
          to: late.to - 7_200,
          bars: Enum.map(late.bars, shift)
      }

      answer(view, "1h", box: usage("1h", %{"claude" => 1}), lap: {:ok, late})

      assert text(view, "#{@notes} ul") ==
               "The clocks of Build Box and Laptop differ, so the chart may leave out some of their usage."

      assert has_element?(view, "[data-usage-bar]")
      refute text(view, @total) =~ "Incomplete"
    end
  end

  test "new numbers don't send the terminals again, and equal ones nothing", %{conn: conn} do
    view = open(conn)
    result = [box: usage("1h", %{"claude" => 1_000}), lap: usage("1h", %{"codex" => 10})]
    answer(view, "1h", result)
    assert has_element?(view, "[id^='pane-frame-']")

    {_, _, proxy} = view.proxy
    :erlang.trace(proxy, true, [:receive])
    answer(view, "1h", result)
    :sys.get_state(view.pid)
    refute_receive {:trace, _, :receive, %{event: "diff"}}, 50

    answer(view, "1h", box: usage("1h", %{"claude" => 2_000}), lap: usage("1h", %{"codex" => 10}))
    assert_receive {:trace, _, :receive, %{event: "diff", payload: diff}}
    :erlang.trace(proxy, false, [:receive])
    diff = inspect(diff, limit: :infinity, printable_limit: :infinity)
    assert diff =~ "so_far"
    # The dynamic part of a pane, as a diff has no static markup.
    refute diff =~ "block:fake-term"
  end
end
