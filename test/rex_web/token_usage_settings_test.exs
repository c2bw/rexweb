defmodule RexWeb.TokenUsageSettingsTest do
  # Not async, because announcements go to a topic that all registries share, and some
  # tests say that there is none.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias RexWeb.{Config, HostProfile, HostRegistry, Store}
  alias RexWeb.TokenUsage.{Secret, Settings, SettingsStore}

  @token "first-token-0123456789abcdefghijklmnop"
  @other_token "second-token-0123456789abcdefghijklmno"
  @url "http://usage.internal:4100"

  setup do
    dir = Path.join(System.tmp_dir!(), "rexweb-usage-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    :ok = Phoenix.PubSub.subscribe(RexWeb.PubSub, "token_usage_settings")
    :ok = HostRegistry.subscribe()

    # The registry of the application uses these topics too, so each test has its own host id.
    id = "usage-#{System.unique_integer([:positive])}"
    %{dir: dir, db_path: Path.join(dir, "rexweb.db"), id: id}
  end

  defp start(ctx, opts \\ []) do
    opts = Keyword.merge([name: nil, db_path: ctx.db_path, no_local_host?: true], opts)
    {:ok, registry} = HostRegistry.start_link(opts)
    registry
  end

  defp host(id, extra \\ %{}), do: Map.merge(%{id: id, name: "Host", kind: :local_unix}, extra)

  # The first host becomes the default one, which can't be removed.
  defp with_host(ctx, opts \\ []) do
    registry = start(ctx, opts)
    {:ok, _} = HostRegistry.put_profile(host("default"), registry)
    {:ok, profile} = HostRegistry.put_profile(host(ctx.id), registry)
    {registry, profile}
  end

  defp usage(url, token \\ nil, remove? \\ false), do: %{url: url, token: token, remove?: remove?}

  defp tokens(registry) do
    Map.new(HostRegistry.list_token_usage(registry), &{&1.host_id, Secret.reveal(&1.token)})
  end

  # Announcements carry no host id. The registry is asked first, so its own are already here.
  defp flush_settings_changed do
    receive do
      :token_usage_settings_changed -> flush_settings_changed()
    after
      0 -> :ok
    end
  end

  describe "saving" do
    test "keeps the profile revision and announces only the usage settings", ctx do
      {registry, profile} = with_host(ctx)
      flush_settings_changed()

      assert :ok = HostRegistry.put_token_usage(ctx.id, usage(@url, @token), registry)
      assert_received :token_usage_settings_changed
      host_id = ctx.id
      refute_received {:host_profile_changed, ^host_id, _}

      assert {:ok, %{revision: revision}} = HostRegistry.fetch(ctx.id, registry)
      assert revision == profile.revision

      assert %{url: @url, token: :saved, source: :saved} ==
               HostRegistry.token_usage_public(ctx.id, registry)

      assert [%Settings{url: @url, source: :saved}] = HostRegistry.list_token_usage(registry)
      assert tokens(registry) == %{ctx.id => @token}
    end

    test "survives a restart, and the token is in no database file", ctx do
      {registry, _} = with_host(ctx)
      :ok = HostRegistry.put_token_usage(ctx.id, usage(@url, @token), registry)
      refute_in_files(ctx.dir, @token)
      GenServer.stop(registry)
      refute_in_files(ctx.dir, @token)

      assert tokens(start(ctx)) == %{ctx.id => @token}
    end

    test "a blank token keeps the saved one, but only for the same URL", ctx do
      {registry, _} = with_host(ctx)

      assert {:error, :token_required} =
               HostRegistry.put_token_usage(ctx.id, usage(@url), registry)

      :ok = HostRegistry.put_token_usage(ctx.id, usage(@url, @token), registry)

      for same <- [@url, " HTTP://Usage.Internal:4100/ "], blank <- [nil, "", "  "] do
        assert :ok = HostRegistry.put_token_usage(ctx.id, usage(same, blank), registry)
      end

      assert {:error, :token_required} =
               HostRegistry.put_token_usage(ctx.id, usage(@url <> "/other"), registry)

      assert tokens(registry) == %{ctx.id => @token}

      :ok = HostRegistry.put_token_usage(ctx.id, usage("https://b", @other_token), registry)
      assert tokens(registry) == %{ctx.id => @other_token}
    end

    test "announces a new token, but not settings that stay the same", ctx do
      {registry, _} = with_host(ctx)
      :ok = HostRegistry.put_token_usage(ctx.id, usage(@url, @token), registry)
      flush_settings_changed()

      :ok = HostRegistry.put_token_usage(ctx.id, usage(@url), registry)
      :ok = HostRegistry.put_token_usage(ctx.id, usage(@url, @token), registry)
      refute_received :token_usage_settings_changed

      :ok = HostRegistry.put_token_usage(ctx.id, usage(@url, @other_token), registry)
      assert_received :token_usage_settings_changed
    end

    test "works for the local host, which is not in the database", ctx do
      registry = start(ctx, no_local_host?: false)
      :ok = HostRegistry.put_token_usage("local", usage(@url, @token), registry)
      GenServer.stop(registry)
      assert tokens(start(ctx, no_local_host?: false)) == %{"local" => @token}
    end

    test "accepts a wrapped token", ctx do
      {registry, _} = with_host(ctx)
      attrs = usage(@url, Secret.wrap(@token))
      assert :ok = HostRegistry.put_token_usage(ctx.id, attrs, registry)
      assert tokens(registry) == %{ctx.id => @token}
      assert :ok = HostRegistry.put_token_usage(ctx.id, usage(@url, Secret.wrap("")), registry)
      assert tokens(registry) == %{ctx.id => @token}
    end

    test "a blank URL or remove? deletes the settings", ctx do
      {registry, _} = with_host(ctx)

      for attrs <- [usage(""), usage("  "), usage(@url, @other_token, true)] do
        :ok = HostRegistry.put_token_usage(ctx.id, usage(@url, @token), registry)
        flush_settings_changed()
        assert :ok = HostRegistry.put_token_usage(ctx.id, attrs, registry)
        assert_received :token_usage_settings_changed
        assert HostRegistry.token_usage_public(ctx.id, registry) == nil
      end

      GenServer.stop(registry)
      assert HostRegistry.token_usage_public(ctx.id, start(ctx)) == nil
    end

    test "malformed settings are an error and change nothing", ctx do
      {registry, _} = with_host(ctx)
      :ok = HostRegistry.put_token_usage(ctx.id, usage(@url, @token), registry)
      flush_settings_changed()

      for bad <- [
            %{},
            %{token: @other_token},
            %{remove?: false},
            %{url: nil},
            usage(nil),
            usage(nil, @other_token),
            %{"url" => ""},
            %{"url" => "https://b", "token" => @other_token},
            %{"remove?" => true},
            %{:url => @url, "token" => @other_token},
            usage(@url, nil, "true"),
            usage("", nil, "true"),
            usage(@url, nil, nil),
            [],
            false,
            "x"
          ] do
        assert {:error, :invalid_token_usage} =
                 HostRegistry.put_token_usage(ctx.id, bad, registry)

        assert {:error, :invalid_token_usage} =
                 HostRegistry.save_host(host(ctx.id, %{name: "New"}), nil, bad, registry)
      end

      refute_received :token_usage_settings_changed
      assert tokens(registry) == %{ctx.id => @token}
      assert {:ok, %{name: "Host"}} = HostRegistry.fetch(ctx.id, registry)
    end

    test "only the URL is needed, and remove? alone is enough", ctx do
      {registry, _} = with_host(ctx)
      :ok = HostRegistry.put_token_usage(ctx.id, usage(@url, @token), registry)
      assert :ok = HostRegistry.put_token_usage(ctx.id, %{url: @url}, registry)
      assert tokens(registry) == %{ctx.id => @token}
      assert :ok = HostRegistry.put_token_usage(ctx.id, %{remove?: true}, registry)
      assert HostRegistry.token_usage_public(ctx.id, registry) == nil
    end

    test "an unknown host has no settings", ctx do
      registry = start(ctx)
      attrs = usage(@url, @token)
      assert {:error, :unknown_host} = HostRegistry.put_token_usage(ctx.id, attrs, registry)
      assert HostRegistry.token_usage_public(ctx.id, registry) == nil
    end

    test "works in memory without a database", ctx do
      {registry, _} = with_host(ctx, db_path: nil, secret_key_base: nil)
      assert :ok = HostRegistry.put_token_usage(ctx.id, usage(@url, @token), registry)
      assert tokens(registry) == %{ctx.id => @token}
    end

    test "is refused without a secret_key_base", ctx do
      {registry, _} = with_host(ctx, secret_key_base: nil)

      assert {:error, :secret_key_base_missing} =
               HostRegistry.put_token_usage(ctx.id, usage(@url, @token), registry)

      attrs = host(ctx.id, %{name: "New"})

      assert {:error, :secret_key_base_missing} =
               HostRegistry.save_host(attrs, nil, usage(@url, @token), registry)

      assert {:ok, %{name: "Host"}} = HostRegistry.fetch(ctx.id, registry)
      assert HostRegistry.token_usage_public(ctx.id, registry) == nil
      refute_in_files(ctx.dir, @token)
    end
  end

  describe "validation" do
    test "URLs", ctx do
      {registry, _} = with_host(ctx)

      for {given, saved} <- [
            {"http://127.0.0.1:4100", "http://127.0.0.1:4100"},
            {"https://a.example/usage/", "https://a.example/usage"},
            {"https://A.example:443/", "https://a.example"},
            {"http://[::1]:4100/", "http://[::1]:4100"}
          ] do
        assert :ok = HostRegistry.put_token_usage(ctx.id, usage(given, @token), registry)
        assert %{url: ^saved} = HostRegistry.token_usage_public(ctx.id, registry)
      end

      for bad <- [
            "usage.internal:4100",
            "ftp://a",
            "http://",
            "http:///path",
            "http://user:pw@a",
            "http://@a",
            "http://a?x=1",
            "http://a?",
            "http://a#x",
            "http://a#",
            "http://a b",
            "http://a/b c",
            "http://a\n.b",
            "http://a%20b",
            "http://a:0",
            "http://a:65536",
            "http://a:x",
            <<"http://a/", 255>>,
            "http://a/" <> String.duplicate("x", 2_040),
            :a
          ] do
        assert {:error, :invalid_token_flow_url} =
                 HostRegistry.put_token_usage(ctx.id, usage(bad, @token), registry)
      end

      longest = "http://a/" <> String.duplicate("x", 2_039)
      assert :ok = HostRegistry.put_token_usage(ctx.id, usage(longest, @token), registry)
    end

    test "tokens", ctx do
      {registry, _} = with_host(ctx)

      for size <- [32, 512] do
        token = String.duplicate("~", size)
        assert :ok = HostRegistry.put_token_usage(ctx.id, usage(@url, token), registry)
      end

      good = String.duplicate("a", 32)

      for bad <- [
            String.duplicate("a", 31),
            String.duplicate("a", 513),
            good <> "\r\nX: y",
            good <> " b",
            good <> "é",
            good <> <<255>>,
            good <> <<0>>,
            12
          ] do
        assert {:error, :invalid_token_flow_token} =
                 HostRegistry.put_token_usage(ctx.id, usage(@url, bad), registry)
      end
    end
  end

  describe "a token that can't be decrypted" do
    test "is reported, left out and repaired by a new one", ctx do
      {registry, _} = with_host(ctx)
      :ok = HostRegistry.put_token_usage(ctx.id, usage(@url, @token), registry)
      GenServer.stop(registry)

      registry = start(ctx, secret_key_base: String.duplicate("another", 10))

      assert %{url: @url, token: :unreadable, source: :saved} =
               HostRegistry.token_usage_public(ctx.id, registry)

      assert HostRegistry.list_token_usage(registry) == []

      assert [%{id: ctx.id, name: "Host", url: @url, token: :unreadable}] ==
               HostRegistry.token_usage_hosts(registry)

      assert {:error, :token_required} =
               HostRegistry.put_token_usage(ctx.id, usage(@url), registry)

      assert :ok = HostRegistry.put_token_usage(ctx.id, usage(@url, @token), registry)
      assert tokens(registry) == %{ctx.id => @token}
    end

    test "a token copied to another host's row is unreadable", ctx do
      {registry, _} = with_host(ctx)
      :ok = HostRegistry.put_token_usage(ctx.id, usage(@url, @token), registry)
      GenServer.stop(registry)

      {:ok, store} = Store.open(ctx.db_path)
      {:ok, [{_, url, sealed}]} = Store.list_token_usage(store)
      :ok = Store.put_token_usage(store, "default", url, sealed)
      :ok = Store.close(store)

      registry = start(ctx)
      assert %{token: :unreadable} = HostRegistry.token_usage_public("default", registry)
      assert tokens(registry) == %{ctx.id => @token}
    end

    test "a token whose URL was changed in the database is unreadable", ctx do
      {registry, _} = with_host(ctx)
      :ok = HostRegistry.put_token_usage(ctx.id, usage(@url, @token), registry)
      GenServer.stop(registry)

      {:ok, store} = Store.open(ctx.db_path)
      {:ok, [{id, url, sealed}]} = Store.list_token_usage(store)
      :ok = Store.put_token_usage(store, id, "https://elsewhere.example", sealed)
      :ok = Store.close(store)

      registry = start(ctx)

      assert %{url: "https://elsewhere.example", token: :unreadable} =
               HostRegistry.token_usage_public(ctx.id, registry)

      assert HostRegistry.list_token_usage(registry) == []
      GenServer.stop(registry)

      {:ok, store} = Store.open(ctx.db_path)
      :ok = Store.put_token_usage(store, id, url, sealed)
      :ok = Store.close(store)
      assert tokens(start(ctx)) == %{ctx.id => @token}
    end

    test "sealing is random and rejects changed or unknown data" do
      key = Secret.derive_key("base")
      secret = Secret.wrap(@token)
      sealed = Secret.seal(secret, key, "a")

      assert <<1, _::binary>> = sealed
      assert sealed != Secret.seal(secret, key, "a")
      assert {:ok, opened} = Secret.open(sealed, key, "a")
      assert Secret.reveal(opened) == @token

      <<1, rest::binary>> = sealed

      for bad <- [<<2, rest::binary>>, sealed <> "x", "", nil] do
        assert :error = Secret.open(bad, key, "a")
      end

      assert :error = Secret.open(sealed, key, "b")
      assert :error = Secret.open(sealed, nil, "a")
    end
  end

  describe "hosts" do
    test "removing a host removes its settings for good", ctx do
      {registry, _} = with_host(ctx)
      :ok = HostRegistry.put_token_usage(ctx.id, usage(@url, @token), registry)
      flush_settings_changed()

      assert :ok = HostRegistry.remove_profile(ctx.id, registry)
      assert_received :token_usage_settings_changed

      {:ok, _} = HostRegistry.put_profile(host(ctx.id), registry)
      assert HostRegistry.token_usage_public(ctx.id, registry) == nil
      GenServer.stop(registry)
      assert HostRegistry.token_usage_public(ctx.id, start(ctx)) == nil
    end

    test "a new host never inherits settings left under its id", ctx do
      {:ok, store} = Store.open(ctx.db_path)
      :ok = Store.put_token_usage(store, ctx.id, @url, "left over")
      :ok = Store.close(store)

      registry = start(ctx)
      {:ok, _} = HostRegistry.put_profile(host(ctx.id), registry)
      GenServer.stop(registry)
      assert HostRegistry.token_usage_public(ctx.id, start(ctx)) == nil
    end

    test "a host new in the config file never inherits settings of the former local host", ctx do
      registry = start(ctx, no_local_host?: false)
      :ok = HostRegistry.put_token_usage("local", usage(@url, @token), registry)
      {:ok, _} = HostRegistry.put_profile(host(ctx.id), registry)
      GenServer.stop(registry)

      # "local" is only there while there is no other host.
      registry = start(ctx, no_local_host?: false)
      assert {:error, :unknown_host} = HostRegistry.fetch("local", registry)
      GenServer.stop(registry)
      assert saved_rows(ctx) == []

      entry = %{"id" => "local", "kind" => "local_unix"}
      registry = start(ctx, declarative_hosts: [entry])
      assert {:ok, _} = HostRegistry.fetch("local", registry)
      assert HostRegistry.token_usage_public("local", registry) == nil
    end

    test "a host first declared at this start inherits nothing, now or later", ctx do
      {:ok, store} = Store.open(ctx.db_path)
      key = Secret.derive_key(Config.secret_key_base())
      settings = %Settings{host_id: "a", url: @url, token: Secret.wrap(@token), source: :saved}
      :ok = SettingsStore.write(store, key, "a", {:put, settings})
      :ok = Store.close(store)

      for _ <- 1..2 do
        registry = start(ctx, declarative_hosts: [%{"id" => "a", "kind" => "local_unix"}])
        assert {:ok, _} = HostRegistry.fetch("a", registry)
        assert HostRegistry.token_usage_public("a", registry) == nil
        GenServer.stop(registry)
      end
    end

    test "settings of a saved host that can't be read now are kept", ctx do
      {registry, _} = with_host(ctx)
      :ok = HostRegistry.put_token_usage(ctx.id, usage(@url, @token), registry)
      GenServer.stop(registry)
      set_kind(ctx, "from_the_future")

      log =
        capture_log(fn ->
          registry = start(ctx)
          assert HostRegistry.token_usage_public(ctx.id, registry) == nil
          GenServer.stop(registry)
        end)

      assert log =~ "Skipping invalid persisted host profile"
      set_kind(ctx, "local_unix")
      assert tokens(start(ctx)) == %{ctx.id => @token}
    end

    defp set_kind(ctx, kind) do
      {:ok, conn} = Exqlite.Sqlite3.open(ctx.db_path)
      sql = "UPDATE host_profiles SET kind = '#{kind}' WHERE id = '#{ctx.id}'"
      :ok = Exqlite.Sqlite3.execute(conn, sql)
      :ok = Exqlite.Sqlite3.close(conn)
    end

    defp saved_rows(ctx) do
      {:ok, store} = Store.open(ctx.db_path)
      {:ok, rows} = Store.list_token_usage(store)
      :ok = Store.close(store)
      rows
    end

    test "a new name is announced, but only of a host with settings", ctx do
      {registry, _} = with_host(ctx)
      flush_settings_changed()
      {:ok, _} = HostRegistry.put_profile(host(ctx.id, %{name: "Second"}), registry)
      refute_received :token_usage_settings_changed

      :ok = HostRegistry.put_token_usage(ctx.id, usage(@url, @token), registry)
      flush_settings_changed()
      {:ok, _} = HostRegistry.put_profile(host(ctx.id, %{name: "Third"}), registry)
      assert_received :token_usage_settings_changed

      assert [%{id: ctx.id, name: "Third", url: @url, token: :saved}] ==
               HostRegistry.token_usage_hosts(registry)
    end

    test "disabling and enabling is announced, and disabled hosts are not listed", ctx do
      {registry, _} = with_host(ctx)
      :ok = HostRegistry.put_token_usage(ctx.id, usage(@url, @token), registry)
      flush_settings_changed()

      {:ok, _} = HostRegistry.put_profile(host(ctx.id, %{enabled?: false}), registry)
      assert_received :token_usage_settings_changed
      assert HostRegistry.list_token_usage(registry) == []
      assert HostRegistry.token_usage_hosts(registry) == []
      assert %{token: :saved} = HostRegistry.token_usage_public(ctx.id, registry)

      {:ok, _} = HostRegistry.put_profile(host(ctx.id, %{enabled?: true}), registry)
      assert_received :token_usage_settings_changed
      assert tokens(registry) == %{ctx.id => @token}
    end
  end

  describe "save_host" do
    test "saves a new host and its settings together", ctx do
      registry = start(ctx)

      assert {:ok, %HostProfile{}} =
               HostRegistry.save_host(host(ctx.id), nil, usage(@url, @token), registry)

      assert HostRegistry.default_host_id(registry) == ctx.id
      GenServer.stop(registry)

      registry = start(ctx)
      assert {:ok, _} = HostRegistry.fetch(ctx.id, registry)
      assert tokens(registry) == %{ctx.id => @token}
    end

    test "keeps the revision when only usage settings or the name change", ctx do
      {registry, %{revision: revision}} = with_host(ctx)
      flush_settings_changed()
      attrs = host(ctx.id, %{name: "Renamed"})

      assert {:ok, %{revision: ^revision, name: "Renamed"}} =
               HostRegistry.save_host(attrs, revision, usage(@url, @token), registry)

      assert_received :token_usage_settings_changed
      host_id = ctx.id
      refute_received {:host_profile_changed, ^host_id, _}

      # Without usage_attrs the settings stay.
      assert {:ok, _} = HostRegistry.save_host(attrs, revision, nil, registry)
      assert tokens(registry) == %{ctx.id => @token}

      moved = host(ctx.id, %{socket_path: "/run/other.sock"})
      assert {:ok, %{revision: next}} = HostRegistry.save_host(moved, revision, nil, registry)
      assert next != revision
      assert_received {:host_profile_changed, ^host_id, ^revision}
    end

    test "saves nothing when one part is wrong", ctx do
      {registry, %{revision: revision}} = with_host(ctx)
      attrs = host(ctx.id, %{name: "Renamed"})
      good = usage(@url, @token)

      for {error, attrs, expected, usage} <- [
            {:invalid_token_flow_url, attrs, revision, usage("nope", @token)},
            {:invalid_token_flow_token, attrs, revision, usage(@url, "short")},
            {:token_required, attrs, revision, usage(@url)},
            {:host_reconfigured, attrs, revision - 1, good},
            {:invalid_host_name, %{attrs | name: " "}, revision, good}
          ] do
        assert {:error, ^error} = HostRegistry.save_host(attrs, expected, usage, registry)
      end

      assert_nothing_saved(ctx, registry)
    end

    test "rolls the profile back when the settings can't be written", ctx do
      {registry, %{revision: revision}} = with_host(ctx)
      break_usage_writes(ctx.db_path)
      attrs = host(ctx.id, %{name: "Renamed"})

      assert {:error, _} =
               HostRegistry.save_host(attrs, revision, usage(@url, @token), registry)

      assert_nothing_saved(ctx, registry)
    end

    defp break_usage_writes(db_path) do
      {:ok, conn} = Exqlite.Sqlite3.open(db_path)

      :ok =
        Exqlite.Sqlite3.execute(conn, """
        CREATE TRIGGER broken BEFORE INSERT ON token_usage_settings
        BEGIN SELECT RAISE(ABORT, 'broken'); END;
        """)

      :ok = Exqlite.Sqlite3.close(conn)
    end

    defp assert_nothing_saved(ctx, registry) do
      assert {:ok, %{name: "Host"}} = HostRegistry.fetch(ctx.id, registry)
      assert HostRegistry.token_usage_public(ctx.id, registry) == nil
      GenServer.stop(registry)

      registry = start(ctx)
      assert {:ok, %{name: "Host"}} = HostRegistry.fetch(ctx.id, registry)
      assert HostRegistry.token_usage_public(ctx.id, registry) == nil
    end
  end

  describe "secrecy" do
    test "inspect and Erlang's formatting show no token" do
      settings = %Settings{host_id: "a", url: @url, token: Secret.wrap(@token), source: :saved}

      for text <- [
            inspect(settings),
            inspect(settings, structs: false),
            to_string(:io_lib.format("~p", [settings]))
          ] do
        assert text =~ @url
        refute text =~ @token
      end
    end

    # Crash reports print the state only at some log levels, so it is checked by itself.
    test "the registry's state shows no token", ctx do
      {registry, _} = with_host(ctx)
      :ok = HostRegistry.put_token_usage(ctx.id, usage(@url, @token), registry)
      state = :sys.get_state(registry)

      for text <- [
            inspect(state, limit: :infinity, printable_limit: :infinity),
            inspect(state, limit: :infinity, printable_limit: :infinity, structs: false),
            to_string(:io_lib.format("~p", [state]))
          ] do
        assert text =~ @url
        refute text =~ @token
      end
    end

    for call <- [:put_token_usage, :save_host] do
      test "a crash during #{call} logs no token", ctx do
        Process.flag(:trap_exit, true)
        {registry, _} = with_host(ctx)
        :ok = HostRegistry.put_token_usage(ctx.id, usage(@url, @token), registry)
        # A key of the wrong length makes the encryption raise, with the token in its arguments.
        :sys.replace_state(registry, &%{&1 | usage_key: Secret.wrap("short")})

        log =
          capture_log(fn ->
            reason =
              catch_exit(
                case unquote(call) do
                  :put_token_usage ->
                    HostRegistry.put_token_usage(ctx.id, usage(@url, @other_token), registry)

                  :save_host ->
                    HostRegistry.save_host(host(ctx.id), nil, usage(@url, @other_token), registry)
                end
              )

            refute inspect(reason, limit: :infinity) =~ @other_token
            assert_receive {:EXIT, ^registry, _}
          end)

        assert log =~ "Last message"
        assert log =~ "#{unquote(call)}"
        refute log =~ @token
        refute log =~ @other_token
      end
    end

    test "Phoenix filters token and password parameters" do
      params = %{"host" => %{"token_flow_token" => @token, "password" => "p", "name" => "n"}}

      assert %{
               "host" => %{
                 "token_flow_token" => "[FILTERED]",
                 "password" => "[FILTERED]",
                 "name" => "n"
               }
             } =
               Phoenix.Logger.filter_values(params)
    end
  end

  describe "a config file" do
    setup ctx do
      file = Path.join(ctx.dir, "token")
      File.write!(file, @token <> "\n")

      %{
        token_file: file,
        entry: %{
          "id" => ctx.id,
          "kind" => "local_unix",
          "token_flow_url" => @url <> "/",
          "token_flow_token_file" => file
        }
      }
    end

    test "sets usage settings that are never saved or changed", ctx do
      registry = start(ctx, declarative_hosts: [ctx.entry])

      assert %{url: @url, token: :saved, source: :file} =
               HostRegistry.token_usage_public(ctx.id, registry)

      assert tokens(registry) == %{ctx.id => @token}

      for attrs <- [usage(@url, @other_token), usage("nope"), usage("", nil, true)] do
        assert {:error, :token_usage_from_file} =
                 HostRegistry.put_token_usage(ctx.id, attrs, registry)

        assert {:error, :token_usage_from_file} =
                 HostRegistry.save_host(host(ctx.id), nil, attrs, registry)
      end

      assert {:ok, _} = HostRegistry.save_host(host(ctx.id), nil, nil, registry)
      assert tokens(registry) == %{ctx.id => @token}
      GenServer.stop(registry)
      refute_in_files(Path.dirname(ctx.db_path), "usage.internal")
      refute_in_files(Path.dirname(ctx.db_path), ctx.token_file)

      # The host itself was saved, its usage settings were not.
      registry = start(ctx)
      assert {:ok, _} = HostRegistry.fetch(ctx.id, registry)
      assert HostRegistry.token_usage_public(ctx.id, registry) == nil
    end

    test "covers saved settings only while it sets them", ctx do
      {registry, _} = with_host(ctx)
      :ok = HostRegistry.put_token_usage(ctx.id, usage(@url, @other_token), registry)
      GenServer.stop(registry)

      registry = start(ctx, declarative_hosts: [ctx.entry])
      assert tokens(registry) == %{ctx.id => @token}
      GenServer.stop(registry)

      plain = Map.drop(ctx.entry, ["token_flow_url", "token_flow_token_file"])
      registry = start(ctx, declarative_hosts: [plain])
      assert tokens(registry) == %{ctx.id => @other_token}
    end

    test "removing its host drops both kinds of settings", ctx do
      {registry, _} = with_host(ctx)
      :ok = HostRegistry.put_token_usage(ctx.id, usage(@url, @other_token), registry)
      GenServer.stop(registry)

      registry = start(ctx, declarative_hosts: [ctx.entry])
      flush_settings_changed()
      assert :ok = HostRegistry.remove_profile(ctx.id, registry)
      assert_received :token_usage_settings_changed
      {:ok, _} = HostRegistry.put_profile(host(ctx.id), registry)
      assert HostRegistry.token_usage_public(ctx.id, registry) == nil
      GenServer.stop(registry)
      assert HostRegistry.token_usage_public(ctx.id, start(ctx)) == nil
    end

    test "stops the start with a reason that names the host only", ctx do
      Process.flag(:trap_exit, true)
      bad_token = Path.join(ctx.dir, "bad")
      File.write!(bad_token, "too-short-secret")
      huge = Path.join(ctx.dir, "huge")
      File.write!(huge, String.duplicate("a", 5_000))

      for {changes, expected} <- [
            {%{"token_flow_token_file" => ctx.token_file <> "-missing"}, :unreadable_token_file},
            {%{"token_flow_token_file" => ctx.dir}, :unreadable_token_file},
            {%{"token_flow_token_file" => "token"}, :invalid_token_file_path},
            {%{"token_flow_token_file" => bad_token}, :invalid_token_flow_token},
            {%{"token_flow_token_file" => huge}, :invalid_token_flow_token},
            {%{"token_flow_token_file" => nil}, :token_file_required},
            {%{"token_flow_url" => ""}, :token_flow_url_required},
            {%{"token_flow_url" => "http://u:pw@a"}, :invalid_token_flow_url}
          ] do
        assert {:error, {:host_registry_init_failed, reason}} =
                 HostRegistry.start_link(
                   name: nil,
                   db_path: nil,
                   declarative_hosts: [Map.merge(ctx.entry, changes)]
                 )

        assert reason == {:invalid_token_usage, ctx.id, expected}
      end
    end

    test "refuses the token itself, also in nested form", ctx do
      for bad <- [
            %{"token_flow_token" => @token},
            %{token_flow_token: @token},
            %{"token_flow" => %{"url" => @url, "token" => @token}},
            %{token_flow: %{token: @token}},
            %{"token_flow" => [%{"token" => @token}]},
            %{"usage" => %{"token_flow_token" => @token}}
          ] do
        entry = Map.merge(%{"id" => ctx.id, "kind" => "local_unix"}, bad)

        assert {:error, :token_not_allowed_in_profile} = HostProfile.new(entry)

        assert {:error, {:invalid_token_usage, ctx.id, :token_not_allowed_in_profile}} ==
                 HostRegistry.validate_declarative_config([entry])
      end

      # An id that is none could be anything, so it is not repeated.
      for id <- [nil, 1, "Not An Id"] do
        assert {:error, {:invalid_token_usage, nil, :token_not_allowed_in_profile}} =
                 HostRegistry.validate_declarative_config([
                   %{"id" => id, "token_flow_token" => @token}
                 ])
      end
    end
  end

  defp refute_in_files(dir, text) do
    files = Enum.filter(Path.wildcard(Path.join(dir, "rexweb.db*")), &File.regular?/1)
    assert files != []
    for file <- files, do: refute(File.read!(file) =~ text)
  end
end
