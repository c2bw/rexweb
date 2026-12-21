defmodule RexWeb.Auth do
  @moduledoc """
  Single-operator authentication, PBKDF2-SHA256 password verification,
  login rate limiting, active session registry (for logout revocation),
  and atomic single-use terminal grant issuance/redemption.
  """

  use GenServer

  alias RexWeb.Config

  @pbkdf2_iterations 210_000
  @pbkdf2_length 32
  @rate_limit_max_attempts 10
  @rate_limit_window_ms 60_000
  @max_rate_limit_keys 1_024
  @max_active_sessions 128

  # --- Public Password Hashing API ---

  @doc """
  Hashes a plaintext password using PBKDF2-HMAC-SHA256 with a random 16-byte salt.
  Returns a portable string of the form `pbkdf2_sha256$<iterations>$<salt_b64>$<hash_b64>`.
  """
  def hash_password(password) when is_binary(password) and byte_size(password) > 0 do
    salt = :crypto.strong_rand_bytes(16)
    derived = :crypto.pbkdf2_hmac(:sha256, password, salt, @pbkdf2_iterations, @pbkdf2_length)

    "pbkdf2_sha256$#{@pbkdf2_iterations}$#{Base.encode64(salt)}$#{Base.encode64(derived)}"
  end

  @doc """
  Verifies a plaintext password against a stored PBKDF2-SHA256 hash using
  constant-time comparison. Never accepts nil or empty hashes.
  """
  def verify_password(password, stored_hash)
      when is_binary(password) and is_binary(stored_hash) do
    case String.split(stored_hash, "$") do
      ["pbkdf2_sha256", iter_str, salt_b64, hash_b64] ->
        with {iterations, ""} when iterations >= 10_000 <- Integer.parse(iter_str),
             {:ok, salt} <- Base.decode64(salt_b64),
             {:ok, expected} <- Base.decode64(hash_b64) do
          derived = :crypto.pbkdf2_hmac(:sha256, password, salt, iterations, byte_size(expected))
          :crypto.hash_equals(derived, expected)
        else
          _ -> false
        end

      _ ->
        false
    end
  end

  def verify_password(_, _), do: false

  # --- GenServer Lifecycle ---

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Authenticates operator credentials with per-key rate limiting.
  Returns `{:ok, session_token}`, `{:error, :rate_limited}`, or `{:error, :invalid_credentials}`.
  """
  def authenticate(username, password, rate_key, server \\ __MODULE__)
      when is_binary(username) and is_binary(password) and is_binary(rate_key) do
    case GenServer.call(server, {:check_rate_limit, rate_key}) do
      :ok ->
        expected_user = Config.operator_username()
        stored_hash = Config.operator_password_hash()

        user_ok? =
          is_binary(expected_user) and
            byte_size(username) == byte_size(expected_user) and
            :crypto.hash_equals(username, expected_user)

        pass_ok? = verify_password(password, stored_hash)

        GenServer.call(server, {:complete_auth, rate_key, user_ok? and pass_ok?})

      {:error, :rate_limited} ->
        {:error, :rate_limited}
    end
  end

  @doc """
  Checks whether a session token is currently active (not logged out / revoked).
  """
  def valid_session?(session_token, server \\ __MODULE__)

  def valid_session?(session_token, server) when is_binary(session_token) do
    GenServer.call(server, {:valid_session?, session_token})
  end

  def valid_session?(_, _), do: false

  @doc """
  Revokes an active session token and notifies any registered terminal sockets
  for that session to terminate immediately.
  """
  def revoke_session(session_token, server \\ __MODULE__) when is_binary(session_token) do
    GenServer.call(server, {:revoke_session, session_token})
  end

  @doc """
  Issues a short-lived, single-use terminal grant scoped to an active session,
  Rex session ID, block ID, access mode, and monotonic generation.
  """
  def issue_grant(session_token, attrs, server \\ __MODULE__)
      when is_binary(session_token) and is_map(attrs) do
    GenServer.call(server, {:issue_grant, session_token, attrs})
  end

  @doc """
  Atomically redeems a single-use terminal grant for the given session token.
  Guarantees replay and concurrent race attempts fail.
  """
  def redeem_grant(session_token, grant_token, socket_pid, server \\ __MODULE__)
      when is_binary(session_token) and is_binary(grant_token) and is_pid(socket_pid) do
    GenServer.call(server, {:redeem_grant, session_token, grant_token, socket_pid})
  end

  def writable_socket?(session_token, socket_pid) do
    GenServer.call(__MODULE__, {:writable_socket?, session_token, socket_pid})
  end

  def session_topic(token) when is_binary(token) do
    "operator:" <> Base.url_encode64(:crypto.hash(:sha256, token), padding: false)
  end

  @doc """
  Returns current active session and socket counts (bounded metadata, no secrets).
  """
  def stats(server \\ __MODULE__) do
    GenServer.call(server, :stats)
  end

  # --- GenServer Callbacks ---

  @impl true
  def init(_opts) do
    {:ok,
     %{
       sessions: %{},
       grants: %{},
       sockets: %{},
       monitors: %{},
       writer_leases: %{},
       rate_limits: %{},
       generation: 0
     }}
  end

  @impl true
  def handle_call({:check_rate_limit, rate_key}, _from, state) do
    now = System.monotonic_time(:millisecond)
    {allowed?, state} = check_rate_limit(state, rate_key, now)

    if allowed? do
      {:reply, :ok, state}
    else
      {:reply, {:error, :rate_limited}, state}
    end
  end

  @impl true
  def handle_call({:complete_auth, rate_key, true}, _from, state) do
    now = System.monotonic_time(:millisecond)
    {allowed?, state} = check_rate_limit(state, rate_key, now)

    if not allowed? do
      {:reply, {:error, :rate_limited}, state}
    else
      token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

      ttl = Config.limit(:operator_session_ttl_ms)
      timer = Process.send_after(self(), {:expire_session, token}, ttl)

      sessions =
        state.sessions
        |> prune_expired_sessions(now)
        |> enforce_session_cap()
        |> Map.put(token, %{
          expires_at: now + ttl,
          timer: timer
        })

      rate_limits = Map.delete(state.rate_limits, rate_key)

      {:reply, {:ok, token}, %{state | sessions: sessions, rate_limits: rate_limits}}
    end
  end

  def handle_call({:complete_auth, rate_key, false}, _from, state) do
    now = System.monotonic_time(:millisecond)
    state = record_failed_attempt(state, rate_key, now)
    {:reply, {:error, :invalid_credentials}, state}
  end

  @impl true
  def handle_call({:valid_session?, token}, _from, state) do
    {:reply, active_session?(state, token), state}
  end

  @impl true
  def handle_call({:writable_socket?, token, socket_pid}, _from, state) do
    writable? =
      case Map.get(state.sockets, socket_pid) do
        %{session_token: ^token, lease_key: key} ->
          active_session?(state, token) and Map.get(state.writer_leases, key) == socket_pid

        _ ->
          false
      end

    {:reply, writable?, state}
  end

  def handle_call({:revoke_session, token}, _from, state) do
    {:reply, :ok, revoke(state, token)}
  end

  @impl true
  def handle_call({:issue_grant, session_token, attrs}, _from, state) do
    now = System.monotonic_time(:millisecond)
    state = prune_expired_grants(state, now)

    cond do
      not active_session?(state, session_token) ->
        {:reply, {:error, :unauthorized}, state}

      map_size(state.grants) >= Config.limit(:max_pending_grants) ->
        {:reply, {:error, :grant_limit_reached}, state}

      true ->
        gen = state.generation + 1
        grant_token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
        ttl = Config.limit(:grant_ttl_ms)

        grant = %{
          session_token: session_token,
          host_id: Map.get(attrs, :host_id, "local"),
          host_revision: attrs[:host_revision],
          rex_session_id: Map.fetch!(attrs, :rex_session_id),
          block_id: Map.fetch!(attrs, :block_id),
          writable: Map.get(attrs, :writable, true),
          takeover: Map.get(attrs, :takeover, false),
          generation: gen,
          expires_at: now + ttl
        }

        grants = Map.put(state.grants, grant_token, grant)

        {:reply, {:ok, %{grant: grant_token, generation: gen}},
         %{state | grants: grants, generation: gen}}
    end
  end

  @impl true
  def handle_call({:redeem_grant, session_token, grant_token, socket_pid}, _from, state) do
    now = System.monotonic_time(:millisecond)
    state = prune_expired_grants(state, now)
    max_sockets = Config.limit(:max_terminal_sockets)

    cond do
      not active_session?(state, session_token) ->
        {:reply, {:error, :unauthorized}, state}

      map_size(state.sockets) >= max_sockets ->
        {:reply, {:error, :socket_limit_reached}, state}

      true ->
        case Map.pop(state.grants, grant_token) do
          {nil, _grants} ->
            {:reply, {:error, :invalid_grant}, state}

          {grant, remaining_grants} ->
            if grant.session_token == session_token and grant.expires_at > now and
                 (is_nil(grant.host_revision) or
                    RexWeb.HostRegistry.current?(grant.host_id, grant.host_revision)) do
              ref = Process.monitor(socket_pid)
              lease_key = {grant.host_id, grant.rex_session_id, grant.block_id}
              existing_writer = Map.get(state.writer_leases, lease_key)

              {effective_writable, writer_leases} =
                cond do
                  not grant.writable ->
                    {false, state.writer_leases}

                  is_nil(existing_writer) or not Process.alive?(existing_writer) or
                      existing_writer == socket_pid ->
                    {true, Map.put(state.writer_leases, lease_key, socket_pid)}

                  grant.takeover ->
                    send(existing_writer, :writer_lease_revoked)
                    {true, Map.put(state.writer_leases, lease_key, socket_pid)}

                  true ->
                    {false, state.writer_leases}
                end

              sockets =
                Map.put(state.sockets, socket_pid, %{
                  session_token: session_token,
                  generation: grant.generation,
                  lease_key: lease_key
                })

              monitors = Map.put(state.monitors, ref, socket_pid)
              resolved_grant = %{grant | writable: effective_writable}

              {:reply, {:ok, resolved_grant},
               %{
                 state
                 | grants: remaining_grants,
                   sockets: sockets,
                   monitors: monitors,
                   writer_leases: writer_leases
               }}
            else
              {:reply, {:error, :invalid_grant}, %{state | grants: remaining_grants}}
            end
        end
    end
  end

  @impl true
  def handle_call(:stats, _from, state) do
    {:reply,
     %{
       active_sessions: map_size(state.sessions),
       pending_grants: map_size(state.grants),
       active_terminal_sockets: map_size(state.sockets)
     }, state}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, _} ->
        {:noreply, state}

      {socket_pid, monitors} ->
        {sock_info, sockets} = Map.pop(state.sockets, socket_pid)

        writer_leases =
          case sock_info do
            %{lease_key: key} ->
              if Map.get(state.writer_leases, key) == socket_pid do
                Map.delete(state.writer_leases, key)
              else
                state.writer_leases
              end

            _ ->
              state.writer_leases
          end

        {:noreply, %{state | sockets: sockets, monitors: monitors, writer_leases: writer_leases}}
    end
  end

  def handle_info({:expire_session, token}, state), do: {:noreply, revoke(state, token)}

  # --- Helpers ---

  defp active_session?(state, token) do
    case Map.get(state.sessions, token) do
      %{expires_at: expires_at} -> expires_at > System.monotonic_time(:millisecond)
      _ -> false
    end
  end

  defp revoke(state, token) do
    {session, sessions} = Map.pop(state.sessions, token)

    if session do
      Process.cancel_timer(session.timer)
      Phoenix.PubSub.broadcast(RexWeb.PubSub, session_topic(token), :operator_session_revoked)
      revoke_session_resources_async(token)
    end

    grants = Map.reject(state.grants, fn {_grant, info} -> info.session_token == token end)

    writer_leases =
      Enum.reduce(state.sockets, state.writer_leases, fn
        {pid, %{session_token: ^token, lease_key: key}}, leases ->
          send(pid, :session_revoked)
          if Map.get(leases, key) == pid, do: Map.delete(leases, key), else: leases

        _, leases ->
          leases
      end)

    %{state | sessions: sessions, grants: grants, writer_leases: writer_leases}
  end

  defp revoke_session_resources_async(token) do
    Task.start(fn ->
      if Process.whereis(RexWeb.Transfers.Manager) do
        _ = RexWeb.Transfers.Manager.revoke_session(token)
      end

      if Process.whereis(RexWeb.Forwards.Manager) do
        _ = RexWeb.Forwards.Manager.revoke_session(token)
      end
    end)
  end

  defp check_rate_limit(state, key, now) do
    attempts =
      state.rate_limits
      |> Map.get(key, [])
      |> Enum.filter(fn ts -> now - ts < @rate_limit_window_ms end)

    rate_limits =
      if attempts == [] do
        Map.delete(state.rate_limits, key)
      else
        Map.put(state.rate_limits, key, attempts)
      end

    {length(attempts) < @rate_limit_max_attempts, %{state | rate_limits: rate_limits}}
  end

  defp record_failed_attempt(state, key, now) do
    pruned =
      if map_size(state.rate_limits) >= @max_rate_limit_keys do
        state.rate_limits
        |> Enum.reduce(%{}, fn {k, timestamps}, acc ->
          fresh = Enum.filter(timestamps, fn ts -> now - ts < @rate_limit_window_ms end)
          if fresh == [], do: acc, else: Map.put(acc, k, fresh)
        end)
      else
        state.rate_limits
      end

    attempts = [now | Map.get(pruned, key, [])]

    rate_limits =
      if map_size(pruned) >= @max_rate_limit_keys and not Map.has_key?(pruned, key) do
        pruned
      else
        Map.put(pruned, key, attempts)
      end

    %{state | rate_limits: rate_limits}
  end

  defp prune_expired_sessions(sessions, now) do
    Enum.reduce(sessions, %{}, fn {tok, %{expires_at: exp, timer: timer} = info}, acc ->
      if exp > now do
        Map.put(acc, tok, info)
      else
        Process.cancel_timer(timer)
        acc
      end
    end)
  end

  defp enforce_session_cap(sessions) when map_size(sessions) < @max_active_sessions, do: sessions

  defp enforce_session_cap(sessions) do
    {oldest_tok, %{timer: timer}} = Enum.min_by(sessions, fn {_tok, info} -> info.expires_at end)
    Process.cancel_timer(timer)
    Map.delete(sessions, oldest_tok)
  end

  defp prune_expired_grants(state, now) do
    grants =
      state.grants
      |> Enum.filter(fn {_k, v} -> v.expires_at > now end)
      |> Map.new()

    %{state | grants: grants}
  end
end
