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
  """

  use GenServer

  alias RexWeb.{Config, HostProfile, Store}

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
    case fetch_enabled(host_id, server) do
      {:ok, %HostProfile{kind: :bridge, socket_path: path, expected_host_id: host_id_ref}} ->
        case RexEx.Endpoint.bridge(path, host_id_ref, data: true) do
          {:ok, endpoint} -> {:ok, [endpoint: endpoint]}
          {:error, reason} -> {:error, reason}
        end

      {:ok, %HostProfile{kind: :ssh, expected_host_id: nil}} ->
        {:error, :rex_host_identity_unpinned}

      {:ok, %HostProfile{kind: :ssh, expected_host_id: host_id_ref}} ->
        case resolve_ssh_socket(host_id) do
          {:ok, local_sock} ->
            case RexEx.Endpoint.bridge(local_sock, host_id_ref, data: true) do
              {:ok, endpoint} -> {:ok, [endpoint: endpoint]}
              {:error, reason} -> {:error, reason}
            end

          {:error, reason} ->
            {:error, reason}
        end

      {:ok, %HostProfile{kind: :local_unix, socket_path: nil}} ->
        {:ok, []}

      {:ok, %HostProfile{kind: :local_unix, socket_path: socket}} ->
        {:ok, [socket: socket]}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec put_profile(map(), GenServer.server()) :: {:ok, HostProfile.t()} | {:error, atom()}
  def put_profile(attrs, server \\ __MODULE__) when is_map(attrs) do
    GenServer.call(server, {:put_profile, attrs})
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
    raw_hosts = Map.get(map, "hosts") || Map.get(map, :hosts)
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
    db_path = Keyword.get(opts, :db_path, Config.db_path())
    no_local_host? = Keyword.get(opts, :no_local_host?, Config.no_local_host?())

    declarative_raw =
      Keyword.get_lazy(opts, :declarative_hosts, fn -> Config.declarative_hosts() end)

    with {:ok, store} <- maybe_open_store(db_path),
         {:ok, persisted_profiles, persisted_default, persisted_prefs} <-
           load_from_store(store),
         {:ok, %{profiles: decl_profiles, default_host: decl_default}} <-
           validate_declarative_config(declarative_raw),
         {:ok, explicit_profiles} <- parse_explicit_profiles(Keyword.get(opts, :profiles)) do
      profiles =
        persisted_profiles
        |> merge_profiles(decl_profiles)
        |> merge_profiles(explicit_profiles)
        |> maybe_seed_local(no_local_host?, Keyword.has_key?(opts, :profiles))

      persist_declarative(store, decl_profiles)

      default_host_id =
        resolve_default_host(decl_default, persisted_default, profiles)

      if store && default_host_id && default_host_id != persisted_default do
        _ = Store.set_default_host_id(store, default_host_id)
      end

      {:ok,
       %{
         profiles: profiles,
         default_host_id: default_host_id,
         store: store,
         preferences: persisted_prefs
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
    case Map.get(state.profiles, host_id) do
      %HostProfile{} = profile -> {:reply, {:ok, profile}, state}
      nil -> {:reply, {:error, :unknown_host}, state}
    end
  end

  def handle_call({:put_profile, attrs}, _from, state) do
    case HostProfile.new(attrs) do
      {:ok, profile} ->
        case persist_profile(state.store, profile) do
          :ok ->
            next_profiles = Map.put(state.profiles, profile.id, profile)

            next_default =
              cond do
                is_nil(state.default_host_id) and profile.enabled? ->
                  _ = persist_default(state.store, profile.id)
                  profile.id

                state.default_host_id == profile.id and not profile.enabled? ->
                  fallback = first_enabled_id(next_profiles)
                  _ = persist_default(state.store, fallback)
                  fallback

                true ->
                  state.default_host_id
              end

            {:reply, {:ok, profile},
             %{state | profiles: next_profiles, default_host_id: next_default}}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:remove_profile, host_id}, _from, %{default_host_id: host_id} = state) do
    {:reply, {:error, :cannot_remove_default_host}, state}
  end

  def handle_call({:remove_profile, host_id}, _from, state) do
    case delete_persisted_profile(state.store, host_id) do
      :ok ->
        maybe_disconnect_ssh_tunnel(host_id)
        {:reply, :ok, %{state | profiles: Map.delete(state.profiles, host_id)}}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:get_preference, key}, _from, state) do
    {:reply, Map.get(state.preferences, key), state}
  end

  def handle_call({:put_preference, key, value}, _from, state) do
    case persist_preference(state.store, key, value) do
      :ok -> {:reply, :ok, %{state | preferences: Map.put(state.preferences, key, value)}}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  # --- Helpers ---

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
            {:ok, profile} -> Map.put(acc, profile.id, profile)
            {:error, _} -> acc
          end
        end)

      {:ok, profiles, default_id, prefs}
    end
  end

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
      _ = Store.upsert_host_profile(store, HostProfile.to_storage_map(p))
    end)
  end

  defp persist_profile(nil, _profile), do: :ok

  defp persist_profile(store, profile),
    do: Store.upsert_host_profile(store, HostProfile.to_storage_map(profile))

  defp delete_persisted_profile(nil, _id), do: :ok
  defp delete_persisted_profile(store, id), do: Store.delete_host_profile(store, id)

  defp persist_default(nil, _id), do: :ok
  defp persist_default(store, id), do: Store.set_default_host_id(store, id)

  defp persist_preference(nil, _key, _value), do: :ok
  defp persist_preference(store, key, value), do: Store.put_preference(store, key, value)

  defp resolve_ssh_socket(host_id) do
    if Process.whereis(RexWeb.SSH.Manager) do
      RexWeb.SSH.Manager.local_socket(host_id)
    else
      {:error, :ssh_tunnel_not_started}
    end
  end

  defp maybe_disconnect_ssh_tunnel(host_id) do
    if Process.whereis(RexWeb.SSH.Manager) do
      _ = RexWeb.SSH.Manager.disconnect(host_id)
    end

    :ok
  end
end
