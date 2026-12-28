defmodule RexWeb.TokenUsage.Keeper do
  @moduledoc """
  Runs `RexWeb.TokenUsage.Service` in a supervisor of its own, and starts that again after a
  pause when it has given up.

  The supervisor of the application ends after a few crashes in a row, and all terminals
  with it. So crashes of the service must never get there, however many they are.
  """

  use GenServer

  @pause_ms 60_000

  def child_spec(opts),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, type: :supervisor}

  @doc "Options: `:name`, `:pause_ms`, and the child `:service`, all for tests."
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    opts = Keyword.validate!(opts, pause_ms: @pause_ms, service: RexWeb.TokenUsage.Service)
    {:ok, start(Map.new([supervisor: nil] ++ opts))}
  end

  @impl true
  def handle_info(:start, %{supervisor: nil} = state), do: {:noreply, start(state)}

  def handle_info({:EXIT, pid, _reason}, %{supervisor: pid} = state),
    do: {:noreply, pause(%{state | supervisor: nil})}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{supervisor: nil}), do: :ok
  def terminate(_reason, %{supervisor: pid}), do: Supervisor.stop(pid, :shutdown)

  defp start(state) do
    case Supervisor.start_link([state.service], strategy: :one_for_one) do
      {:ok, pid} -> %{state | supervisor: pid}
      {:error, _logged_already} -> pause(state)
    end
  end

  defp pause(state) do
    Process.send_after(self(), :start, state.pause_ms)
    state
  end
end
