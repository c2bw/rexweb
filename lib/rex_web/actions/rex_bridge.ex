defmodule RexWeb.Actions.RexBridge do
  @moduledoc """
  Safe bridge between verified upstream Rex client actions and RexWeb's M8
  action dispatcher (M18).

  Security invariants:
  - Maps ONLY explicitly allowlisted safe Rex action names to RexWeb actions.
  - Never evaluates Lua, JS, HTML, or shell commands.
  - Rejects untrusted terminal APC / program-status sources.
  - Deduplicates correlated request IDs in a bounded window to prevent dispatch loops.
  """

  alias RexWeb.Actions.{Context, Dispatcher}

  @max_seen 128

  @safe_upstream_map %{
    "client.palette.toggle" => "palette.toggle",
    "session.new" => "session.create",
    "client.tab.new" => "window.create",
    "client.tab.next" => "window.next",
    "client.tab.previous" => "window.prev",
    "pane.split.right" => "pane.split_right",
    "pane.split.down" => "pane.split_down",
    "pane.zoom" => "pane.zoom",
    "pane.focus.left" => "pane.focus_left",
    "pane.focus.right" => "pane.focus_right",
    "pane.focus.up" => "pane.focus_up",
    "pane.focus.down" => "pane.focus_down",
    "find.toggle" => "pane.search"
  }

  @spec map_upstream_action(String.t()) ::
          {:ok, String.t()} | {:error, :unsupported_native_action}
  def map_upstream_action(name) when is_binary(name) do
    case Map.fetch(@safe_upstream_map, name) do
      {:ok, web_id} -> {:ok, web_id}
      :error -> {:error, :unsupported_native_action}
    end
  end

  def map_upstream_action(_), do: {:error, :unsupported_native_action}

  @doc """
  Dispatches a correlated upstream client action through `RexWeb.Actions.Dispatcher`.
  Rejects untrusted sources (`source != :rex_client_event`) and duplicate request IDs.
  """
  @spec handle_upstream_event(map(), Context.t(), pid() | nil, [String.t()], keyword()) ::
          {:ok, term(), [String.t()]} | {:error, atom(), [String.t()]}
  def handle_upstream_event(event, ctx, controller, seen_ids, opts \\ [])

  def handle_upstream_event(
        %{source: :rex_client_event, request_id: req_id, action: rex_action} = event,
        %Context{} = ctx,
        controller,
        seen_ids,
        opts
      )
      when is_binary(req_id) and is_binary(rex_action) and is_list(seen_ids) do
    if req_id in seen_ids do
      {:error, :duplicate_request, seen_ids}
    else
      next_seen = [req_id | seen_ids] |> Enum.take(@max_seen)
      args = Map.get(event, :args, %{})

      case map_upstream_action(rex_action) do
        {:ok, "palette.toggle"} ->
          {:ok, %{ui_effect: :palette_toggle}, next_seen}

        {:ok, web_action_id} ->
          case Dispatcher.dispatch(web_action_id, args, ctx, controller, opts) do
            {:ok, res} -> {:ok, res, next_seen}
            {:confirm, _, _} -> {:error, :confirmation_required, next_seen}
            {:error, code, _msg} -> {:error, code, next_seen}
          end

        {:error, reason} ->
          {:error, reason, next_seen}
      end
    end
  end

  def handle_upstream_event(_event, _ctx, _controller, seen_ids, _opts) do
    {:error, :untrusted_action_source, seen_ids}
  end

  @doc """
  Maps an internal bridge error atom to the upstream Rex `client.reply` error
  contract (`not_supported`, `refused`, or `internal`).
  """
  @spec reply_for_error(atom()) :: %{code: String.t(), message: String.t()}
  def reply_for_error(:unsupported_native_action) do
    %{code: "not_supported", message: "Action is not supported by RexWeb"}
  end

  def reply_for_error(reason) when reason in [:execution_failed, :outcome_unknown] do
    %{code: "internal", message: "Action failed: #{reason}"}
  end

  def reply_for_error(reason) do
    %{code: "refused", message: "Action refused: #{reason}"}
  end
end
