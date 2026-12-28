defmodule RexWebWeb.TokenUsageFields do
  @moduledoc "The token usage section of the host form."

  use Phoenix.Component

  alias Phoenix.LiveView.JS
  alias RexWeb.TokenUsage.Settings
  alias RexWebWeb.WorkspaceLive.TokenUsageHandlers

  attr :form, :map, required: true, doc: "the state from `TokenUsageHandlers`"

  def token_usage_fields(assigns) do
    ~H"""
    <fieldset class="space-y-2 border-t rex-border pt-2.5" data-testid="token-usage-fields">
      <legend class="sr-only">Token usage (optional)</legend>
      <div class="text-[11px] font-semibold" aria-hidden="true">Token usage (optional)</div>

      <div class="space-y-1">
        <label class="block space-y-1">
          <span class="text-[10px] rex-text-muted">
            token_flow URL {if from_file?(@form), do: "(Set in the hosts config file)"}
          </span>
          <input
            type="text"
            id="host-input-token-flow-url"
            name="host[token_flow_url]"
            value={@form.url}
            readonly={from_file?(@form)}
            placeholder="http://build.lan:4100"
            inputmode="url"
            autocomplete="off"
            data-1p-ignore
            data-lpignore="true"
            data-bwignore
            aria-describedby="host-token-flow-url-error host-token-flow-url-warning"
            data-testid="host-input-token-flow-url"
            class="rex-input w-full rounded-lg px-2.5 py-1.5 font-mono text-[11px]"
          />
        </label>
        <p id="host-token-flow-url-error" class="text-[10px] text-[var(--rex-danger-text)]">
          {@form.errors[:url]}
        </p>
        <p id="host-token-flow-url-warning" class="text-[10px] text-[var(--rex-warn-text)]">
          {if Settings.unencrypted?(@form.url),
            do: "Without HTTPS the token crosses the network unencrypted."}
        </p>
      </div>

      <p :if={from_file?(@form)} class="text-[10px] rex-text-muted">
        Access token: Set in the hosts config file
      </p>

      <div :if={not from_file?(@form)} class="space-y-1">
        <label class="block space-y-1">
          <span class="text-[10px] rex-text-muted">
            Access token {if TokenUsageHandlers.token_kept?(@form),
              do: "(saved — leave blank to keep)"}
          </span>
          <%!-- An update would empty the field while the operator types in another one.
          Browsers and password managers would fill in the operator's password, as they ignore
          autocomplete="off" here. --%>
          <span id={token_id(@form) <> "-keep"} phx-update="ignore" class="block">
            <input
              type="password"
              id={token_id(@form)}
              name="host[token_flow_token]"
              autocomplete="new-password"
              data-1p-ignore
              data-lpignore="true"
              data-bwignore
              aria-describedby="host-token-flow-token-note"
              phx-mounted={@form.errors[:token] && JS.focus()}
              data-testid="host-input-token-flow-token"
              class="rex-input w-full rounded-lg px-2.5 py-1.5 font-mono text-[11px]"
            />
          </span>
        </label>
        <p id="host-token-flow-token-note" class="text-[10px] text-[var(--rex-danger-text)]">
          {TokenUsageHandlers.token_note(@form)}
        </p>
        <label
          :if={@form.saved}
          class="inline-flex items-center gap-1 text-[10px] rex-text-muted cursor-pointer"
        >
          <input
            type="checkbox"
            id="host-input-token-flow-remove"
            name="host[token_flow_remove]"
            value="true"
            checked={@form.remove?}
            data-testid="host-input-token-flow-remove"
          />
          <span>Remove</span>
        </label>
      </div>

      <div class="flex items-center gap-2">
        <button
          type="submit"
          name="test_token_flow"
          value="true"
          formnovalidate
          aria-label="Test token_flow"
          aria-disabled={to_string(running?(@form))}
          data-testid="test-token-flow-btn"
          class="rex-control shrink-0 rounded-lg px-3 py-1.5 text-[11px] cursor-pointer"
        >
          Test
        </button>
        <p
          id="host-token-flow-test-result"
          role="status"
          data-testid="token-flow-test-result"
          class={["text-[11px]", result_class(@form.test)]}
        >
          {result_text(@form.test)}
        </p>
      </div>
    </fieldset>
    """
  end

  defp from_file?(form), do: match?(%{saved: %{source: :file}}, form)

  defp token_id(form), do: "host-input-token-flow-token-#{form.token_field}"
  defp running?(form), do: match?({:running, _}, form.test)

  defp result_text(nil), do: nil
  defp result_text({:running, _}), do: "Testing…"
  defp result_text({_, text}), do: text

  defp result_class({:ok, _}), do: "text-[var(--rex-mint-text)]"
  defp result_class({:error, _}), do: "text-[var(--rex-danger-text)]"
  defp result_class(_), do: "rex-text-muted"
end
