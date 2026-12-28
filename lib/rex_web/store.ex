defmodule RexWeb.Store do
  @moduledoc """
  Minimal SQLite persistence layer for RexWeb host profiles and operator preferences (M27).

  Security invariants:
  - Uses WAL mode and parameterized queries exclusively.
  - Enforces restrictive permissions (`0700` directory, `0600` database file) when
    backed by a filesystem path.
  - Never stores private key material, passwords, or session cookies; SSH profiles
    store only non-secret metadata and mounted file path references.
  - Holds one kind of secret: the token_flow access token of a host, and only encrypted
    (`RexWeb.TokenUsage.Secret`). The key comes from `SECRET_KEY_BASE` and is not stored here.
  """

  alias Exqlite.Sqlite3

  @type conn :: Sqlite3.db()

  @schema_sql """
  CREATE TABLE IF NOT EXISTS host_profiles (
    id TEXT PRIMARY KEY NOT NULL,
    name TEXT NOT NULL,
    kind TEXT NOT NULL,
    config_json TEXT NOT NULL,
    enabled INTEGER NOT NULL DEFAULT 1,
    updated_at INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS operator_preferences (
    key TEXT PRIMARY KEY NOT NULL,
    value_json TEXT NOT NULL,
    updated_at INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS token_usage_settings (
    host_id TEXT PRIMARY KEY NOT NULL,
    url TEXT NOT NULL,
    sealed_token BLOB NOT NULL,
    updated_at INTEGER NOT NULL
  );
  """

  @spec open(String.t()) :: {:ok, conn()} | {:error, term()}
  def open(":memory:") do
    with {:ok, conn} <- Sqlite3.open(":memory:"),
         :ok <- initialize(conn) do
      {:ok, conn}
    end
  end

  def open(path) when is_binary(path) and byte_size(path) > 0 do
    dir = Path.dirname(path)

    with :ok <- File.mkdir_p(dir),
         :ok <- chmod_if_possible(dir, 0o700),
         {:ok, conn} <- Sqlite3.open(path),
         :ok <- chmod_if_possible(path, 0o600),
         :ok <- initialize(conn) do
      {:ok, conn}
    end
  end

  @spec close(conn()) :: :ok | {:error, term()}
  def close(conn), do: Sqlite3.close(conn)

  @doc "Runs `fun` in a transaction, which is undone unless `fun` returns `:ok`."
  @spec transaction(conn(), (-> :ok | {:error, term()})) :: :ok | {:error, term()}
  def transaction(conn, fun) when is_function(fun, 0) do
    with :ok <- Sqlite3.execute(conn, "BEGIN IMMEDIATE") do
      try do
        with :ok <- fun.(), do: Sqlite3.execute(conn, "COMMIT")
      after
        # Still open when `fun` or the commit failed, or when `fun` raised.
        if Sqlite3.transaction_status(conn) == {:ok, :transaction},
          do: Sqlite3.execute(conn, "ROLLBACK")
      end
    end
  end

  # --- Host Profiles ---

  @spec list_host_profiles(conn()) :: {:ok, [map()]} | {:error, term()}
  def list_host_profiles(conn) do
    sql = "SELECT id, name, kind, config_json, enabled FROM host_profiles ORDER BY id ASC"

    with {:ok, rows} <- query_all(conn, sql, []) do
      profiles =
        Enum.map(rows, fn [id, name, kind, config_json, enabled] ->
          config =
            case Jason.decode(config_json) do
              {:ok, map} when is_map(map) -> map
              _ -> %{}
            end

          config
          |> Map.put("id", id)
          |> Map.put("name", name)
          |> Map.put("kind", kind)
          |> Map.put("enabled", enabled == 1)
        end)

      {:ok, profiles}
    end
  end

  @spec upsert_host_profile(conn(), map()) :: :ok | {:error, term()}
  def upsert_host_profile(conn, attrs) when is_map(attrs) do
    id = Map.fetch!(attrs, :id)
    name = Map.fetch!(attrs, :name)
    kind = attrs |> Map.fetch!(:kind) |> to_string()
    enabled = if Map.get(attrs, :enabled?, true), do: 1, else: 0
    config_json = attrs |> Map.get(:config, %{}) |> Jason.encode!()
    now = System.system_time(:second)

    sql = """
    INSERT INTO host_profiles (id, name, kind, config_json, enabled, updated_at)
    VALUES (?1, ?2, ?3, ?4, ?5, ?6)
    ON CONFLICT(id) DO UPDATE SET
      name = excluded.name,
      kind = excluded.kind,
      config_json = excluded.config_json,
      enabled = excluded.enabled,
      updated_at = excluded.updated_at
    """

    exec_params(conn, sql, [id, name, kind, config_json, enabled, now])
  end

  @spec delete_host_profile(conn(), String.t()) :: :ok | {:error, term()}
  def delete_host_profile(conn, id) when is_binary(id) do
    exec_params(conn, "DELETE FROM host_profiles WHERE id = ?1", [id])
  end

  # --- Token Usage Settings ---

  @spec list_token_usage(conn()) ::
          {:ok, [{host_id :: String.t(), url :: String.t(), sealed_token :: binary()}]}
          | {:error, term()}
  def list_token_usage(conn) do
    sql = "SELECT host_id, url, sealed_token FROM token_usage_settings ORDER BY host_id ASC"

    with {:ok, rows} <- query_all(conn, sql, []), do: {:ok, Enum.map(rows, &List.to_tuple/1)}
  end

  @doc "Saves a host's token_flow URL and its token, which must already be encrypted."
  @spec put_token_usage(conn(), String.t(), String.t(), binary()) :: :ok | {:error, term()}
  def put_token_usage(conn, host_id, url, sealed_token) do
    now = System.system_time(:second)

    sql = """
    INSERT INTO token_usage_settings (host_id, url, sealed_token, updated_at)
    VALUES (?1, ?2, ?3, ?4)
    ON CONFLICT(host_id) DO UPDATE SET
      url = excluded.url,
      sealed_token = excluded.sealed_token,
      updated_at = excluded.updated_at
    """

    exec_params(conn, sql, [host_id, url, {:blob, sealed_token}, now])
  end

  @spec delete_token_usage(conn(), String.t()) :: :ok | {:error, term()}
  def delete_token_usage(conn, host_id) when is_binary(host_id) do
    exec_params(conn, "DELETE FROM token_usage_settings WHERE host_id = ?1", [host_id])
  end

  # --- Operator Preferences & Default Host ---

  @default_host_key "default_host_id"

  @spec get_default_host_id(conn()) :: {:ok, String.t() | nil} | {:error, term()}
  def get_default_host_id(conn) do
    case get_preference(conn, @default_host_key) do
      {:ok, id} when is_binary(id) -> {:ok, id}
      {:ok, _} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec set_default_host_id(conn(), String.t() | nil) :: :ok | {:error, term()}
  def set_default_host_id(conn, nil), do: delete_preference(conn, @default_host_key)

  def set_default_host_id(conn, id) when is_binary(id) do
    put_preference(conn, @default_host_key, id)
  end

  @spec get_preference(conn(), String.t()) :: {:ok, term() | nil} | {:error, term()}
  def get_preference(conn, key) when is_binary(key) do
    sql = "SELECT value_json FROM operator_preferences WHERE key = ?1"

    with {:ok, rows} <- query_all(conn, sql, [key]) do
      case rows do
        [[value_json]] ->
          case Jason.decode(value_json) do
            {:ok, val} -> {:ok, val}
            {:error, reason} -> {:error, reason}
          end

        [] ->
          {:ok, nil}
      end
    end
  end

  @spec put_preference(conn(), String.t(), term()) :: :ok | {:error, term()}
  def put_preference(conn, key, value) when is_binary(key) do
    value_json = Jason.encode!(value)
    now = System.system_time(:second)

    sql = """
    INSERT INTO operator_preferences (key, value_json, updated_at)
    VALUES (?1, ?2, ?3)
    ON CONFLICT(key) DO UPDATE SET
      value_json = excluded.value_json,
      updated_at = excluded.updated_at
    """

    exec_params(conn, sql, [key, value_json, now])
  end

  @spec delete_preference(conn(), String.t()) :: :ok | {:error, term()}
  def delete_preference(conn, key) when is_binary(key) do
    exec_params(conn, "DELETE FROM operator_preferences WHERE key = ?1", [key])
  end

  @spec list_preferences(conn()) :: {:ok, %{String.t() => term()}} | {:error, term()}
  def list_preferences(conn) do
    sql = "SELECT key, value_json FROM operator_preferences ORDER BY key ASC"

    with {:ok, rows} <- query_all(conn, sql, []) do
      prefs =
        Enum.reduce(rows, %{}, fn [key, value_json], acc ->
          case Jason.decode(value_json) do
            {:ok, val} -> Map.put(acc, key, val)
            _ -> acc
          end
        end)

      {:ok, prefs}
    end
  end

  # --- Internals ---

  defp initialize(conn) do
    with :ok <- Sqlite3.execute(conn, "PRAGMA journal_mode = WAL;"),
         :ok <- Sqlite3.execute(conn, "PRAGMA synchronous = NORMAL;"),
         :ok <- Sqlite3.execute(conn, "PRAGMA foreign_keys = ON;"),
         :ok <- Sqlite3.execute(conn, @schema_sql) do
      :ok
    end
  end

  defp exec_params(conn, sql, params) do
    with {:ok, stmt} <- Sqlite3.prepare(conn, sql) do
      try do
        with :ok <- Sqlite3.bind(stmt, params) do
          case Sqlite3.step(conn, stmt) do
            :done -> :ok
            {:row, _} -> :ok
            :busy -> {:error, :busy}
            {:error, reason} -> {:error, reason}
          end
        end
      after
        _ = Sqlite3.release(conn, stmt)
      end
    end
  end

  defp query_all(conn, sql, params) do
    with {:ok, stmt} <- Sqlite3.prepare(conn, sql) do
      try do
        with :ok <- Sqlite3.bind(stmt, params) do
          Sqlite3.fetch_all(conn, stmt)
        end
      after
        _ = Sqlite3.release(conn, stmt)
      end
    end
  end

  defp chmod_if_possible(path, mode) do
    case File.chmod(path, mode) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, _} -> :ok
    end
  end
end
