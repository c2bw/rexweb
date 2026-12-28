defmodule RexWebWeb.HostTokenUsageTest do
  use RexWebWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias RexWeb.{Auth, FakeTokenFlow, HostRegistry, TerminalBridge}
  alias RexWeb.TokenUsage.{Secret, Service, Settings}

  @id "usage-box"
  @url "http://build.lan:4100"
  @token "typed-token-0123456789-0123456789-0123456789"
  @saved_token "saved-token-0123456789-0123456789-0123456789"
  @form "#host-profile-form"
  @url_field "[data-testid='host-input-token-flow-url']"
  @token_field "[data-testid='host-input-token-flow-token']"
  @remove_field "[data-testid='host-input-token-flow-remove']"
  @test_button "[data-testid='test-token-flow-btn']"
  @result "[data-testid='token-flow-test-result']"
  @url_error "#host-token-flow-url-error"
  @token_note "#host-token-flow-token-note"

  setup %{conn: conn} do
    password = "usage-form-#{System.unique_integer([:positive])}"
    previous = Application.get_env(:rex_web, :operator_password_hash)
    Application.put_env(:rex_web, :operator_password_hash, Auth.hash_password(password))

    on_exit(fn ->
      Application.put_env(:rex_web, :operator_password_hash, previous)
      HostRegistry.remove_profile(@id)
    end)

    conn =
      %{conn | host: "127.0.0.1"}
      |> post("/login", %{"username" => "operator", "password" => password})

    {:ok, view, _} = live(%{recycle(conn) | host: "127.0.0.1"}, "/")
    render_hook(view, "open_panel", %{"panel" => "activity"})
    %{view: view}
  end

  defp save_host(url \\ nil, token \\ @saved_token) do
    usage = url && %{url: url, token: token}
    attrs = %{id: @id, name: "Box", kind: :local_unix, socket_path: "/tmp/box.sock"}
    {:ok, profile} = HostRegistry.save_host(attrs, nil, usage)
    profile
  end

  # Settings as after a change of SECRET_KEY_BASE.
  defp make_unreadable do
    :sys.replace_state(HostRegistry, &put_in(&1.saved_usage[@id].token, nil))
  end

  defp set_in_file(url) do
    settings = %Settings{
      host_id: @id,
      url: url,
      token: Secret.wrap(@saved_token),
      source: :file
    }

    :sys.replace_state(HostRegistry, &put_in(&1.file_usage[@id], settings))
  end

  defp edit(view), do: render_hook(view, "open_edit_host_form", %{"host_id" => @id})
  defp add(view), do: render_hook(view, "open_add_host_form", %{})

  defp change(view, fields, target),
    do: view |> form(@form, host: fields) |> render_change(%{"_target" => ["host", target]})

  defp save(view, fields), do: view |> form(@form, host: fields) |> render_submit()

  defp start_test(view, fields),
    do: view |> form(@form, host: fields) |> put_submitter(@test_button) |> render_submit()

  defp test_settings(view, fields) do
    start_test(view, fields)
    render_async(view, 5_000)
    view |> element(@result) |> render() |> text()
  end

  defp text(html),
    do: html |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.split() |> Enum.join(" ")

  defp shown(view, selector), do: view |> element(selector) |> render() |> text()

  defp usage, do: HostRegistry.token_usage_public(@id)

  defp saved_token do
    %Settings{token: token} = HostRegistry.token_usage(@id)
    Secret.reveal(token)
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  # Neither the page nor the state of the LiveView may know the token.
  defp refute_token(view, token \\ @token) do
    refute render(view) =~ token
    refute has_element?(view, @token_field <> "[value]")

    refute inspect(assigns(view), limit: :infinity, printable_limit: :infinity, structs: false) =~
             token
  end

  # The same id would let the browser keep what was typed.
  defp token_field_id(view) do
    [id] =
      view
      |> element(@token_field)
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("id")

    assert has_element?(view, "##{id}-keep[phx-update='ignore'] ##{id}")
    id
  end

  describe "the fields" do
    test "are there for every kind of host, for adding and editing", %{view: view} do
      add(view)

      for kind <- ["bridge", "local_unix", "ssh"] do
        change(view, %{kind: kind}, "kind")
        assert has_element?(view, "label", "token_flow URL")
        assert has_element?(view, "#{@url_field}[placeholder='http://build.lan:4100']")
        assert has_element?(view, "#{@token_field}[type='password'][autocomplete='new-password']")

        # Else a password manager could fill in the operator's password as the token.
        for field <- [@url_field, @token_field] do
          assert has_element?(
                   view,
                   field <> "[data-1p-ignore][data-lpignore='true'][data-bwignore]"
                 )
        end

        assert has_element?(view, @test_button)
        refute has_element?(view, @remove_field)
      end

      save_host(@url)
      html = edit(view)
      assert html =~ "saved — leave blank to keep"
      assert has_element?(view, "#{@url_field}[value='#{@url}']")
      assert has_element?(view, @remove_field)
      refute_token(view, @saved_token)
    end

    test "Enter saves instead of testing", %{view: view} do
      add(view)

      buttons =
        view
        |> element(@form)
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("button[type='submit']")

      assert ["" | _] =
               Enum.map(buttons, &(&1 |> LazyHTML.attribute("name") |> Enum.join()))
    end

    test "warn about http, except to this machine", %{view: view} do
      add(view)
      warning = "Without HTTPS the token crosses the network unencrypted."

      for {url, warn?} <- [
            {"http://build.lan:4100", true},
            {" HTTP://10.0.0.5", true},
            {"http://127.0.0.1.evil.example", true},
            {"http://[fd00::1]:4100", true},
            {"https://build.lan", false},
            {"http://localhost:4100", false},
            {"http://127.0.0.2:4100", false},
            {"http://[::1]:4100", false},
            {"http://", false},
            {"nonsense", false},
            {"", false}
          ] do
        assert change(view, %{token_flow_url: url}, "token_flow_url") =~ warning == warn?, url
      end
    end

    test "are read-only for settings from the hosts config file", %{view: view} do
      fake = start_supervised!(FakeTokenFlow, id: :file)
      save_host()

      settings = %{FakeTokenFlow.settings(fake, @id) | source: :file}
      :sys.replace_state(HostRegistry, &put_in(&1.file_usage[@id], settings))
      edit(view)

      assert render(view) =~ "Set in the hosts config file"
      assert has_element?(view, "#{@url_field}[readonly]")
      refute has_element?(view, @token_field)
      refute has_element?(view, @remove_field)
      assert test_settings(view, %{}) == "✓ Claude, Codex · AGY not found"

      save(view, %{name: "Renamed"})
      assert {:ok, %{name: "Renamed"}} = HostRegistry.fetch(@id)
      assert usage() == %{url: settings.url, token: :saved, source: :file}
    end

    test "a forged change of settings from the config file is refused", %{view: view} do
      save_host()
      set_in_file(@url)
      edit(view)

      render_hook(view, "save_host_profile", %{
        "host" => %{"name" => "New", "token_flow_url" => "http://evil.example"}
      })

      assert {:ok, %{name: "Box"}} = HostRegistry.fetch(@id)
      assert usage().url == @url
    end
  end

  describe "typing" do
    test "keeps the URL and Remove, and never sends the token back", %{view: view} do
      save_host(@url)
      edit(view)
      id = token_field_id(view)

      fields = %{
        name: "New",
        token_flow_url: "http://other.lan",
        token_flow_token: @token,
        token_flow_remove: "true"
      }

      change(view, fields, "name")
      refute_token(view)
      assert has_element?(view, "#{@url_field}[value='http://other.lan']")
      assert has_element?(view, "#{@remove_field}[checked]")
      assert token_field_id(view) == id
    end

    test "another kind of host empties the token and says so", %{view: view} do
      add(view)
      id = token_field_id(view)
      change(view, %{kind: "bridge"}, "kind")
      assert token_field_id(view) == id
      assert shown(view, @token_note) == ""

      change(view, %{kind: "local_unix", token_flow_token: @token}, "kind")
      new_id = token_field_id(view)
      assert new_id != id
      assert shown(view, @token_note) == "Enter the token again."
      assert has_element?(view, "#{@token_field}[aria-describedby='host-token-flow-token-note']")
      refute_token(view)

      change(view, %{name: "x"}, "name")
      assert shown(view, @token_note) == "Enter the token again."
      change(view, %{token_flow_token: @token}, "token_flow_token")
      assert shown(view, @token_note) == ""
      assert token_field_id(view) == new_id
    end

    test "each opened form has an empty field of its own", %{view: view} do
      save_host(@url)
      add(view)
      id = token_field_id(view)
      edit(view)
      assert token_field_id(view) != id
    end
  end

  describe "saving" do
    test "adds a host with its settings", %{view: view} do
      add(view)
      change(view, %{kind: "local_unix"}, "kind")

      html =
        save(view, %{id: @id, name: "Box", token_flow_url: @url, token_flow_token: @token})

      assert html =~ "Saved host &#39;Box&#39;."
      refute has_element?(view, @form)
      assert usage() == %{url: @url, token: :saved, source: :saved}
      assert saved_token() == @token
      refute_token(view)
    end

    test "does nothing while no form is open", %{view: view} do
      save_host(@url)
      edit(view)
      # Another tab removes the host while this tab's save is on its way.
      :ok = HostRegistry.remove_profile(@id)
      refute has_element?(view, @form)
      before = render(view)

      host = %{
        "id" => @id,
        "name" => "Box",
        "kind" => "local_unix",
        "socket_path" => "/tmp/box.sock",
        "token_flow_url" => @url,
        "token_flow_token" => @token
      }

      for params <- [%{"host" => host}, %{"host" => host, "test_token_flow" => "true"}] do
        render_hook(view, "save_host_profile", params)
        assert {:error, _} = HostRegistry.fetch(@id)
        assert render(view) == before
        refute_token(view)
      end
    end

    test "a blank token keeps the saved one", %{view: view} do
      save_host(@url)
      edit(view)
      save(view, %{name: "Renamed", token_flow_url: " #{@url}/ "})
      assert {:ok, %{name: "Renamed"}} = HostRegistry.fetch(@id)
      assert saved_token() == @saved_token
    end

    test "Remove and an empty URL delete the settings", %{view: view} do
      for fields <- [%{token_flow_remove: "true"}, %{token_flow_url: ""}] do
        save_host(@url)
        edit(view)
        save(view, fields)
        assert usage() == nil
      end
    end

    test "a wrong field saves nothing and doesn't send the token back", %{view: view} do
      save_host(@url)

      for {fields, url_error, token_note} <- [
            {%{token_flow_url: "ftp://x", token_flow_token: @token},
             "Enter an address such as http://build.lan:4100.", "Enter the token again."},
            {%{token_flow_url: "", token_flow_token: @token}, "Enter the token_flow URL.",
             "Enter the token again."},
            {%{token_flow_token: "too-short-secret"}, "",
             "The token must have 32 to 512 characters, without spaces. " <>
               "Enter it again, or leave this blank to keep the old one."},
            {%{token_flow_url: "http://other.lan"}, "",
             "Enter the token again, because the address changed."}
          ] do
        edit(view)
        id = token_field_id(view)
        html = save(view, Map.put(fields, :name, "New name"))

        assert html =~ "Nothing was saved. Check the token usage fields."
        assert shown(view, @url_error) == url_error
        assert shown(view, @token_note) == token_note
        assert has_element?(view, "#host-input-name[value='New name']")
        assert {:ok, %{name: "Box"}} = HostRegistry.fetch(@id)
        assert usage().url == @url and saved_token() == @saved_token
        assert token_field_id(view) != id == is_map_key(fields, :token_flow_token)
        refute_token(view)
        refute_token(view, "too-short-secret")
      end

      assert has_element?(view, "#{@url_field}[aria-describedby~='host-token-flow-url-error']")
    end

    test "a wrong host field saves no usage settings", %{view: view} do
      save_host()
      edit(view)
      save(view, %{socket_path: "relative", token_flow_url: @url, token_flow_token: @token})
      assert has_element?(view, "[data-testid='hosts-panel-error']")
      assert has_element?(view, "#{@url_field}[value='#{@url}']")
      assert shown(view, @token_note) == "Enter the token again."
      assert usage() == nil
      refute_token(view)
    end

    test "a first URL needs a token", %{view: view} do
      save_host()
      edit(view)
      save(view, %{token_flow_url: @url})
      assert shown(view, @token_note) == "Enter the access token."
      assert usage() == nil
    end

    test "an unreadable token is explained, and doesn't stop a rename", %{view: view} do
      save_host(@url)
      make_unreadable()
      edit(view)

      assert shown(view, @token_note) ==
               "The saved token can't be read any more, probably because SECRET_KEY_BASE " <>
                 "changed. Enter it again."

      refute render(view) =~ "saved — leave blank to keep"
      assert test_settings(view, %{}) == ""
      save(view, %{name: "Renamed"})
      assert {:ok, %{name: "Renamed"}} = HostRegistry.fetch(@id)
      assert usage().token == :unreadable

      edit(view)
      save(view, %{token_flow_token: @token})
      assert saved_token() == @token
    end

    test "a change made meanwhile isn't overwritten", %{view: view} do
      save_host()
      edit(view)

      {:ok, _} =
        HostRegistry.put_profile(%{
          id: @id,
          name: "Other",
          kind: :local_unix,
          socket_path: "/tmp/2"
        })

      save(view, %{token_flow_url: @url, token_flow_token: @token})
      assert usage() == nil
      assert {:ok, %{name: "Other"}} = HostRegistry.fetch(@id)

      assert shown(view, "[data-testid='hosts-panel-error']") ==
               "This host was changed or removed meanwhile. Nothing was saved. Open it again."
    end

    test "a typed replacement that wasn't saved is explained", %{view: view} do
      save_host(@url)

      note =
        "The new token was not saved. Enter it again, or leave this blank to keep the old one."

      edit(view)
      save(view, %{socket_path: "relative", token_flow_token: @token})
      assert shown(view, @token_note) == note

      edit(view)
      change(view, %{kind: "bridge", token_flow_token: @token}, "kind")
      assert shown(view, @token_note) == note

      # The old one can't be kept for another address.
      change(view, %{token_flow_url: "http://other.lan"}, "token_flow_url")
      assert shown(view, @token_note) == "Enter the token again."
    end

    test "settings removed meanwhile aren't blamed on the address", %{view: view} do
      for submit <- [&start_test/2, &save(&1, Map.put(&2, :token_flow_url, @url <> "/"))] do
        save_host(@url)
        edit(view)
        :ok = HostRegistry.put_token_usage(@id, %{remove?: true})
        submit.(view, %{})
        assert shown(view, @token_note) == "Enter the access token."
        refute render(view) =~ "saved — leave blank to keep"
        refute has_element?(view, @remove_field)
      end
    end

    test "other host fields that aren't text are ignored", %{view: view} do
      save_host()
      map = %{"x" => "1"}

      for field <- ~w(id name kind socket_path ssh_host expected_host_id use_ssh_agent) do
        for event <- ["change_host_form_kind", "save_host_profile"] do
          add(view)
          render_hook(view, event, %{"host" => %{"kind" => "local_unix", field => map}})
          assert has_element?(view, @form)
        end
      end

      edit(view)
      render_hook(view, "save_host_profile", %{"host" => %{"name" => map, "kind" => map}})
      assert {:ok, %{name: "Box", kind: :local_unix}} = HostRegistry.fetch(@id)
    end

    test "malformed fields are errors", %{view: view} do
      save_host(@url)
      edit(view)

      for field <- ["token_flow_url", "token_flow_token"] do
        render_hook(view, "save_host_profile", %{"host" => %{field => %{"x" => @token}}})
        assert render(view) =~ "Nothing was saved."
        refute_token(view)
      end

      assert saved_token() == @saved_token
    end
  end

  describe "Test" do
    setup do
      %{fake: start_supervised!({FakeTokenFlow, token: @token})}
    end

    defp typed(fake),
      do: %{token_flow_url: FakeTokenFlow.url(fake), token_flow_token: @token}

    test "uses the typed values and saves nothing", %{view: view, fake: fake} do
      add(view)
      id = token_field_id(view)
      assert has_element?(view, "#{@result}[role='status']")
      assert test_settings(view, typed(fake)) == "✓ Claude, Codex · AGY not found"
      assert token_field_id(view) == id

      assert [%{headers: %{"authorization" => "Bearer " <> @token}}] =
               FakeTokenFlow.requests(fake)

      assert usage() == nil
      assert has_element?(view, @form)
      refute_token(view)
    end

    test "names readers that fail", %{view: view, fake: fake} do
      add(view)
      failing = %{state: "failing", reason: "denied"}

      for {readers, expected} <- [
            {%{agy: failing, claude: %{state: "ok"}, pi: %{state: "not_found"}},
             "✓ Claude · AGY can't be read · Pi not found"},
            {%{codex: failing, new_one: %{state: "ok"}}, "✓ new_one · Codex can't be read"},
            {%{claude: %{state: "not_found"}}, "✓ Connected · Claude not found"},
            {%{}, "✓ Connected"}
          ] do
        FakeTokenFlow.reply(fake, :now, FakeTokenFlow.now(readers: readers, rates: %{}))
        assert test_settings(view, typed(fake)) == expected
      end

      FakeTokenFlow.reply(fake, :now, FakeTokenFlow.now(store: failing))

      assert test_settings(view, typed(fake)) ==
               "✓ Claude, Codex · AGY not found · but it can't store new counts"
    end

    test "sends a saved token only to its saved URL", %{view: view, fake: fake} do
      other = start_supervised!({FakeTokenFlow, id: :other, token: @token})
      save_host(FakeTokenFlow.url(fake), @token)
      edit(view)
      assert test_settings(view, %{}) =~ "✓"

      assert test_settings(view, %{token_flow_url: FakeTokenFlow.url(other)}) == ""
      assert shown(view, @token_note) == "Enter the token again, because the address changed."
      assert FakeTokenFlow.requests(other) == []

      # Somebody else has changed the address since this form was opened.
      :ok =
        HostRegistry.put_token_usage(@id, %{url: FakeTokenFlow.url(other), token: @saved_token})

      FakeTokenFlow.clear_requests(fake)
      assert test_settings(view, %{token_flow_url: FakeTokenFlow.url(fake)}) == ""
      assert FakeTokenFlow.requests(fake) == []

      # The form for a new host knows no saved token, whatever id is typed.
      add(view)
      assert test_settings(view, %{id: @id, token_flow_url: FakeTokenFlow.url(other)}) == ""
      assert shown(view, @token_note) == "Enter the access token."
      assert FakeTokenFlow.requests(other) == []
    end

    test "checks the fields first", %{view: view} do
      add(view)
      assert test_settings(view, %{token_flow_token: @token}) == ""
      assert shown(view, @url_error) == "Enter the token_flow URL."
      refute render(view) =~ "Nothing was saved"
    end

    test "says in plain words what failed", %{view: view, fake: fake} do
      add(view)

      for {reply, expected} <- [
            {{401, %{}}, "token_flow refused the token."},
            {{503, %{}}, "token_flow isn't ready or isn't running. Try again later."},
            {{200, "<html>"},
             "Something other than token_flow answered. Check the address and the port."}
          ] do
        FakeTokenFlow.reply(fake, :now, reply)
        assert test_settings(view, typed(fake)) == expected
      end
    end

    test "explains 127.0.0.1 only inside a container", %{view: view, fake: fake} do
      fields = typed(fake)
      :ok = stop_supervised(FakeTokenFlow)
      add(view)

      on_exit(fn -> Application.delete_env(:rex_web, :container_files) end)
      Application.put_env(:rex_web, :container_files, ["/no/such/file"])
      assert test_settings(view, fields) == "Could not reach token_flow at this address."

      Application.put_env(:rex_web, :container_files, ["/no/such/file", __ENV__.file])

      assert test_settings(view, fields) ==
               "Could not reach token_flow at this address. RexWeb runs in a container, " <>
                 "and 127.0.0.1 is that container itself."
    end

    test "runs one at a time", %{view: view, fake: fake} do
      FakeTokenFlow.reply(fake, :now, {:delay, 300, :default})
      add(view)
      start_test(view, typed(fake))
      assert shown(view, @result) == "Testing…"
      start_test(view, typed(fake))
      render_async(view, 5_000)
      assert shown(view, @result) =~ "✓"
      assert length(FakeTokenFlow.requests(fake)) == 1
    end

    test "drops the result after a change", %{view: view, fake: fake} do
      FakeTokenFlow.reply(fake, :now, :hang)
      save_host()

      for leave <- [
            &change(&1, %{token_flow_url: "http://other.lan"}, "token_flow_url"),
            &change(&1, typed(fake), "token_flow_token"),
            &change(&1, Map.put(typed(fake), :kind, "bridge"), "kind"),
            &edit/1,
            &render_hook(&1, "close_host_form", %{}),
            &render_hook(&1, "close_panel", %{}),
            &save(&1, Map.put(typed(fake), :id, "not valid"))
          ] do
        render_hook(view, "open_panel", %{"panel" => "activity"})
        add(view)
        start_test(view, typed(fake))
        {:running, ref} = assigns(view).token_usage_form.test
        wait_until(fn -> FakeTokenFlow.connections(fake) == 1 end)
        leave.(view)
        assert assigns(view).token_usage_form.test == nil

        # The request ends too, and a result that was already on its way changes nothing.
        wait_until(fn -> FakeTokenFlow.connections(fake) == 0 end)
        socket = :sys.get_state(view.pid).socket

        assert {:noreply, ^socket} =
                 RexWebWeb.WorkspaceLive.handle_async(
                   {:test_token_usage, ref},
                   {:ok, {:ok, %{}}},
                   socket
                 )
      end
    end

    test "ends with the form when the host is removed", %{view: view, fake: fake} do
      FakeTokenFlow.reply(fake, :now, :hang)

      for remove <- [
            fn -> render_hook(view, "remove_host_profile", %{"host_id" => @id}) end,
            # As another tab does it.
            fn -> HostRegistry.remove_profile(@id) end
          ] do
        save_host(FakeTokenFlow.url(fake), @token)
        edit(view)
        start_test(view, %{})
        wait_until(fn -> FakeTokenFlow.connections(fake) == 1 end)

        # Another host is none of its business.
        HostRegistry.put_profile(%{id: "usage-other", name: "Other", kind: :local_unix})
        render_hook(view, "remove_host_profile", %{"host_id" => "usage-other"})
        assert has_element?(view, @form)

        remove.()
        refute has_element?(view, @form)
        assert assigns(view).token_usage_form.test == nil
        assert assigns(view).host_form_editing_id == nil
        wait_until(fn -> FakeTokenFlow.connections(fake) == 0 end)
      end

      assert shown(view, "[data-testid='hosts-panel-error']") ==
               "Host '#{@id}' was removed, so its form was closed."
    end

    test "keeps the result when another field changes", %{view: view, fake: fake} do
      add(view)
      assert test_settings(view, typed(fake)) =~ "✓"
      change(view, Map.put(typed(fake), :name, "x"), "name")
      assert shown(view, @result) =~ "✓"
      change(view, typed(fake), "token_flow_token")
      assert shown(view, @result) == ""
    end
  end

  test "each failure has words of its own" do
    alias RexWebWeb.WorkspaceLive.TokenUsageHandlers

    reasons =
      ~w(unreachable timeout unauthorized unavailable not_token_flow tls service_down token_unreadable)a

    texts = Enum.map(reasons, &TokenUsageHandlers.failure_text/1)
    assert texts == Enum.uniq(texts)
    assert TokenUsageHandlers.failure_text(:too_large) in texts
  end

  # The next event of the form ends the LiveView.
  defp break_form(view) do
    :sys.replace_state(view.pid, &put_in(&1.socket.assigns.token_usage_form, %{}))
  end

  describe "a crash" do
    setup do
      Process.flag(:trap_exit, true)
      level = Logger.level()
      on_exit(fn -> Logger.configure(level: level) end)
    end

    for level <- [:warning, :debug], event <- ["change_host_form_kind", "save_host_profile"] do
      test "during #{event} logs no token at level #{level}", %{view: view} do
        add(view)
        break_form(view)
        Logger.configure(level: unquote(level))
        monitor = Process.monitor(view.pid)

        # As the browser sends it.
        value =
          URI.encode_query([
            {"host[id]", "x"},
            {"host[kind]", "local_unix"},
            {"host[token_flow_url]", "nonsense"},
            {"host[token_flow_token]", @token}
          ])

        assert value =~ "token%5D=" <> @token

        log =
          capture_log(fn ->
            send(view.pid, %Phoenix.Socket.Message{
              topic: :sys.get_state(view.pid).topic,
              event: "event",
              ref: "99",
              payload: %{"type" => "form", "event" => unquote(event), "value" => value}
            })

            assert_receive {:DOWN, ^monitor, _, _, _}, 2_000
          end)

        assert log =~ "Last message"
        assert log =~ unquote(event)
        refute log =~ @token
      end
    end
  end

  test "the host list shows a state only if something is wrong", %{view: view} do
    save_host(@url)
    flush_token_usage()
    render_hook(view, "open_panel", %{"panel" => "activity"})
    problem = "[data-testid='token-usage-problem-#{@id}']"
    refute has_element?(view, problem)

    host = %{id: @id, name: "Box", rates: nil, rates_until: nil, same_as: nil}
    now = %RexWeb.TokenUsage.Now{at: 0, rates: %{}, readers: %{}, store: :ok, importing?: false}

    for {state, expected} <- [
          {{:error, :unauthorized}, "Token usage: token_flow refused the token."},
          {:pending, nil},
          {{:ok, %{now | readers: %{"agy" => {:failing, "x"}, "pi" => :not_found}}},
           "Token usage: AGY can't be read"},
          {{:ok, %{now | store: {:failing, "full"}}},
           "Token usage: token_flow can't store new counts"},
          {{:ok, now}, nil}
        ] do
      snapshot = %{
        configured?: true,
        rates: nil,
        expires_at: nil,
        hosts: [Map.put(host, :state, state)]
      }

      Phoenix.PubSub.broadcast(
        RexWeb.PubSub,
        Service.topic(),
        {:token_usage_snapshot, snapshot}
      )

      if expected,
        do: assert(shown(view, problem) == expected),
        else: refute(has_element?(view, problem))
    end

    send(view.pid, :token_usage_started)
    assert render(view)
  end

  test "a terminal stays connected when only usage settings change", %{view: view} do
    Application.put_env(:rex_web, :fake_test_pid, self())
    on_exit(fn -> Application.delete_env(:rex_web, :fake_test_pid) end)
    save_host()

    {:ok, bridge} =
      TerminalBridge.start_link(
        backend: RexWeb.RexBackend.Fake,
        socket_pid: self(),
        host_id: @id,
        rex_session_id: "session:fake-1",
        block_id: "block:fake-term-1",
        writable: true,
        generation: 1
      )

    assert_receive {:bridge_control, %{type: "ready"}}

    for fields <- [
          %{token_flow_url: @url, token_flow_token: @token},
          %{token_flow_url: "http://other.lan", token_flow_token: @saved_token},
          %{token_flow_remove: "true"}
        ] do
      edit(view)
      save(view, fields)
      refute has_element?(view, @form)
      refute_receive {:bridge_control, %{type: "gap"}}, 50
      assert Process.alive?(bridge)
    end

    # The bridge does notice a change of the connection.
    edit(view)
    save(view, %{socket_path: "/tmp/moved.sock"})
    assert_receive {:bridge_control, %{type: "gap", reason: "host_reconfigured"}}
  end

  defp wait_until(check, tries \\ 200) do
    cond do
      check.() ->
        :ok

      tries == 0 ->
        flunk("timed out")

      true ->
        Process.sleep(10)
        wait_until(check, tries - 1)
    end
  end
end
