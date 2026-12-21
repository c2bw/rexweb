defmodule RexWeb.Transfers.Manager do
  @moduledoc """
  Bounded single-file download manager backed by `RexEx.Files.download/5` and
  one-time scoped download tokens (P0 #3 / M15).

  Security & reliability invariants:
  - Validates literal absolute paths only; rejects relative paths, `..` traversal,
    null bytes, and oversized paths before invoking `RexEx.Files.download/5`.
  - Connects strictly to the resolved `host_id` socket via `RexWeb.HostRegistry`.
  - Stages downloads in a private `0700` per-transfer directory and issues an
    atomic single-use download token scoped to the operator's auth session.
  - Schedules an independent `Process.send_after` timer per token so expired
    staged files are deleted automatically even if no subsequent request arrives.
  - Supports progress updates, explicit cancellation, and immediate logout cleanup.
  - Uploads remain explicitly blocked (`{:error, :uploads_blocked_in_sdk}`) pending
    a safe no-overwrite upload contract in `rex_ex`.
  """

  use GenServer

  alias RexWeb.{Config, HostRegistry}

  @max_active 4
  @max_bytes 50 * 1024 * 1024
  @token_ttl_ms 60_000
  @max_path_bytes 4096
  @max_history 20

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @spec validate_remote_path(String.t()) :: {:ok, String.t()} | {:error, atom()}
  def validate_remote_path(path) when is_binary(path) do
    segments = String.split(path, "/")

    cond do
      byte_size(path) == 0 or byte_size(path) > @max_path_bytes ->
        {:error, :invalid_path}

      not String.valid?(path) or String.contains?(path, <<0>>) ->
        {:error, :invalid_path}

      not String.starts_with?(path, "/") ->
        {:error, :relative_path_rejected}

      String.ends_with?(path, "/") ->
        {:error, :invalid_path}

      Enum.any?(segments, &(&1 == "..")) ->
        {:error, :path_traversal_rejected}

      Enum.any?(segments, &(&1 == ".")) ->
        {:error, :invalid_path}

      true ->
        {:ok, path}
    end
  end

  def validate_remote_path(_), do: {:error, :invalid_path}

  @spec sanitize_filename(String.t()) :: String.t()
  def sanitize_filename(path) when is_binary(path) do
    base = Path.basename(path)

    cleaned =
      base
      |> String.replace(~r/[^A-Za-z0-9._\-+@ ]/u, "_")
      |> String.trim()
      |> String.slice(0, 128)

    if cleaned in ["", ".", ".."], do: "download.bin", else: cleaned
  end

  @doc """
  Starts a bounded asynchronous download via `RexEx.Files.download/5` into a
  private `0700` staging directory. Notifies `notify_pid` (if provided) with
  `{:transfer_update, public_transfer}` as progress, ready, failed, or cancelled
  events occur.
  """
  @spec start_download(String.t(), map(), keyword()) :: {:ok, map()} | {:error, atom()}
  def start_download(session_token, attrs, opts \\ [])
      when is_binary(session_token) and is_map(attrs) do
    server = Keyword.get(opts, :server, __MODULE__)
    GenServer.call(server, {:start_download, session_token, attrs, opts}, 10_000)
  end

  @spec list_transfers(String.t(), GenServer.server()) :: [map()]
  def list_transfers(session_token, server \\ __MODULE__) when is_binary(session_token) do
    GenServer.call(server, {:list_transfers, session_token})
  end

  @spec cancel_transfer(String.t(), String.t(), GenServer.server()) :: :ok | {:error, atom()}
  def cancel_transfer(session_token, transfer_id, server \\ __MODULE__)
      when is_binary(session_token) and is_binary(transfer_id) do
    GenServer.call(server, {:cancel_transfer, session_token, transfer_id})
  end

  @spec register_staged_download(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, atom()}
  def register_staged_download(session_token, staged_path, filename, opts \\ [])
      when is_binary(session_token) and is_binary(staged_path) and is_binary(filename) do
    server = Keyword.get(opts, :server, __MODULE__)
    GenServer.call(server, {:register, session_token, staged_path, filename, opts})
  end

  @spec redeem_download(String.t(), String.t(), GenServer.server()) ::
          {:ok, %{staged_path: String.t(), filename: String.t(), dir: String.t() | nil}}
          | {:error, atom()}
  def redeem_download(token, session_token, server \\ __MODULE__)
      when is_binary(token) and is_binary(session_token) do
    GenServer.call(server, {:redeem, token, session_token})
  end

  @spec revoke_session(String.t(), GenServer.server()) :: :ok
  def revoke_session(session_token, server \\ __MODULE__) when is_binary(session_token) do
    GenServer.call(server, {:revoke_session, session_token})
  end

  @spec request_upload(term()) :: {:error, :uploads_blocked_in_sdk}
  def request_upload(_attrs), do: {:error, :uploads_blocked_in_sdk}

  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    :ok = HostRegistry.subscribe()

    staging_root =
      RexWeb.SSH.Trust.make_exclusive_private_dir(System.tmp_dir!(), "rexweb-dl-root")

    {:ok,
     %{
       tokens: %{},
       transfers: %{},
       worker_monitors: %{},
       staging_root: staging_root,
       default_backend: Keyword.get(opts, :backend)
     }}
  end

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.transfers, fn {_id, tr} ->
      if is_pid(tr.worker_pid) and Process.alive?(tr.worker_pid) do
        Process.exit(tr.worker_pid, :kill)
      end

      cleanup_files(tr.staged_path, tr.staging_dir)
    end)

    Enum.each(state.tokens, fn {_tok, entry} ->
      if entry.timer_ref, do: Process.cancel_timer(entry.timer_ref)
      cleanup_files(entry.staged_path, entry.staging_dir)
    end)

    if is_binary(state.staging_root), do: _ = File.rm_rf(state.staging_root)
    :ok
  end

  @impl true
  def handle_call({:start_download, session_token, attrs, opts}, _from, state) do
    host_id = Map.get(attrs, :host_id) || Map.get(attrs, "host_id") || "local"
    session_id = Map.get(attrs, :session_id) || Map.get(attrs, "session_id")
    block_id = Map.get(attrs, :block_id) || Map.get(attrs, "block_id")
    remote_path = Map.get(attrs, :remote_path) || Map.get(attrs, "remote_path")
    expected_sha256 = Map.get(attrs, :sha256) || Map.get(attrs, "sha256")
    ttl_ms = Keyword.get(opts, :ttl_ms, @token_ttl_ms)
    notify_pid = Keyword.get(opts, :notify_pid)
    backend = Keyword.get(opts, :backend) || state.default_backend || Config.rex_backend()

    with :ok <- validate_host_id(host_id),
         :ok <- validate_ttl_ms(ttl_ms),
         {:ok, normalized_sha} <- validate_optional_sha256(expected_sha256),
         {:ok, valid_path} <- validate_remote_path(remote_path),
         {:ok, client_opts, revision} <- HostRegistry.connection_opts(host_id),
         :ok <- validate_transfer_target(session_id, block_id),
         :ok <- check_transfer_limit(state),
         id = "dl-" <> Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false),
         filename = sanitize_filename(valid_path),
         staging_dir = Path.join(state.staging_root, id),
         :ok <- create_staging_dir(staging_dir) do
      dest_path = Path.join(staging_dir, filename)
      manager_pid = self()

      worker_pid =
        spawn_link(fn ->
          run_download_worker(
            manager_pid,
            id,
            backend,
            client_opts,
            session_id,
            block_id,
            valid_path,
            dest_path,
            normalized_sha
          )
        end)

      mon = Process.monitor(worker_pid)

      transfer = %{
        id: id,
        session_token: session_token,
        host_id: host_id,
        host_revision: revision,
        session_id: session_id,
        block_id: block_id,
        filename: filename,
        staging_dir: staging_dir,
        staged_path: dest_path,
        worker_pid: worker_pid,
        notify_pid: notify_pid,
        ttl_ms: ttl_ms,
        status: :downloading,
        received_bytes: 0,
        total_bytes: nil,
        bytes: nil,
        sha256: nil,
        download_token: nil,
        error: nil,
        created_at: System.monotonic_time()
      }

      {:reply, {:ok, public_transfer(transfer)},
       %{
         state
         | transfers: Map.put(state.transfers, id, transfer),
           worker_monitors: Map.put(state.worker_monitors, mon, id)
       }}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:list_transfers, session_token}, _from, state) do
    list =
      state.transfers
      |> Map.values()
      |> Enum.filter(&(&1.session_token == session_token))
      |> Enum.map(&public_transfer/1)

    {:reply, list, state}
  end

  def handle_call({:cancel_transfer, session_token, transfer_id}, _from, state) do
    case Map.get(state.transfers, transfer_id) do
      %{session_token: ^session_token, status: status} = tr
      when status in [:downloading, :ready] ->
        {:reply, :ok, cancel_transfer_record(state, tr)}

      %{session_token: ^session_token} ->
        {:reply, {:error, :not_cancellable}, state}

      nil ->
        {:reply, {:error, :not_found}, state}

      _other ->
        {:reply, {:error, :unauthorized}, state}
    end
  end

  def handle_call({:register, session_token, staged_path, filename, opts}, _from, state) do
    ttl_ms = Keyword.get(opts, :ttl_ms, @token_ttl_ms)
    staging_dir = Keyword.get(opts, :staging_dir)

    with :ok <- validate_ttl_ms(ttl_ms),
         :ok <- check_transfer_limit(state),
         {:ok, %{type: :regular, size: size}} <- File.lstat(staged_path) do
      if size > @max_bytes do
        cleanup_files(staged_path, staging_dir)
        {:reply, {:error, :file_too_large}, state}
      else
        {token, state} =
          put_token(state, session_token, staged_path, staging_dir, filename, ttl_ms, nil)

        {:reply, {:ok, token}, state}
      end
    else
      {:ok, _other_type} ->
        {:reply, {:error, :staged_file_missing}, state}

      {:error, reason} when reason in [:enoent, :eacces, :enotdir] ->
        {:reply, {:error, :staged_file_missing}, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:redeem, token, session_token}, _from, state) do
    case Map.pop(state.tokens, token) do
      {nil, _} ->
        {:reply, {:error, :invalid_or_expired_token}, state}

      {%{session_token: expected} = entry, rest} ->
        session_matches? =
          byte_size(expected) == byte_size(session_token) and
            Plug.Crypto.secure_compare(expected, session_token)

        cond do
          not session_matches? ->
            {:reply, {:error, :unauthorized}, %{state | tokens: Map.put(rest, token, entry)}}

          not current_transfer?(state, entry) ->
            if entry.timer_ref, do: Process.cancel_timer(entry.timer_ref)
            cleanup_files(entry.staged_path, entry.staging_dir)
            {:reply, {:error, :unauthorized}, %{state | tokens: rest}}

          true ->
            if entry.timer_ref, do: Process.cancel_timer(entry.timer_ref)

            transfers =
              if entry.transfer_id && Map.has_key?(state.transfers, entry.transfer_id) do
                state.transfers
                |> Map.update!(entry.transfer_id, fn tr ->
                  updated = %{
                    tr
                    | status: :downloaded,
                      download_token: nil,
                      staged_path: nil,
                      staging_dir: nil
                  }

                  notify_subscriber(updated)
                  updated
                end)
                |> prune_history()
              else
                state.transfers
              end

            {:reply,
             {:ok,
              %{
                staged_path: entry.staged_path,
                filename: entry.filename,
                dir: entry.staging_dir
              }}, %{state | tokens: rest, transfers: transfers}}
        end
    end
  end

  def handle_call({:revoke_session, session_token}, _from, state) do
    # Kill any active download workers for this session
    {removed_transfers, kept_transfers} =
      Enum.split_with(state.transfers, fn {_id, tr} -> tr.session_token == session_token end)

    Enum.each(removed_transfers, fn {_id, tr} ->
      if is_pid(tr.worker_pid) and Process.alive?(tr.worker_pid) do
        Process.exit(tr.worker_pid, :kill)
      end

      cleanup_files(tr.staged_path, tr.staging_dir)
    end)

    {to_remove, kept_tokens} =
      Enum.split_with(state.tokens, fn {_tok, entry} ->
        entry.session_token == session_token
      end)

    Enum.each(to_remove, fn {_tok, entry} ->
      if entry.timer_ref, do: Process.cancel_timer(entry.timer_ref)
      cleanup_files(entry.staged_path, entry.staging_dir)
    end)

    {:reply, :ok, %{state | tokens: Map.new(kept_tokens), transfers: Map.new(kept_transfers)}}
  end

  @impl true
  def handle_info({:host_profile_changed, id, revision}, state) do
    state =
      Enum.reduce(state.transfers, state, fn
        {_, %{host_id: ^id, host_revision: ^revision, status: status} = tr}, acc
        when status in [:downloading, :ready] ->
          cancel_transfer_record(acc, tr)

        _, acc ->
          acc
      end)

    {:noreply, state}
  end

  @impl true
  def handle_info({:download_progress, id, received, total}, state) do
    case Map.get(state.transfers, id) do
      %{status: :downloading} = tr ->
        updated = %{tr | received_bytes: received, total_bytes: total}
        notify_subscriber(updated)
        {:noreply, %{state | transfers: Map.put(state.transfers, id, updated)}}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:download_finished, id, {:ok, %{bytes: bytes, sha256: sha256}}}, state) do
    case Map.get(state.transfers, id) do
      %{status: :downloading} = tr ->
        {token, state} =
          put_token(
            state,
            tr.session_token,
            tr.staged_path,
            tr.staging_dir,
            tr.filename,
            tr.ttl_ms,
            id
          )

        updated = %{
          tr
          | status: :ready,
            worker_pid: nil,
            bytes: bytes,
            received_bytes: bytes,
            total_bytes: bytes,
            sha256: sha256,
            download_token: token
        }

        notify_subscriber(updated)
        {:noreply, %{state | transfers: Map.put(state.transfers, id, updated)}}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:download_finished, id, {:error, reason}}, state) do
    case Map.get(state.transfers, id) do
      %{status: :downloading} = tr ->
        cleanup_files(tr.staged_path, tr.staging_dir)
        updated = %{tr | status: :failed, worker_pid: nil, error: format_reason(reason)}
        notify_subscriber(updated)

        transfers =
          state.transfers
          |> Map.put(id, updated)
          |> prune_history()

        {:noreply, %{state | transfers: transfers}}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:expire_token, token}, state) do
    {:noreply, remove_token(state, token)}
  end

  def handle_info({:delayed_cleanup_dir, staging_dir}, state) when is_binary(staging_dir) do
    _ = File.rm_rf(staging_dir)
    {:noreply, state}
  end

  def handle_info({:EXIT, _pid, _reason}, state) do
    # Handled deterministically via the process monitor :DOWN message.
    {:noreply, state}
  end

  def handle_info({:DOWN, mon, :process, _pid, reason}, state) do
    case Map.pop(state.worker_monitors, mon) do
      {nil, _} ->
        {:noreply, state}

      {id, monitors} ->
        transfers =
          case Map.get(state.transfers, id) do
            %{status: :downloading} = tr when reason != :normal ->
              cleanup_files(tr.staged_path, tr.staging_dir)
              updated = %{tr | status: :failed, worker_pid: nil, error: "worker_exited"}
              notify_subscriber(updated)
              state.transfers |> Map.put(id, updated) |> prune_history()

            _ ->
              state.transfers
          end

        {:noreply, %{state | worker_monitors: monitors, transfers: transfers}}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp run_download_worker(
         manager_pid,
         id,
         backend,
         client_opts,
         session_id,
         block_id,
         remote_path,
         dest_path,
         expected_sha256
       ) do
    result =
      case backend.start_client(client_opts) do
        {:ok, client} ->
          try do
            with :ok <- backend.await_ready(client, timeout: 5_000),
                 {:ok, target} <- backend.bind_target(client, session_id, block_id) do
              progress_proxy =
                spawn_link(fn -> forward_progress(manager_pid, id) end)

              dl_opts =
                [max_bytes: @max_bytes, overwrite: false, progress: progress_proxy]
                |> maybe_put_sha256(expected_sha256)

              try do
                backend.download_file(client, target, remote_path, dest_path, dl_opts)
              after
                Process.unlink(progress_proxy)
                Process.exit(progress_proxy, :kill)
              end
            end
          after
            _ = backend.stop_client(client)
          end

        {:error, reason} ->
          {:error, reason}
      end

    send(manager_pid, {:download_finished, id, result})
  end

  defp forward_progress(manager_pid, id) do
    receive do
      {:rex_ex_download, received, total} ->
        send(manager_pid, {:download_progress, id, received, total})
        forward_progress(manager_pid, id)
    end
  end

  defp put_token(state, session_token, staged_path, staging_dir, filename, ttl_ms, transfer_id) do
    token = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
    timer_ref = Process.send_after(self(), {:expire_token, token}, ttl_ms)

    entry = %{
      session_token: session_token,
      staged_path: staged_path,
      staging_dir: staging_dir,
      filename: sanitize_filename(filename),
      timer_ref: timer_ref,
      transfer_id: transfer_id
    }

    {token, %{state | tokens: Map.put(state.tokens, token, entry)}}
  end

  defp current_transfer?(_state, %{transfer_id: nil}), do: true

  defp current_transfer?(state, %{transfer_id: id}) do
    case state.transfers[id] do
      %{host_id: host_id, host_revision: revision} -> HostRegistry.current?(host_id, revision)
      _ -> false
    end
  end

  defp cancel_transfer_record(state, tr) do
    was_downloading? = is_pid(tr.worker_pid)
    if was_downloading?, do: Process.exit(tr.worker_pid, :kill)

    state =
      if tr.download_token do
        remove_token(state, tr.download_token)
      else
        cleanup_files(tr.staged_path, tr.staging_dir)

        if was_downloading? and is_binary(tr.staging_dir) do
          Process.send_after(self(), {:delayed_cleanup_dir, tr.staging_dir}, 2_500)
        end

        state
      end

    updated = %{tr | status: :cancelled, worker_pid: nil, download_token: nil}
    notify_subscriber(updated)
    %{state | transfers: state.transfers |> Map.put(tr.id, updated) |> prune_history()}
  end

  defp remove_token(state, token) do
    case Map.pop(state.tokens, token) do
      {nil, _} ->
        state

      {entry, rest} ->
        if entry.timer_ref, do: Process.cancel_timer(entry.timer_ref)
        cleanup_files(entry.staged_path, entry.staging_dir)

        transfers =
          if entry.transfer_id && Map.has_key?(state.transfers, entry.transfer_id) do
            state.transfers
            |> Map.update!(entry.transfer_id, fn tr ->
              if tr.status == :ready do
                updated = %{tr | status: :expired, download_token: nil}
                notify_subscriber(updated)
                updated
              else
                tr
              end
            end)
            |> prune_history()
          else
            state.transfers
          end

        %{state | tokens: rest, transfers: transfers}
    end
  end

  defp active_transfer_count(state) do
    downloading = Enum.count(state.transfers, fn {_id, tr} -> tr.status == :downloading end)
    downloading + map_size(state.tokens)
  end

  defp prune_history(transfers) do
    {active, terminal} =
      Enum.split_with(transfers, fn {_id, tr} -> tr.status in [:downloading, :ready] end)

    kept_terminal =
      terminal
      |> Enum.sort_by(fn {_id, tr} -> Map.get(tr, :created_at, 0) end, :desc)
      |> Enum.take(@max_history)

    Map.new(active ++ kept_terminal)
  end

  defp notify_subscriber(%{notify_pid: pid} = tr) when is_pid(pid) do
    send(pid, {:transfer_update, public_transfer(tr)})
  end

  defp notify_subscriber(_), do: :ok

  defp public_transfer(tr) do
    Map.take(tr, [
      :id,
      :host_id,
      :session_id,
      :block_id,
      :filename,
      :status,
      :received_bytes,
      :total_bytes,
      :bytes,
      :sha256,
      :download_token,
      :error
    ])
  end

  defp cleanup_files(staged_path, staging_dir) do
    if is_binary(staged_path), do: _ = File.rm(staged_path)
    if is_binary(staging_dir), do: _ = File.rm_rf(staging_dir)
    :ok
  end

  defp validate_host_id(host_id) when is_binary(host_id) and byte_size(host_id) > 0, do: :ok
  defp validate_host_id(_), do: {:error, :invalid_host_id}

  defp validate_ttl_ms(ttl) when is_integer(ttl) and ttl > 0 and ttl <= 3_600_000, do: :ok
  defp validate_ttl_ms(_), do: {:error, :invalid_ttl}

  defp validate_optional_sha256(nil), do: {:ok, nil}
  defp validate_optional_sha256(""), do: {:ok, nil}

  defp validate_optional_sha256(sha) when is_binary(sha) do
    trimmed = String.trim(sha)

    if Regex.match?(~r/\A[0-9a-fA-F]{64}\z/, trimmed) do
      {:ok, String.downcase(trimmed)}
    else
      {:error, :invalid_sha256}
    end
  end

  defp validate_optional_sha256(_), do: {:error, :invalid_sha256}

  defp maybe_put_sha256(opts, sha) when is_binary(sha) and byte_size(sha) == 64 do
    Keyword.put(opts, :sha256, sha)
  end

  defp maybe_put_sha256(opts, _), do: opts

  defp validate_transfer_target(session_id, block_id)
       when is_binary(session_id) and session_id != "" and is_binary(block_id) and block_id != "",
       do: :ok

  defp validate_transfer_target(_session_id, _block_id), do: {:error, :invalid_transfer_target}

  defp check_transfer_limit(state) do
    if active_transfer_count(state) < @max_active,
      do: :ok,
      else: {:error, :transfer_limit_reached}
  end

  defp create_staging_dir(staging_dir) do
    with :ok <- File.mkdir(staging_dir),
         :ok <- File.chmod(staging_dir, 0o700) do
      :ok
    else
      {:error, reason} -> {:error, {:staging_dir_failed, reason}}
    end
  end

  defp format_reason(%{kind: kind}), do: to_string(kind)
  defp format_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason), do: inspect(reason)
end
