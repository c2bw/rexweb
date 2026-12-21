defmodule RexWeb.SSH.Tunnel do
  @moduledoc """
  Supervised OpenSSH Unix-to-Unix socket forwarding subprocess for a single
  `:ssh` `HostProfile` (M29/M30).

  Security invariants:
  - Always spawns OpenSSH via `Port.open({:spawn_executable, ssh_bin}, args: [...])`
    with structured arguments (zero shell interpolation).
  - Always enforces `-o StrictHostKeyChecking=yes`, `-o BatchMode=yes`,
    `-o ExitOnForwardFailure=yes`, and `-o UserKnownHostsFile=<path>`.
  - Verifies SSH host-key trust via `RexWeb.SSH.Trust` before spawning.
  - Cleans up stale local bridge sockets and child subprocesses deterministically.
  - Unsets `SSH_AUTH_SOCK` when `use_ssh_agent: false`.
  - Never logs private keys, credentials, or sensitive filesystem paths.
  """

  use GenServer

  require Logger

  alias RexWeb.HostProfile
  alias RexWeb.SSH.Trust

  @default_connect_timeout_ms 10_000
  @initial_backoff_ms 1_000
  @max_backoff_ms 30_000

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @spec status(pid()) :: map()
  def status(pid), do: GenServer.call(pid, :status)

  @spec await_connected(pid(), timeout()) :: {:ok, String.t()} | {:error, term()}
  def await_connected(pid, timeout \\ 12_000) do
    GenServer.call(pid, :await_connected, timeout)
  end

  @spec retry(pid()) :: :ok
  def retry(pid), do: GenServer.cast(pid, :retry)

  @doc """
  Builds the exact structured OpenSSH CLI arguments for Unix-to-Unix socket
  forwarding. Exported for unit testing and security auditing.
  """
  @spec build_ssh_args(HostProfile.t(), String.t(), String.t(), String.t()) :: [String.t()]
  def build_ssh_args(%HostProfile{kind: :ssh} = profile, local_sock, remote_sock, known_hosts) do
    target =
      if is_binary(profile.ssh_user) do
        "#{profile.ssh_user}@#{profile.ssh_host}"
      else
        profile.ssh_host
      end

    identity_args =
      if is_binary(profile.identity_file) do
        ["-i", profile.identity_file, "-o", "IdentitiesOnly=yes"]
      else
        []
      end

    [
      "-F",
      "/dev/null",
      "-N",
      "-T",
      "-p",
      Integer.to_string(profile.ssh_port),
      "-o",
      "StrictHostKeyChecking=yes",
      "-o",
      "BatchMode=yes",
      "-o",
      "ForwardAgent=no",
      "-o",
      "ForwardX11=no",
      "-o",
      "PermitLocalCommand=no",
      "-o",
      "ControlMaster=no",
      "-o",
      "ControlPath=none",
      "-o",
      "ExitOnForwardFailure=yes",
      "-o",
      "ServerAliveInterval=15",
      "-o",
      "ServerAliveCountMax=3",
      "-o",
      "ConnectTimeout=10",
      "-o",
      "UserKnownHostsFile=#{known_hosts}",
      "-o",
      "GlobalKnownHostsFile=/dev/null",
      "-L",
      "#{local_sock}:#{remote_sock}"
    ] ++ identity_args ++ ["--", target]
  end

  @doc """
  Builds structured OpenSSH arguments for one-shot remote Rex socket discovery
  when `remote_socket_path` is omitted.
  """
  @spec build_discovery_args(HostProfile.t(), String.t()) :: [String.t()]
  def build_discovery_args(%HostProfile{kind: :ssh} = profile, known_hosts) do
    target =
      if is_binary(profile.ssh_user) do
        "#{profile.ssh_user}@#{profile.ssh_host}"
      else
        profile.ssh_host
      end

    identity_args =
      if is_binary(profile.identity_file) do
        ["-i", profile.identity_file, "-o", "IdentitiesOnly=yes"]
      else
        []
      end

    [
      "-F",
      "/dev/null",
      "-T",
      "-p",
      Integer.to_string(profile.ssh_port),
      "-o",
      "StrictHostKeyChecking=yes",
      "-o",
      "BatchMode=yes",
      "-o",
      "ClearAllForwardings=yes",
      "-o",
      "ForwardAgent=no",
      "-o",
      "ForwardX11=no",
      "-o",
      "PermitLocalCommand=no",
      "-o",
      "ControlMaster=no",
      "-o",
      "ControlPath=none",
      "-o",
      "ConnectTimeout=8",
      "-o",
      "UserKnownHostsFile=#{known_hosts}",
      "-o",
      "GlobalKnownHostsFile=/dev/null"
    ] ++ identity_args ++ ["--", target, "rex", "server", "status", "--json"]
  end

  # --- GenServer Callbacks ---

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    profile = Keyword.fetch!(opts, :profile)
    runtime_dir = Keyword.fetch!(opts, :runtime_dir)
    connect_timeout_ms = Keyword.get(opts, :connect_timeout_ms, @default_connect_timeout_ms)
    ssh_bin = Keyword.get(opts, :ssh_bin) || System.find_executable("ssh")

    socket_id = profile.revision || System.unique_integer([:positive, :monotonic])
    local_sock = Path.join(runtime_dir, "bridge-#{socket_id}.sock")
    known_hosts = Trust.known_hosts_path(profile.known_hosts_path)

    state = %{
      profile: profile,
      runtime_dir: runtime_dir,
      local_sock: local_sock,
      known_hosts: known_hosts,
      ssh_bin: ssh_bin,
      keyscan_bin: opts[:keyscan_bin],
      skip_key_probe?: Keyword.get(opts, :skip_key_probe?, false),
      setup_worker: nil,
      connect_timeout_ms: connect_timeout_ms,
      port: nil,
      os_pid: nil,
      status: :connecting,
      error: nil,
      pending_host_key: nil,
      backoff_ms: @initial_backoff_ms,
      reconnect_timer: nil,
      waiters: [],
      poll_timer: nil,
      connect_deadline: nil,
      stderr_tail: ""
    }

    send(self(), :start_tunnel)
    {:ok, state}
  end

  @impl true
  def terminate(_reason, state) do
    cancel_setup(state)
    cleanup_port(state)
    _ = File.rm(state.local_sock)
    :ok
  end

  @impl true
  def handle_call(:status, _from, state) do
    info = %{
      host_id: state.profile.id,
      status: state.status,
      error: state.error,
      pending_host_key: state.pending_host_key,
      local_socket: if(state.status == :connected, do: state.local_sock, else: nil)
    }

    {:reply, info, state}
  end

  def handle_call(:await_connected, _from, %{status: :connected} = state) do
    {:reply, {:ok, state.local_sock}, state}
  end

  def handle_call(:await_connected, _from, %{status: :error, error: err} = state) do
    {:reply, {:error, err}, state}
  end

  def handle_call(:await_connected, from, state) do
    {:noreply, %{state | waiters: [from | state.waiters]}}
  end

  @impl true
  def handle_cast(:retry, state) do
    state = cancel_timers(state)
    cancel_setup(state)
    cleanup_port(state)
    _ = File.rm(state.local_sock)
    send(self(), :start_tunnel)

    {:noreply,
     %{
       state
       | setup_worker: nil,
         skip_key_probe?: false,
         port: nil,
         os_pid: nil,
         status: :connecting,
         error: nil,
         backoff_ms: @initial_backoff_ms
     }}
  end

  @impl true
  def handle_info(:start_tunnel, %{setup_worker: nil, port: nil} = state) do
    state = cancel_timers(state)
    _ = File.rm(state.local_sock)

    if state.ssh_bin do
      owner = self()

      {pid, monitor} =
        spawn_monitor(fn ->
          owner_monitor = Process.monitor(owner)
          send(owner, {:setup_result, self(), prepare_tunnel(state, owner_monitor)})
        end)

      {:noreply, %{state | status: :connecting, setup_worker: {pid, monitor}}}
    else
      {:noreply, fail_terminal(state, :ssh_binary_not_found)}
    end
  end

  def handle_info({:setup_result, pid, result}, %{setup_worker: {pid, monitor}} = state) do
    Process.demonitor(monitor, [:flush])
    state = %{state | setup_worker: nil, skip_key_probe?: false}

    case result do
      {:ok, remote_sock} ->
        launch_trusted_tunnel(state, remote_sock)

      {:pending_approval, key_info} ->
        {:noreply, fail_terminal(%{state | pending_host_key: key_info}, :host_key_untrusted)}

      {:error, {:host_key_changed, details} = reason} ->
        {:noreply, fail_terminal(%{state | pending_host_key: details.actual}, reason)}

      {:error, reason} ->
        {:noreply, schedule_reconnect(state, reason)}
    end
  end

  def handle_info({:DOWN, monitor, :process, pid, _}, %{setup_worker: {pid, monitor}} = state) do
    {:noreply, schedule_reconnect(%{state | setup_worker: nil}, :ssh_setup_failed)}
  end

  def handle_info(:poll_socket, %{status: :connecting} = state) do
    cond do
      socket_ready?(state.local_sock) ->
        reply_waiters(state.waiters, {:ok, state.local_sock})

        {:noreply,
         %{
           state
           | status: :connected,
             error: nil,
             pending_host_key: nil,
             backoff_ms: @initial_backoff_ms,
             poll_timer: nil,
             waiters: []
         }}

      System.monotonic_time(:millisecond) >= state.connect_deadline ->
        cleanup_port(state)
        _ = File.rm(state.local_sock)

        {:noreply,
         schedule_reconnect(%{state | port: nil, os_pid: nil, poll_timer: nil}, :connect_timeout)}

      true ->
        timer = Process.send_after(self(), :poll_socket, 100)
        {:noreply, %{state | poll_timer: timer}}
    end
  end

  def handle_info(:poll_socket, state), do: {:noreply, state}

  def handle_info({port, {:data, chunk}}, %{port: port} = state) when is_binary(chunk) do
    tail = String.slice(state.stderr_tail <> chunk, -512, 512)
    {:noreply, %{state | stderr_tail: tail}}
  end

  def handle_info({port, {:exit_status, code}}, %{port: port} = state) do
    state = cancel_timers(state)
    _ = File.rm(state.local_sock)
    reason = classify_ssh_exit(code, state.stderr_tail)

    Logger.warning(
      "SSH tunnel exited for host=#{state.profile.id} code=#{code} reason=#{inspect(reason)}"
    )

    state = %{state | port: nil, os_pid: nil, poll_timer: nil, stderr_tail: ""}

    if reason in [
         :host_key_verification_failed,
         :permission_denied,
         :identity_file_not_accessible,
         :identity_file_permissions,
         :local_socket_bind_failed
       ] do
      {:noreply, fail_terminal(state, reason)}
    else
      {:noreply, schedule_reconnect(state, reason)}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  # --- Helpers ---

  defp launch_trusted_tunnel(state, remote_sock) do
    with :ok <- File.mkdir_p(state.runtime_dir) do
      args = build_ssh_args(state.profile, state.local_sock, remote_sock, state.known_hosts)
      env = ssh_port_env(state.profile)

      port =
        Port.open({:spawn_executable, state.ssh_bin}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          args: args,
          env: env
        ])

      os_pid =
        case Port.info(port, :os_pid) do
          {:os_pid, p} -> p
          _ -> nil
        end

      deadline = System.monotonic_time(:millisecond) + state.connect_timeout_ms
      poll_timer = Process.send_after(self(), :poll_socket, 100)

      {:noreply,
       %{
         state
         | port: port,
           os_pid: os_pid,
           status: :connecting,
           error: nil,
           pending_host_key: nil,
           connect_deadline: deadline,
           poll_timer: poll_timer,
           stderr_tail: ""
       }}
    else
      {:error, reason} ->
        {:noreply, schedule_reconnect(state, reason)}
    end
  end

  defp prepare_tunnel(%{skip_key_probe?: true} = state, owner_monitor) do
    if Trust.lookup_known_keys(state.profile.ssh_host, state.profile.ssh_port, state.known_hosts) !=
         [] do
      resolve_remote_socket(state, owner_monitor)
    else
      prepare_tunnel(%{state | skip_key_probe?: false}, owner_monitor)
    end
  end

  defp prepare_tunnel(state, owner_monitor) do
    with {:trusted, _} <-
           Trust.verify_or_probe(
             state.profile.ssh_host,
             state.profile.ssh_port,
             state.known_hosts,
             keyscan_bin: state.keyscan_bin,
             owner_monitor: owner_monitor,
             timeout_ms: min(state.connect_timeout_ms, 5_000)
           ) do
      resolve_remote_socket(state, owner_monitor)
    end
  end

  defp resolve_remote_socket(%{profile: %{remote_socket_path: path}}, _owner_monitor)
       when is_binary(path) and byte_size(path) > 0 do
    if HostProfile.valid_ssh_remote_socket_path?(path) do
      {:ok, path}
    else
      {:error, :invalid_remote_socket_path}
    end
  end

  defp resolve_remote_socket(state, owner_monitor) do
    args = build_discovery_args(state.profile, state.known_hosts)

    case RexWeb.SSH.Command.run(state.ssh_bin, args, min(state.connect_timeout_ms, 8_000),
           env: ssh_port_env(state.profile),
           owner_monitor: owner_monitor
         ) do
      {:ok, output, 0} ->
        case Jason.decode(String.trim(output)) do
          {:ok, %{"socket_path" => path}} when is_binary(path) ->
            if HostProfile.valid_ssh_remote_socket_path?(path),
              do: {:ok, path},
              else: {:error, :invalid_remote_socket_path}

          {:ok, %{"endpoint" => "unix://" <> path}} ->
            if HostProfile.valid_ssh_remote_socket_path?(path),
              do: {:ok, path},
              else: {:error, :invalid_remote_socket_path}

          _ ->
            {:error, :remote_socket_discovery_failed}
        end

      {:ok, output, code} ->
        case classify_ssh_exit(code, output) do
          :ssh_disconnected when code != 255 -> {:error, :remote_socket_discovery_failed}
          reason -> {:error, reason}
        end

      {:error, _} = error ->
        error
    end
  end

  defp ssh_port_env(%HostProfile{use_ssh_agent: true}), do: []
  defp ssh_port_env(%HostProfile{use_ssh_agent: false}), do: [{~c"SSH_AUTH_SOCK", false}]

  defp cancel_setup(%{setup_worker: nil}), do: :ok

  defp cancel_setup(%{setup_worker: {pid, monitor}}) do
    send(pid, :cancel_ssh_command)

    receive do
      {:DOWN, ^monitor, :process, ^pid, _} -> :ok
    after
      2_000 ->
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^monitor, :process, ^pid, _} -> :ok
        after
          500 ->
            Process.demonitor(monitor, [:flush])
            :ok
        end
    end
  end

  defp socket_ready?(path) do
    case File.stat(path) do
      {:ok, %{type: :other}} -> true
      _ -> false
    end
  end

  @doc false
  @spec classify_ssh_exit(integer(), String.t()) :: atom()
  def classify_ssh_exit(_code, output) do
    down = String.downcase(output)

    cond do
      String.contains?(down, "host key verification failed") or
          String.contains?(down, "remote host identification has changed") ->
        :host_key_verification_failed

      String.contains?(down, "unix_listener:") or
          String.contains?(down, "cannot bind to path") ->
        :local_socket_bind_failed

      String.contains?(down, "unprotected private key file") or
          String.contains?(down, "are too open") ->
        :identity_file_permissions

      (String.contains?(down, "identity file") and
         (String.contains?(down, "not accessible") or
            String.contains?(down, "no such file or directory") or
            String.contains?(down, "permission denied"))) or
          String.contains?(down, "no such identity:") ->
        :identity_file_not_accessible

      String.contains?(down, "could not request local forwarding") or
        String.contains?(down, "forwarding failed") or
          String.contains?(down, "administratively prohibited") ->
        :port_forwarding_failed

      String.contains?(down, "permission denied") ->
        :permission_denied

      String.contains?(down, "connection timed out") ->
        :ssh_connection_timeout

      String.contains?(down, "connection refused") ->
        :connection_refused

      String.contains?(down, "could not resolve hostname") ->
        :dns_resolution_failed

      true ->
        :ssh_disconnected
    end
  end

  defp fail_terminal(state, reason) do
    reply_waiters(state.waiters, {:error, reason})
    %{state | status: :error, error: reason, waiters: [], poll_timer: nil}
  end

  defp schedule_reconnect(state, reason) do
    :telemetry.execute([:rex_web, :ssh, :reconnect], %{count: 1}, %{})
    reply_waiters(state.waiters, {:error, reason})
    timer = Process.send_after(self(), :start_tunnel, state.backoff_ms)
    next_backoff = min(state.backoff_ms * 2, @max_backoff_ms)

    %{
      state
      | status: :reconnecting,
        error: reason,
        waiters: [],
        reconnect_timer: timer,
        backoff_ms: next_backoff
    }
  end

  defp cancel_timers(state) do
    if state.reconnect_timer, do: Process.cancel_timer(state.reconnect_timer)
    if state.poll_timer, do: Process.cancel_timer(state.poll_timer)
    %{state | reconnect_timer: nil, poll_timer: nil}
  end

  defp cleanup_port(%{port: port, os_pid: os_pid}) do
    if is_port(port) and Port.info(port) != nil do
      if is_integer(os_pid) do
        if kill = System.find_executable("kill") do
          try do
            _ = System.cmd(kill, ["-KILL", Integer.to_string(os_pid)], stderr_to_stdout: true)
          rescue
            _ -> :ok
          end
        end
      end

      try do
        Port.close(port)
      catch
        _, _ -> :ok
      end
    end

    :ok
  end

  defp reply_waiters(waiters, reply) do
    Enum.each(waiters, &GenServer.reply(&1, reply))
  end
end
