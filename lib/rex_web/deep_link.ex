defmodule RexWeb.DeepLink do
  @moduledoc """
  Canonical authenticated deep-link builder and safe internal `return_to`
  validator (M19).

  Security invariants:
  - URLs contain only validated resource IDs (`host_id`, `session_id`, `window_id`,
    `block_id`)—never grants, tickets, credentials, or terminal content.
  - `safe_return_to/1` prevents open redirects by accepting only single-leading-slash
    internal paths without protocol-relative `//`, backslashes, or control characters.
  """

  @spec build_path(String.t(), String.t(), String.t() | nil, String.t() | nil) :: String.t()
  def build_path(host_id, session_id, window_id \\ nil, block_id \\ nil)
      when is_binary(host_id) and is_binary(session_id) do
    h = URI.encode_www_form(host_id)
    s = URI.encode_www_form(session_id)

    cond do
      is_binary(window_id) and is_binary(block_id) ->
        "/hosts/#{h}/sessions/#{s}/windows/#{URI.encode_www_form(window_id)}/panes/#{URI.encode_www_form(block_id)}"

      is_binary(window_id) ->
        "/hosts/#{h}/sessions/#{s}/windows/#{URI.encode_www_form(window_id)}"

      true ->
        "/hosts/#{h}/sessions/#{s}"
    end
  end

  @spec safe_return_to(String.t() | nil) :: String.t()
  def safe_return_to(path) when is_binary(path) and byte_size(path) <= 512 do
    trimmed = String.trim(path)

    if String.starts_with?(trimmed, "/") and
         not String.starts_with?(trimmed, "//") and
         not String.contains?(trimmed, ["\\", "\r", "\n", <<0>>]) do
      trimmed
    else
      "/"
    end
  end

  def safe_return_to(_), do: "/"
end
