defmodule RexWeb.SSH.Command do
  @moduledoc false

  @output_limit 65_536

  # `timeout` provides a fallback deadline if the BEAM or the port owner exits
  # without running cleanup. Uses `-s KILL <seconds>` so GNU coreutils, uutils,
  # BusyBox, and BSD `timeout` implementations all accept the invocation.
  def run(executable, args, timeout_ms, opts \\ []) do
    timeout_ms = max(timeout_ms, 1)
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    timeout = Keyword.get(opts, :timeout_bin) || System.find_executable("timeout")
    kill = System.find_executable("kill")

    if timeout && kill do
      port =
        Port.open({:spawn_executable, timeout}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          args: build_args(timeout_ms, executable, args),
          env: Keyword.get(opts, :env, [])
        ])

      pid =
        case Port.info(port, :os_pid) do
          {:os_pid, os_pid} -> os_pid
          _ -> nil
        end

      try do
        collect(port, deadline, opts[:owner_monitor], opts[:host_revision], <<>>)
      after
        if Port.info(port) do
          if is_integer(pid) do
            _ = System.cmd(kill, ["-KILL", "--", "-#{pid}", "#{pid}"], stderr_to_stdout: true)
          end

          try do
            Port.close(port)
          rescue
            ArgumentError -> :ok
          end
        end
      end
    else
      {:error, :ssh_command_tools_missing}
    end
  end

  @doc false
  def build_args(timeout_ms, executable, args) when is_integer(timeout_ms) do
    duration = :erlang.float_to_binary(max(timeout_ms, 1) / 1000, [:compact, decimals: 3])
    ["-s", "KILL", duration, executable | args]
  end

  defp collect(port, deadline, owner, revision, output) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :ssh_command_timeout}
    else
      receive do
        {^port, {:data, chunk}} when byte_size(output) + byte_size(chunk) <= @output_limit ->
          collect(port, deadline, owner, revision, output <> chunk)

        {^port, {:data, _}} ->
          {:error, :ssh_command_output_limit}

        {^port, {:exit_status, status}} when status in [124, 137] ->
          {:error, :ssh_command_timeout}

        {^port, {:exit_status, status}} ->
          {:ok, output, status}

        :cancel_ssh_command ->
          {:error, :ssh_command_cancelled}

        {:DOWN, ^owner, :process, _, _} when is_reference(owner) ->
          {:error, :ssh_command_cancelled}

        {:host_profile_changed, _, ^revision} when is_integer(revision) ->
          {:error, :host_reconfigured}
      after
        remaining -> {:error, :ssh_command_timeout}
      end
    end
  end
end
