defmodule RexWebWeb.TokenUsageRateTest do
  use RexWebWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias RexWeb.{Auth, FakeTokenFlow, HostRegistry}
  alias RexWeb.TokenUsage.{Secret, Service}

  @ids ["rate-a", "rate-b", "rate-c"]
  @button "#open-token-usage"
  @drawer "#token-usage-drawer"
  @no_rates "Token usage: no rates yet. Open details."

  setup %{conn: conn} do
    password = "usage-rate-#{System.unique_integer([:positive])}"
    previous = Application.get_env(:rex_web, :operator_password_hash)
    Application.put_env(:rex_web, :operator_password_hash, Auth.hash_password(password))

    on_exit(fn ->
      Application.put_env(:rex_web, :operator_password_hash, previous)
      Enum.each(@ids, &HostRegistry.remove_profile/1)
    end)

    flush_token_usage()

    conn =
      %{conn | host: "127.0.0.1"}
      |> post("/login", %{"username" => "operator", "password" => password})

    %{conn: %{recycle(conn) | host: "127.0.0.1"}}
  end

  defp open(conn) do
    {:ok, view, _} = live(conn, "/")
    view
  end

  defp save_host(id, url, token \\ String.duplicate("t", 40)) do
    attrs = %{id: id, name: id, kind: :local_unix, socket_path: "/tmp/#{id}.sock"}
    {:ok, _} = HostRegistry.save_host(attrs, nil, %{url: url, token: token})
  end

  # In tests the service asks nobody by itself.
  defp ask_hosts do
    config = :sys.get_state(Service).config
    on_exit(fn -> :sys.replace_state(Service, &%{&1 | config: config}) end)
    config = %{config | interval_ms: 50, broadcast_ms: 20}
    :sys.replace_state(Service, &%{&1 | config: config})
  end

  defp host(id, rates, expires_in \\ 30_000) do
    until = rates && System.monotonic_time(:millisecond) + expires_in

    %{
      id: id,
      name: id,
      state: :pending,
      rates: rates && %{"claude" => rates},
      rates_until: until,
      failing_readers: [],
      same_as: nil
    }
  end

  defp snapshot(hosts) do
    # Puts the sums together as the service does, and drops nothing.
    Service.expire(%{configured?: true, rates: nil, expires_at: nil, hosts: hosts}, -(2 ** 62))
  end

  defp show(view, hosts), do: send(view.pid, {:token_usage_snapshot, snapshot(hosts)})

  defp rate(input, output), do: %{input: input / 1, output: output / 1}

  defp shown(view, selector \\ @button) do
    view
    |> element(selector)
    |> render()
    # What only screen readers get isn't shown.
    |> String.replace(~r{<span class="sr-only">[^<]*</span>}, "")
    # The test view drops the spaces between elements.
    |> String.replace("</", " </")
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  defp name(view) do
    button = view |> element(@button) |> render() |> LazyHTML.from_fragment()
    [name] = LazyHTML.attribute(button, "aria-label")
    assert LazyHTML.attribute(button, "title") == [name]
    name
  end

  defp eventually(check, tries \\ 200) do
    cond do
      check.() ->
        :ok

      tries == 0 ->
        flunk("did not happen in time")

      true ->
        Process.sleep(20)
        eventually(check, tries - 1)
    end
  end

  defp timer(view), do: :sys.get_state(view.pid).socket.private.token_usage.timer

  describe "the button" do
    test "shows the sum over the hosts that answer, until all settings are gone", %{conn: conn} do
      ask_hosts()

      for {id, rates} <- [
            {"rate-a", %{"claude" => rate(151.2, 28.5)}},
            {"rate-b", %{"codex" => rate(19.75, 3.5)}}
          ] do
        fake = start_supervised!(FakeTokenFlow, id: id)
        FakeTokenFlow.reply(fake, :now, FakeTokenFlow.now(rates: rates))
        settings = FakeTokenFlow.settings(fake)
        save_host(id, settings.url, Secret.reveal(settings.token))
      end

      failing = start_supervised!(FakeTokenFlow, id: "rate-c")
      save_host("rate-c", FakeTokenFlow.url(failing))

      view = open(conn)
      eventually(fn -> shown(view) == "↑ 171 ↓ 32 tok/s" end)
      assert name(view) == "Token usage: 171 tokens per second in, 32 out. Open details."

      # Removing a host takes effect without a reload.
      HostRegistry.remove_profile("rate-a")
      eventually(fn -> shown(view) == "↑ 20 ↓ 3.5 tok/s" end)
      HostRegistry.remove_profile("rate-b")
      eventually(fn -> shown(view) == "↑ – ↓ – tok/s" end)
      HostRegistry.remove_profile("rate-c")
      eventually(fn -> not has_element?(view, @button) end)
    end

    test "is there only while a host is configured", %{conn: conn} do
      view = open(conn)
      refute has_element?(view, @button)
      show(view, [host("rate-a", nil)])
      assert shown(view) == "↑ – ↓ – tok/s"
      assert name(view) == @no_rates
      send(view.pid, {:token_usage_snapshot, %{snapshot([]) | configured?: false}})
      refute has_element?(view, @button)
    end

    test "has a dash for a zero while a reader fails", %{conn: conn} do
      view = open(conn)
      failing = fn rates -> Map.put(host("rate-a", rates), :failing_readers, ["agy"]) end
      show(view, [failing.(rate(0, 0))])
      assert shown(view) == "↑ – ↓ – tok/s"

      assert name(view) ==
               "Token usage: unknown tokens per second in, unknown out. Open details."

      # Another host's numbers are still numbers, and only a zero is hidden.
      show(view, [failing.(rate(0, 0)), host("rate-b", rate(5, 0))])
      assert shown(view) == "↑ 5 ↓ – tok/s"
      show(view, [host("rate-a", rate(0, 0))])
      assert shown(view) == "↑ 0 ↓ 0 tok/s"
    end

    test "keeps a zero if the reader fails on a host that isn't counted", %{conn: conn} do
      view = open(conn)
      failing = %{host("rate-b", rate(0, 0)) | failing_readers: ["agy"]}
      show(view, [host("rate-a", rate(0, 0)), %{failing | same_as: "rate-a"}])
      assert shown(view) == "↑ 0 ↓ 0 tok/s"

      # With a URL of its own it counts.
      show(view, [host("rate-a", rate(0, 0)), failing])
      assert shown(view) == "↑ – ↓ – tok/s"
    end

    test "is quiet for screen readers, and shortens large numbers", %{conn: conn} do
      view = open(conn)
      show(view, [host("rate-a", rate(12_400, 0.01))])
      assert shown(view) == "↑ 12.4k ↓ <0.1 tok/s"
      assert name(view) == "Token usage: 12.4k tokens per second in, <0.1 out. Open details."
      assert has_element?(view, "#{@button} [aria-hidden='true']", "↑")
      assert has_element?(view, "#{@button} [aria-hidden='true']", "↓")
      refute has_element?(view, "#{@button}[aria-live], #{@button} [aria-live]")
      refute has_element?(view, "#{@button}[role], #{@button} [role]")
      # Directly left of "Custom scripts".
      assert has_element?(view, "#{@button} + #open-custom-scripts")
    end
  end

  describe "beside the activity pills" do
    # Both pills need the most space, so the button goes first where it is narrow.
    test "the button and its unit show only where there is space" do
      now = %{input: "12.4k", output: "12.4k"}

      for {pills, button, unit} <- [
            {0, "hidden sm:inline-flex", "hidden md:inline"},
            {1, "hidden md:inline-flex", "hidden xl:inline"},
            {2, "hidden min-[850px]:max-lg:inline-flex xl:inline-flex", "hidden xl:inline"}
          ] do
        html =
          (&RexWebWeb.TokenUsageDrawer.token_usage_button/1)
          |> render_component(now: now, pills: pills)
          |> LazyHTML.from_fragment()

        [classes] = html |> LazyHTML.query("button") |> LazyHTML.attribute("class")
        assert String.ends_with?(classes, " " <> button)
        assert classes |> String.split() |> Enum.count(&(&1 =~ "hidden")) == 1

        assert html |> LazyHTML.query("button > span:last-child") |> LazyHTML.attribute("class") ==
                 [unit]
      end
    end
  end

  describe "while the service is down" do
    @unknown %{configured?: :unknown, rates: nil, expires_at: nil, hosts: []}

    test "there are dashes, and nobody is told to add an address", %{conn: conn} do
      view = open(conn)
      send(view.pid, {:token_usage_snapshot, @unknown})
      assert shown(view) == "↑ – ↓ – tok/s"
      assert name(view) == @no_rates
      view |> element(@button) |> render_click()
      assert shown(view, @drawer) =~ "Token usage isn't available right now."
      refute shown(view, @drawer) =~ "token_flow address"
      refute has_element?(view, "#{@drawer} button[phx-value-panel='activity']")

      # It is back, and has no host.
      send(view.pid, :token_usage_started)
      assert shown(view, @drawer) =~ "No host has a token_flow address yet."
    end
  end

  describe "old rates" do
    test "go by themselves, one host after the other", %{conn: conn} do
      view = open(conn)
      show(view, [host("rate-a", rate(100, 10), 250), host("rate-b", rate(20, 3), 600)])
      assert shown(view) == "↑ 120 ↓ 13 tok/s"
      eventually(fn -> shown(view) == "↑ 20 ↓ 3 tok/s" end)
      eventually(fn -> shown(view) == "↑ – ↓ – tok/s" end)
      assert timer(view) == nil
    end

    test "have one timer, which each snapshot replaces", %{conn: conn} do
      view = open(conn)
      show(view, [host("rate-a", rate(1, 1), 200)])
      render(view)
      first = timer(view)
      show(view, [host("rate-a", rate(1, 1), 60_000)])
      render(view)
      assert Process.read_timer(first) == false
      assert Process.read_timer(timer(view)) > 50_000

      # One that was already on its way does no harm.
      send(view.pid, :expire_token_usage)
      assert shown(view) == "↑ 1 ↓ 1 tok/s"
      assert Process.read_timer(timer(view)) > 50_000
    end

    test "are replaced when the service starts again", %{conn: conn} do
      view = open(conn)
      show(view, [host("rate-a", rate(1, 1))])
      assert has_element?(view, @button)
      send(view.pid, :token_usage_started)
      # Nothing is configured in the service.
      refute has_element?(view, @button)
      assert timer(view) == nil
    end
  end

  describe "a new rate" do
    test "sends only the numbers, and nothing if they look the same", %{conn: conn} do
      view = open(conn)
      eventually(fn -> has_element?(view, "[id^='pane-frame-']") end)
      show(view, [host("rate-a", rate(171, 32))])
      assert has_element?(view, @button)

      {_, _, proxy} = view.proxy
      :erlang.trace(proxy, true, [:receive])
      show(view, [host("rate-a", rate(171.2, 32.1))])
      :sys.get_state(view.pid)
      refute_receive {:trace, _, :receive, %{event: "diff"}}, 50

      show(view, [host("rate-a", rate(180, 32))])
      assert_receive {:trace, _, :receive, %{event: "diff", payload: diff}}
      :erlang.trace(proxy, false, [:receive])
      diff = inspect(diff, limit: :infinity, printable_limit: :infinity)
      assert diff =~ "180"
      assert byte_size(diff) < 400, diff
    end

    test "still lets everything else follow", %{conn: conn} do
      view = open(conn)
      eventually(fn -> has_element?(view, "[id^='pane-frame-']") end)
      show(view, [host("rate-a", rate(171, 32))])
      render_hook(view, "open_panel", %{"panel" => "token_usage"})
      show(view, [host("rate-a", rate(180, 32))])
      assert shown(view, @drawer) =~ "↑ 180"
      assert has_element?(view, "#rexweb-workspace[data-overlay='token-usage-drawer']")
      render_hook(view, "close_panel", %{})
      refute has_element?(view, "#rexweb-workspace[data-overlay]")
    end
  end

  describe "the drawer" do
    test "opens with the button and closes", %{conn: conn} do
      view = open(conn)
      show(view, [host("rate-a", rate(171, 32))])
      view |> element(@button) |> render_click()

      assert has_element?(
               view,
               "#{@drawer}[role='dialog'][aria-modal='true'][data-dismiss-event='close_panel']"
             )

      assert has_element?(view, "#rexweb-workspace[data-overlay='token-usage-drawer']")
      assert shown(view, @drawer) =~ "Now (last minute) ↑ 171 ↓ 32 tok/s"
      show(view, [host("rate-a", nil)])
      assert shown(view, @drawer) =~ "↑ – ↓ –"

      view |> element("#{@drawer} button[data-overlay-focus]", "Close") |> render_click()
      refute has_element?(view, @drawer)
    end

    test "opens from the palette, and says where to enter an address", %{conn: conn} do
      view = open(conn)
      render_hook(view, "palette_open", %{})
      assert render(view) =~ "Open Token Usage"
      render_hook(view, "dispatch_action", %{"action_id" => "workspace.token_usage"})
      refute has_element?(view, "#command-palette-dialog")

      assert shown(view, @drawer) =~
               "No host has a token_flow address yet. Add one in Hosts & Activity."

      refute shown(view, @drawer) =~ "Now"
      view |> element("#{@drawer} button[phx-value-panel='activity']") |> render_click()
      refute has_element?(view, @drawer)
      assert has_element?(view, "#activity-hosts-drawer")
    end

    test "is the only new panel that a browser can ask for", %{conn: conn} do
      view = open(conn)

      for params <- [
            %{"panel" => "token_usage_form"},
            %{"panel" => "Elixir.RexWeb.TokenUsage.Service"},
            %{"panel" => ""},
            %{"panel" => nil},
            %{"panel" => ["token_usage"]},
            %{"panel" => %{"token_usage" => "token_usage"}},
            %{}
          ] do
        render_hook(view, "open_panel", params)
        refute has_element?(view, "[role='dialog']")
      end

      render_hook(view, "open_panel", %{"panel" => "token_usage"})
      assert has_element?(view, @drawer)
    end
  end
end
