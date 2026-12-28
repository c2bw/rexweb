defmodule RexWebWeb.WorkspaceLive.TokenUsageRate do
  @moduledoc """
  Keeps what the workspace shows of the newest snapshot of `RexWeb.TokenUsage.Service`.

  Assigns, which change only if something looks different:

    * `:token_usage_now` - the present rates as text, `:unknown` if there are none or the
      service is down, or `nil` if no host has a token_flow
    * `:token_usage_problems` - see `TokenUsageHandlers.problems/1`

  The snapshot itself is private to the socket, together with the only timer, which removes
  rates that got too old although nothing new arrived.
  """

  import Phoenix.Component, only: [assign: 2]
  import Phoenix.LiveView, only: [put_private: 3]

  alias RexWeb.TokenUsage.{Format, Service}
  alias RexWebWeb.WorkspaceLive.TokenUsageHandlers

  @typedoc "A direction is `nil` where zero may only mean that a reader fails."
  @type now :: %{input: String.t() | nil, output: String.t() | nil} | :unknown | nil

  @doc "Before the first snapshot."
  def init(socket), do: assign(socket, token_usage_now: nil, token_usage_problems: %{})

  @doc "Follows the service from now on."
  def subscribe(socket) do
    :ok = Phoenix.PubSub.subscribe(RexWeb.PubSub, Service.topic())
    show(socket, Service.snapshot())
  end

  @doc "The newest snapshot, without the rates that got too old."
  @spec snapshot(Phoenix.LiveView.Socket.t()) :: Service.snapshot()
  def snapshot(socket), do: socket.private.token_usage.snapshot

  def handle_info({:token_usage_snapshot, snapshot}, socket),
    do: {:noreply, show(socket, snapshot)}

  def handle_info(:token_usage_started, socket),
    do: {:noreply, show(socket, Service.snapshot())}

  def handle_info(:expire_token_usage, socket),
    do: {:noreply, show(socket, Service.expire(snapshot(socket)))}

  defp show(socket, snapshot) do
    with %{timer: timer} when timer != nil <- socket.private[:token_usage],
         do: Process.cancel_timer(timer)

    socket
    |> put_private(:token_usage, %{snapshot: snapshot, timer: start_timer(snapshot.expires_at)})
    |> assign(
      token_usage_now: now(snapshot),
      token_usage_problems: TokenUsageHandlers.problems(snapshot)
    )
  end

  defp start_timer(nil), do: nil

  defp start_timer(expires_at) do
    ms = max(expires_at - System.monotonic_time(:millisecond), 0)
    Process.send_after(self(), :expire_token_usage, ms)
  end

  defp now(%{configured?: false}), do: nil
  defp now(%{rates: nil}), do: :unknown

  defp now(%{rates: rates}),
    do: %{input: short(rates.input), output: short(rates.output)}

  defp short(nil), do: nil
  defp short(rate), do: Format.short(rate)
end
