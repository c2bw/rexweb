defmodule RexWeb.HostRegistry do
  @moduledoc """
  Operator-configured multi-host registry with optional SQLite persistence and
  validated declarative configuration (M13/M27).

  Invariants:
  - Maintains stable immutable host IDs; removing a profile ends only local tracking
    and never shuts down Rex or destroys user sessions.
  - Supports `:local_unix`, `:bridge`, and `:ssh` profiles without assuming a local
    Rex server must exist (`REXWEB_NO_LOCAL_HOST=1` or declarative config).
  - Persists host profiles, default host selection, and operator preferences in SQLite
    when `db_path` / `REXWEB_DATA_DIR` is configured.
  - Rejects invalid declarative or dynamic configurations without silent fallback.
  - Never exposes raw socket paths, mounted key paths, or credentials to browser views.
  - Keeps each host's token_flow URL and token apart from its profile, so changing them
    never interrupts a connection. Changes are announced as `:token_usage_settings_changed`
    on the topic `"token_usage_settings"`. Tokens are held only as `RexWeb.TokenUsage.Secret`.
  """

  use GenServer

  require Logger

  alias RexWeb.{Config, HostProfile, Store}
  alias RexWeb.TokenUsage.{Secret, Settings}

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @spec list_public(GenServer.server()) :: [map()]
  def list_public(server \\ __MODULE__) do
    GenServer.call(server, :list_public)
  end

  @spec default_host_id(GenServer.server()) :: String.t() | nil
  def default_host_id(server \\ __MODULE__) do
    GenServer.call(server, :default_host_id)
  end

  @spec set_default_host(String.t(), GenServer.server()) :: :ok | {:error, atom()}
  def set_default_host(host_id, server \\ __MODULE__) when is_binary(host_id) do
    GenServer.call(server, {:set_default_host, host_id})
  end

  @spec fetch_enabled(String.t(), GenServer.server()) :: {:ok, HostProfile.t()} | {:error, atom()}
  def fetch_enabled(host_id, server \\ __MODULE__) when is_binary(host_id) do
    GenServer.call(server, {:fetch_enabled, host_id})
  end

  @spec fetch(String.t(), GenServer.server()) :: {:ok, HostProfile.t()} | {:error, atom()}
  def fetch(host_id, server \\ __MODULE__) when is_binary(host_id) do
    GenServer.call(server, {:fetch, host_id})
  end

  @doc """
  Resolves validated `RexBackend.start_client/1` options for an enabled host.
  For `:bridge` hosts, constructs a verified `RexEx.Endpoint.bridge/3` with
  opt-in `data: true`. Never falls back silently.
  """
  @spec client_opts(String.t(), GenServer.server()) :: {:ok, keyword()} | {:error, term()}
  def client_opts(host_id, server \\ __MODULE__) when is_binary(host_id) do
    with {:ok, opts, _revision} <- connection_opts(host_id, server), do: {:ok, opts}
  end

  @doc false
  def connection_opts(host_id, server \\ __MODULE__) do
    with {:ok, profile} <- fetch_enabled(host_id, server),
         {:ok, opts} <- profile_client_opts(profile) do
      {:ok, opts, profile.revision}
    end
  end

  @doc false
  def current?(host_id, revision, server \\ __MODULE__) do
    match?({:ok, %{revision: ^revision}}, fetch_enabled(host_id, server))
  end

  defp profile_client_opts(%HostProfile{kind: :bridge, socket_path: path, expected_host_id: id}) do
    with {:ok, endpoint} <- RexEx.Endpoint.bridge(path, id, data: true),
         do: {:ok, [endpoint: endpoint]}
  end

  defp profile_client_opts(%HostProfile{kind: :ssh, expected_host_id: nil}),
    do: {:error, :rex_host_identity_unpinned}

  defp profile_client_opts(%HostProfile{kind: :ssh} = profile) do
    with {:ok, socket} <- resolve_ssh_socket(profile.id, profile.revision),
         {:ok, endpoint} <- RexEx.Endpoint.bridge(socket, profile.expected_host_id, data: true) do
      {:ok, [endpoint: endpoint]}
    end
  end

  defp profile_client_opts(%HostProfile{kind: :local_unix, socket_path: nil}), do: {:ok, []}

  defp profile_client_opts(%HostProfile{kind: :local_unix, socket_path: socket}),
    do: {:ok, [socket: socket]}

  @doc false
  def subscribe, do: Phoenix.PubSub.subscribe(RexWeb.PubSub, "host_profiles")

  @doc false
  def approve_ssh_key(host_id, revision, key_info, server) do
    GenServer.call(server, {:approve_ssh_key, host_id, revision, key_info})
  end

  @doc false
  def reset_ssh_key(host_id, server) do
    GenServer.call(server, {:reset_ssh_key, host_id})
  end

  @doc false
  def put_profile_if_current(attrs, revision, server \\ __MODULE__) do
    save_host(attrs, revision, nil, server)
  end

  @spec put_profile(map(), GenServer.server()) :: {:ok, HostProfile.t()} | {:error, atom()}
  def put_profile(attrs, server \\ __MODULE__) when is_map(attrs) do
    save_host(attrs, nil, nil, server)
  end

  @doc """
  Checks and saves a host profile together with its usage settings: either both are saved
  or nothing is.

  `usage_attrs` is the map that `put_token_usage/3` takes, or `nil` to leave the usage
  settings as they are. With an `expected_revision`, a profile that changed since then
  gives `{:error, :host_reconfigured}`.
  """
  @spec save_host(map(), integer() | nil, map() | nil, GenServer.server()) ::
          {:ok, HostProfile.t()} | {:error, atom()}
  def save_host(attrs, expected_revision, usage_attrs, server \\ __MODULE__) do
    # Checked here, so that a crash report of the registry can't show what was typed.
    with {:ok, profile} <- HostProfile.new(attrs) do
      usage = if usage_attrs, do: Settings.cast(usage_attrs)
      GenServer.call(server, {:save_host, profile, expected_revision, usage})
    end
  end

  @doc """
  Saves, changes or removes the usage settings of a host.

  A blank token keeps the saved one as long as the URL stays the same, otherwise the
  answer is `{:error, :token_required}`. A blank URL or `remove?: true` deletes the
  settings. Settings from the hosts config file give `{:error, :token_usage_from_file}`.
  The token is a string or a `RexWeb.TokenUsage.Secret`.
  """
  @spec put_token_usage(String.t(), map(), GenServer.server()) :: :ok | {:error, atom()}
  def put_token_usage(host_id, attrs, server \\ __MODULE__) when is_binary(host_id) do
    GenServer.call(server, {:put_token_usage, host_id, Settings.cast(attrs)})
  end

  @doc """
  The usage settings of a host for the browser, without the token, or `nil` if it has none.
  `token` is `:unreadable` if the saved one can't be decrypted, as after a change of
  `SECRET_KEY_BASE`.
  """
  @spec token_usage_public(String.t(), GenServer.server()) ::
          %{url: String.t(), token: :saved | :unreadable, source: :saved | :file} | nil
  def token_usage_public(host_id, server \\ __MODULE__) when is_binary(host_id) do
    GenServer.call(server, {:token_usage_public, host_id})
  end

  @doc """
  The usage settings of all enabled hosts, with their tokens, for use on the server only.
  Hosts whose token can't be decrypted are left out.
  """
  @spec list_token_usage(GenServer.server()) :: [Settings.t()]
  def list_token_usage(server \\ __MODULE__) do
    GenServer.call(server, :list_token_usage)
  end

  @spec remove_profile(String.t(), GenServer.server()) :: :ok | {:error, atom()}
  def remove_profile(host_id, server \\ __MODULE__) when is_binary(host_id) do
    GenServer.call(server, {:remove_profile, host_id})
  end

  @spec get_preference(String.t(), GenServer.server()) :: term() | nil
  def get_preference(key, server \\ __MODULE__) when is_binary(key) do
    GenServer.call(server, {:get_preference, key})
  end

  @spec put_preference(String.t(), term(), GenServer.server()) :: :ok | {:error, term()}
  def put_preference(key, value, server \\ __MODULE__) when is_binary(key) do
    GenServer.call(server, {:put_preference, key, value})
  end

  @doc "Changes a preference atomically using a pure function of its current value."
  def update_preference(key, update, server \\ __MODULE__)
      when is_binary(key) and is_function(update, 1) do
    GenServer.call(server, {:update_preference, key, update})
  end

  @doc """
  Validates a declarative host configuration map or list without silent fallback.
  Accepted shapes:
  - `%{"hosts" => [...], "default_host" => "id"}` (or atom keys)
  - `[%{...}, ...]`
  """
  @spec validate_declarative_config(term()) ::
          {:ok, %{profiles: [HostProfile.t()], default_host: String.t() | nil}} | {:error, term()}
  def validate_declarative_config(nil), do: {:ok, %{profiles: [], default_host: nil}}

  def validate_declarative_config(list) when is_list(list) do
    validate_declarative_config(%{"hosts" => list})
  end

  def validate_declarative_config(map) when is_map(map) do
    raw_hosts = declared_hosts(map)
    default_host = Map.get(map, "default_host") || Map.get(map, :default_host)

    cond do
      not is_list(raw_hosts) ->
        {:error, :invalid_declarative_hosts_list}

      not (is_nil(default_host) or is_binary(default_host)) ->
        {:error, :invalid_default_host}

      true ->
        with {:ok, profiles} <- validate_profile_list(raw_hosts, [], MapSet.new()),
             :ok <- validate_default_host_ref(default_host, profiles) do
          {:ok, %{profiles: profiles, default_host: default_host}}
        end
    end
  end

  def validate_declarative_config(_), do: {:error, :invalid_declarative_config}

  # --- GenServer Callbacks ---

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    db_path = Keyword.get(opts, :db_path, Config.db_path())
    no_local_host? = Keyword.get(opts, :no_local_host?, Config.no_local_host?())

    declarative_raw =
      Keyword.get_lazy(opts, :declarative_hosts, fn -> Config.declarative_hosts() end)

    usage_key =
      opts |> Keyword.get_lazy(:secret_key_base, &Config.secret_key_base/0) |> Secret.derive_key()

    with {:ok, store} <- maybe_open_store(db_path),
         {:ok, persisted_profiles, persisted_default, persisted_prefs} <-
           load_from_store(store),
         {:ok, saved_usage} <- load_token_usage(store, usage_key),
         {:ok, %{profiles: decl_profiles, default_host: decl_default}} <-
           validate_declarative_config(declarative_raw),
         {:ok, file_usage} <- read_file_token_usage(declarative_raw, decl_profiles),
         {:ok, explicit_profiles} <- parse_explicit_profiles(Keyword.get(opts, :profiles)) do
      profiles =
        persisted_profiles
        |> merge_profiles(decl_profiles)
        |> merge_profiles(explicit_profiles)
        |> maybe_seed_local(no_local_host?, Keyword.has_key?(opts, :profiles))
        |> Map.new(fn {id, profile} -> {id, revise(profile)} end)

      persist_declarative(store, decl_profiles)

      default_host_id =
        resolve_default_host(decl_default, persisted_default, profiles)

      if store && default_host_id && default_host_id != persisted_default do
        case Store.set_default_host_id(store, default_host_id) do
          :ok ->
            :ok

          {:error, reason} ->
            Logger.warning(
              "Failed to persist default host #{default_host_id}: #{inspect(reason)}"
            )
        end
      end

      {:ok,
       %{
         profiles: profiles,
         default_host_id: default_host_id,
         store: store,
         preferences: persisted_prefs,
         usage_key: usage_key,
         saved_usage: Map.take(saved_usage, Map.keys(profiles)),
         file_usage: file_usage
       }}
    else
      {:error, reason} ->
        {:stop, {:host_registry_init_failed, reason}}
    end
  end

  @impl true
  def terminate(_reason, %{store: store}) when not is_nil(store) do
    _ = Store.close(store)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  @impl true
  def handle_call(:list_public, _from, state) do
    list =
      state.profiles
      |> Map.values()
      |> Enum.sort_by(& &1.id)
      |> Enum.map(&HostProfile.public_summary(&1, state.default_host_id))

    {:reply, list, state}
  end

  def handle_call(:default_host_id, _from, state) do
    {:reply, state.default_host_id, state}
  end

  def handle_call({:set_default_host, host_id}, _from, state) do
    case Map.get(state.profiles, host_id) do
      %HostProfile{enabled?: true} ->
        case persist_default(state.store, host_id) do
          :ok -> {:reply, :ok, %{state | default_host_id: host_id}}
          {:error, reason} -> {:reply, {:error, reason}, state}
        end

      %HostProfile{enabled?: false} ->
        {:reply, {:error, :host_disabled}, state}

      nil ->
        {:reply, {:error, :unknown_host}, state}
    end
  end

  def handle_call({:fetch_enabled, host_id}, _from, state) do
    case Map.get(state.profiles, host_id) do
      %HostProfile{enabled?: true} = profile -> {:reply, {:ok, profile}, state}
      %HostProfile{enabled?: false} -> {:reply, {:error, :host_disabled}, state}
      nil -> {:reply, {:error, :unknown_host}, state}
    end
  end

  def handle_call({:fetch, host_id}, _from, state) do
    {:reply, fetch_profile(state, host_id), state}
  end

  def handle_call({:approve_ssh_key, host_id, revision, key_info}, _from, state) do
    result =
      case Map.get(state.profiles, host_id) do
        %HostProfile{
          kind: :ssh,
          enabled?: true,
          revision: ^revision,
          ssh_host: host,
          ssh_port: port
        } = profile
        when key_info.host == host and key_info.port == port ->
          RexWeb.SSH.Trust.approve_host_key(
            key_info,
            RexWeb.SSH.Trust.known_hosts_path(profile.known_hosts_path)
          )

        _ ->
          {:error, :host_reconfigured}
      end

    {:reply, result, state}
  end

  def handle_call({:reset_ssh_key, host_id}, _from, state) do
    with %HostProfile{kind: :ssh} = profile <- Map.get(state.profiles, host_id),
         path = RexWeb.SSH.Trust.known_hosts_path(profile.known_hosts_path),
         :ok <- RexWeb.SSH.Trust.reset_host_key(profile.ssh_host, profile.ssh_port, path) do
      notify_change(profile)
      {:reply, :ok, put_in(state.profiles[host_id], revise(profile))}
    else
      {:error, _} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :not_an_ssh_host}, state}
    end
  end

  def handle_call({:save_host, profile, expected_revision, usage}, _from, state) do
    id = profile.id
    previous = Map.get(state.profiles, id)

    with :ok <- check_revision(previous, expected_revision),
         {:ok, change} <- usage_change(state, id, usage),
         # A new host must not take over settings left in the database under its id.
         change = if(is_nil(previous) and change == :keep, do: :delete, else: change),
         profile = retain_or_revise(profile, previous),
         :ok <-
           in_transaction(state.store, fn store ->
             with :ok <- Store.upsert_host_profile(store, HostProfile.to_storage_map(profile)),
                  do: write_usage(store, state.usage_key, id, change)
           end) do
      next_profiles = Map.put(state.profiles, id, profile)

      next_default =
        cond do
          is_nil(state.default_host_id) and profile.enabled? ->
            _ = persist_default(state.store, id)
            id

          state.default_host_id == id and not profile.enabled? ->
            fallback = first_enabled_id(next_profiles)
            _ = persist_default(state.store, fallback)
            fallback

          true ->
            state.default_host_id
        end

      next =
        apply_usage(%{state | profiles: next_profiles, default_host_id: next_default}, id, change)

      if previous && previous.revision != profile.revision, do: notify_change(previous)
      notify_usage_change(state, next, id)
      {:reply, {:ok, profile}, next}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:remove_profile, host_id}, _from, %{default_host_id: host_id} = state) do
    {:reply, {:error, :cannot_remove_default_host}, state}
  end

  def handle_call({:remove_profile, host_id}, _from, state) do
    removed =
      in_transaction(state.store, fn store ->
        with :ok <- Store.delete_host_profile(store, host_id),
             do: Store.delete_token_usage(store, host_id)
      end)

    case removed do
      :ok ->
        next = %{
          state
          | profiles: Map.delete(state.profiles, host_id),
            saved_usage: Map.delete(state.saved_usage, host_id),
            file_usage: Map.delete(state.file_usage, host_id)
        }

        if profile = state.profiles[host_id], do: notify_change(profile)
        notify_usage_change(state, next, host_id)
        {:reply, :ok, next}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:put_token_usage, host_id, usage}, _from, state) do
    with {:ok, _profile} <- fetch_profile(state, host_id),
         {:ok, change} <- usage_change(state, host_id, usage),
         :ok <- in_transaction(state.store, &write_usage(&1, state.usage_key, host_id, change)) do
      next = apply_usage(state, host_id, change)
      notify_usage_change(state, next, host_id)
      {:reply, :ok, next}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:token_usage_public, host_id}, _from, state) do
    public =
      with %Settings{} = settings <- usage_settings(state, host_id) do
        token = if settings.token, do: :saved, else: :unreadable
        %{url: settings.url, token: token, source: settings.source}
      end

    {:reply, public, state}
  end

  def handle_call(:list_token_usage, _from, state) do
    list =
      for {id, %HostProfile{enabled?: true}} <- Enum.sort(state.profiles),
          %Settings{token: %Secret{}} = settings <- [usage_settings(state, id)],
          do: settings

    {:reply, list, state}
  end

  def handle_call({:get_preference, key}, _from, state) do
    {:reply, Map.get(state.preferences, key), state}
  end

  def handle_call({:put_preference, key, value}, _from, state) do
    write_preference(state, key, value)
  end

  def handle_call({:update_preference, key, update}, _from, state) do
    case update.(Map.get(state.preferences, key)) do
      {:ok, value} -> write_preference(state, key, value)
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  # --- Helpers ---

  defp fetch_profile(state, host_id) do
    case state.profiles[host_id] do
      %HostProfile{} = profile -> {:ok, profile}
      nil -> {:error, :unknown_host}
    end
  end

  # Settings from the config file cover saved ones for as long as the file sets them.
  defp usage_settings(state, host_id), do: state.file_usage[host_id] || state.saved_usage[host_id]

  # Compares checked input with the current settings and says what to write.
  defp usage_change(_state, _host_id, nil), do: {:ok, :keep}

  defp usage_change(state, host_id, _usage) when is_map_key(state.file_usage, host_id),
    do: {:error, :token_usage_from_file}

  defp usage_change(_state, _host_id, {:error, reason}), do: {:error, reason}
  defp usage_change(_state, _host_id, {:ok, :remove}), do: {:ok, :delete}

  defp usage_change(state, host_id, {:ok, %{url: url, token: nil}}) do
    case state.saved_usage[host_id] do
      %Settings{url: ^url, token: %Secret{}} -> {:ok, :keep}
      _ -> {:error, :token_required}
    end
  end

  defp usage_change(_state, host_id, {:ok, %{url: url, token: token}}),
    do: {:ok, {:put, %Settings{host_id: host_id, url: url, token: token, source: :saved}}}

  defp write_usage(_store, _key, _host_id, :keep), do: :ok
  defp write_usage(store, _key, host_id, :delete), do: Store.delete_token_usage(store, host_id)
  defp write_usage(_store, nil, _host_id, {:put, _}), do: {:error, :secret_key_base_missing}

  defp write_usage(store, key, host_id, {:put, settings}) do
    Store.put_token_usage(store, host_id, settings.url, Secret.seal(settings.token, key, host_id))
  end

  defp apply_usage(state, _host_id, :keep), do: state

  defp apply_usage(state, host_id, :delete),
    do: %{state | saved_usage: Map.delete(state.saved_usage, host_id)}

  defp apply_usage(state, host_id, {:put, settings}),
    do: %{state | saved_usage: Map.put(state.saved_usage, host_id, settings)}

  defp in_transaction(nil, _fun), do: :ok
  defp in_transaction(store, fun), do: Store.transaction(store, fn -> fun.(store) end)

  defp write_preference(state, key, value) do
    case persist_preference(state.store, key, value) do
      :ok -> {:reply, :ok, %{state | preferences: Map.put(state.preferences, key, value)}}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp maybe_open_store(nil), do: {:ok, nil}
  defp maybe_open_store(path), do: Store.open(path)

  defp load_from_store(nil), do: {:ok, %{}, nil, %{}}

  defp load_from_store(store) do
    with {:ok, raw_profiles} <- Store.list_host_profiles(store),
         {:ok, default_id} <- Store.get_default_host_id(store),
         {:ok, prefs} <- Store.list_preferences(store) do
      profiles =
        Enum.reduce(raw_profiles, %{}, fn attrs, acc ->
          case HostProfile.new(attrs) do
            {:ok, profile} ->
              Map.put(acc, profile.id, profile)

            {:error, reason} ->
              Logger.warning(
                "Skipping invalid persisted host profile #{inspect(Map.get(attrs, "id"))}: #{inspect(reason)}"
              )

              acc
          end
        end)

      {:ok, profiles, default_id, prefs}
    end
  end

  defp load_token_usage(nil, _key), do: {:ok, %{}}

  defp load_token_usage(store, key) do
    with {:ok, rows} <- Store.list_token_usage(store) do
      {:ok,
       Map.new(rows, fn {host_id, url, sealed} ->
         token =
           case Secret.open(sealed, key, host_id) do
             {:ok, token} -> token
             :error -> nil
           end

         {host_id, %Settings{host_id: host_id, url: url, token: token, source: :saved}}
       end)}
    end
  end

  # `profiles` are the checked entries of the config, in the same order.
  defp read_file_token_usage(raw, profiles) do
    raw
    |> declared_hosts()
    |> Enum.zip(profiles)
    |> Enum.reduce_while({:ok, %{}}, fn {attrs, %{id: id}}, {:ok, acc} ->
      case Settings.from_config(id, attrs) do
        {:ok, nil} -> {:cont, {:ok, acc}}
        {:ok, settings} -> {:cont, {:ok, Map.put(acc, id, settings)}}
        {:error, reason} -> {:halt, {:error, {:invalid_token_usage, id, reason}}}
      end
    end)
  end

  defp declared_hosts(nil), do: []
  defp declared_hosts(list) when is_list(list), do: list
  defp declared_hosts(map), do: Map.get(map, "hosts") || Map.get(map, :hosts)

  defp parse_explicit_profiles(nil), do: {:ok, []}

  defp parse_explicit_profiles(list) when is_list(list) do
    validate_profile_list(list, [], MapSet.new())
  end

  defp parse_explicit_profiles(_), do: {:error, :invalid_profiles_option}

  defp validate_profile_list([], acc, _seen), do: {:ok, Enum.reverse(acc)}

  defp validate_profile_list([attrs | rest], acc, seen) do
    case HostProfile.new(attrs) do
      {:ok, %HostProfile{id: id} = profile} ->
        if MapSet.member?(seen, id) do
          {:error, {:duplicate_host_id, id}}
        else
          validate_profile_list(rest, [profile | acc], MapSet.put(seen, id))
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp validate_default_host_ref(nil, _profiles), do: :ok

  defp validate_default_host_ref(default_id, profiles) do
    case Enum.find(profiles, &(&1.id == default_id)) do
      %HostProfile{enabled?: true} -> :ok
      %HostProfile{enabled?: false} -> {:error, {:default_host_disabled, default_id}}
      nil -> {:error, {:unknown_default_host, default_id}}
    end
  end

  defp merge_profiles(map, list) do
    Enum.reduce(list, map, fn %HostProfile{id: id} = p, acc -> Map.put(acc, id, p) end)
  end

  defp maybe_seed_local(profiles, _no_local?, true), do: profiles
  defp maybe_seed_local(profiles, true, _explicit?), do: profiles

  defp maybe_seed_local(profiles, false, false) when map_size(profiles) == 0 do
    {:ok, local} =
      HostProfile.new(%{
        id: "local",
        name: "Local Rex",
        kind: :local_unix,
        socket_path: Config.rex_socket(),
        enabled?: true
      })

    %{"local" => local}
  end

  defp maybe_seed_local(profiles, _no_local?, _explicit?), do: profiles

  defp resolve_default_host(decl_default, persisted_default, profiles) do
    cond do
      is_binary(decl_default) and enabled_in?(profiles, decl_default) ->
        decl_default

      is_binary(persisted_default) and enabled_in?(profiles, persisted_default) ->
        persisted_default

      enabled_in?(profiles, "local") ->
        "local"

      true ->
        first_enabled_id(profiles)
    end
  end

  defp enabled_in?(profiles, id) do
    match?(%HostProfile{enabled?: true}, Map.get(profiles, id))
  end

  defp first_enabled_id(profiles) do
    profiles
    |> Map.values()
    |> Enum.filter(& &1.enabled?)
    |> Enum.sort_by(& &1.id)
    |> case do
      [first | _] -> first.id
      [] -> nil
    end
  end

  defp persist_declarative(nil, _profiles), do: :ok

  defp persist_declarative(store, profiles) do
    Enum.each(profiles, fn p ->
      case Store.upsert_host_profile(store, HostProfile.to_storage_map(p)) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.warning("Failed to persist declarative host #{p.id}: #{inspect(reason)}")
      end
    end)
  end

  defp persist_default(nil, _id), do: :ok
  defp persist_default(store, id), do: Store.set_default_host_id(store, id)

  defp persist_preference(nil, _key, _value), do: :ok
  defp persist_preference(store, key, value), do: Store.put_preference(store, key, value)

  defp resolve_ssh_socket(host_id, revision) do
    if Process.whereis(RexWeb.SSH.Manager) do
      RexWeb.SSH.Manager.local_socket(host_id, revision: revision)
    else
      {:error, :ssh_tunnel_not_started}
    end
  end

  defp revise(profile), do: %{profile | revision: System.unique_integer([:positive, :monotonic])}

  defp retain_or_revise(profile, nil), do: revise(profile)

  defp retain_or_revise(profile, previous) do
    # Compare connection settings while allowing cosmetic edits to keep a connection.
    if Map.drop(profile, [:name, :revision]) == Map.drop(previous, [:name, :revision]) do
      %{profile | revision: previous.revision}
    else
      revise(profile)
    end
  end

  defp check_revision(_, nil), do: :ok
  defp check_revision(%HostProfile{revision: revision}, revision), do: :ok
  defp check_revision(_, _), do: {:error, :host_reconfigured}

  defp notify_change(profile) do
    Phoenix.PubSub.broadcast(
      RexWeb.PubSub,
      "host_profiles",
      {:host_profile_changed, profile.id, profile.revision}
    )
  end

  defp notify_usage_change(before, now, host_id) do
    if usage_view(before, host_id) != usage_view(now, host_id) do
      Phoenix.PubSub.broadcast(
        RexWeb.PubSub,
        "token_usage_settings",
        :token_usage_settings_changed
      )
    end
  end

  defp usage_view(state, host_id) do
    if settings = usage_settings(state, host_id),
      do: {settings, state.profiles[host_id].enabled?}
  end
end
