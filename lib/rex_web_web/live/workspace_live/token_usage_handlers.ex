defmodule RexWebWeb.WorkspaceLive.TokenUsageHandlers do
  @moduledoc """
  The token usage section of the host form: typing, saving and testing.

  The state of the section is the assign `:token_usage_form`. What was typed as a token is
  never in there. `split/1` takes it out of the form's parameters and wraps it, before
  anything else is done with them.

  The browser keeps a typed token by itself, as long as the field has the same id.
  `token_field` is part of that id, so a new number empties the field.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [cancel_async: 2, start_async: 3]

  alias RexWeb.HostRegistry
  alias RexWeb.TokenUsage.{Now, Secret, Service, Settings, Summary}

  @unreadable "The saved token can't be read any more, probably because SECRET_KEY_BASE " <>
                "changed. Enter it again."

  # Docker and Podman create these in every container.
  @container_files ["/.dockerenv", "/run/.containerenv"]

  @type typed :: %{url: term(), token: Secret.t() | :invalid | nil, remove?: boolean()}

  @type form :: %{
          saved: %{url: String.t(), token: :saved | :unreadable, source: :saved | :file} | nil,
          url: String.t(),
          remove?: boolean(),
          errors: %{optional(:url | :token) => String.t()},
          enter_again?: boolean(),
          token_field: integer(),
          test: {:running, reference()} | {:ok, String.t()} | {:error, String.t()} | nil
        }

  @spec blank_form() :: form()
  def blank_form, do: form(nil)

  defp form(host_id) do
    saved = host_id && HostRegistry.token_usage_public(host_id)

    %{
      saved: saved,
      url: if(saved, do: saved.url, else: ""),
      remove?: false,
      errors: %{},
      enter_again?: false,
      token_field: new_token_field(),
      test: nil
    }
  end

  defp new_token_field, do: System.unique_integer([:positive])

  @doc """
  Separates the usage fields from those of the host, and wraps the token. Fields of the host
  that aren't text are dropped.
  """
  @spec split(map()) :: {typed(), map()}
  def split(params) do
    # Also those that LiveView adds, such as `_unused_token_flow_token`.
    {usage, host} = Map.split_with(params, fn {name, _} -> name =~ "token_flow" end)

    typed = %{
      url: usage["token_flow_url"],
      token: wrap(usage["token_flow_token"]),
      remove?: usage["token_flow_remove"] == "true"
    }

    # A form only has text. Anything else could not be drawn again.
    {typed, Map.filter(host, fn {_, value} -> is_binary(value) end)}
  end

  defp wrap(nil), do: nil
  defp wrap(token) when is_binary(token), do: unless(blank?(token), do: Secret.wrap(token))
  defp wrap(_), do: :invalid

  @doc "Starts afresh, for the form of this host or of a new one (`nil`), or for none."
  def reset(socket, host_id \\ nil),
    do: socket |> stop_test() |> assign(:token_usage_form, form(host_id))

  @doc "Takes over what was typed. `target` is the name of the field that changed."
  def change(socket, typed, target, kind_changed?) do
    form = socket.assigns.token_usage_form
    next = keep_typed(form, typed)
    empty? = kind_changed? and typed.token != nil

    edited? =
      target == ["host", "token_flow_token"] or
        {next.url, next.remove?} != {form.url, form.remove?}

    socket = if edited? or empty?, do: stop_test(socket), else: socket
    next = if edited? or empty?, do: %{next | errors: %{}, test: nil}, else: next
    next = %{next | enter_again?: form.enter_again? and is_nil(typed.token)}
    assign(socket, :token_usage_form, if(empty?, do: empty_token(next), else: next))
  end

  defp keep_typed(form, typed) do
    url = if is_binary(typed.url), do: typed.url, else: form.url
    %{form | url: url, remove?: typed.remove?}
  end

  defp empty_token(form), do: %{form | enter_again?: true, token_field: new_token_field()}

  ## Saving

  @doc """
  The usage settings for `RexWeb.HostRegistry.save_host/4`, or `nil` if nothing changed. So a
  host can be renamed although its token is unreadable or comes from the config file.
  """
  @spec save_attrs(form(), typed()) :: {:ok, map() | nil} | {:error, atom()}
  def save_attrs(form, typed) do
    cond do
      typed.remove? -> {:ok, %{remove?: true}}
      is_nil(typed.token) and unchanged?(form, typed.url) -> {:ok, nil}
      typed.token && blank?(typed.url) -> {:error, :token_flow_url_required}
      true -> {:ok, %{url: typed.url, token: typed.token}}
    end
  end

  defp unchanged?(_form, nil), do: true
  defp unchanged?(%{saved: nil}, url), do: blank?(url)
  defp unchanged?(%{saved: saved}, url), do: url == saved.url

  defp blank?(nil), do: true
  defp blank?(text), do: is_binary(text) and String.valid?(text) and String.trim(text) == ""

  @doc "Empties the token after a failed save. Says whether the usage fields were the reason."
  def save_failed(socket, typed, reason) do
    form = socket.assigns.token_usage_form |> keep_typed(typed) |> put_errors(socket, reason)
    form = if typed.token, do: empty_token(form), else: form
    {form.errors != %{}, socket |> stop_test() |> assign(:token_usage_form, form)}
  end

  # What is saved can have changed since the form was opened, and the words depend on it.
  defp put_errors(form, socket, :token_required) do
    host_id = socket.assigns.host_form_editing_id
    form = %{form | saved: host_id && HostRegistry.token_usage_public(host_id)}
    %{form | errors: errors(form, :token_required), test: nil}
  end

  defp put_errors(form, _socket, reason), do: %{form | errors: errors(form, reason), test: nil}

  defp errors(_form, :invalid_token_flow_url),
    do: %{url: "Enter an address such as http://build.lan:4100."}

  defp errors(_form, :token_flow_url_required), do: %{url: "Enter the token_flow URL."}
  defp errors(_form, :token_usage_from_file), do: %{url: "Set in the hosts config file."}

  defp errors(_form, :invalid_token_flow_token),
    do: %{token: "The token must have 32 to 512 characters, without spaces."}

  defp errors(_form, :secret_key_base_missing),
    do: %{token: "RexWeb can't store a token without SECRET_KEY_BASE."}

  defp errors(%{saved: nil}, :token_required), do: %{token: "Enter the access token."}
  defp errors(%{saved: %{token: :unreadable}}, :token_required), do: %{token: @unreadable}

  defp errors(_form, :token_required),
    do: %{token: "Enter the token again, because the address changed."}

  defp errors(_form, _reason), do: %{}

  @doc "What to say at the token field, or `nil`."
  def token_note(form) do
    # A blank field would keep the old token, which nobody may miss.
    keeps_old? = form.enter_again? and token_kept?(form)
    again = "Enter it again, or leave this blank to keep the old one."

    case form do
      %{errors: %{token: error}} when keeps_old? -> error <> " " <> again
      %{errors: %{token: error}} -> error
      _ when keeps_old? -> "The new token was not saved. " <> again
      %{enter_again?: true} -> "Enter the token again."
      %{saved: %{token: :unreadable}} -> @unreadable
      _ -> nil
    end
  end

  @doc "Whether a blank token field keeps the saved token, which it does only for its address."
  def token_kept?(%{saved: %{token: :saved, url: url}, url: url}), do: true
  def token_kept?(_form), do: false

  ## Testing

  @doc "Asks token_flow with what was typed, without saving it. Only one test runs at a time."
  def test(%{assigns: %{token_usage_form: %{test: {:running, _}}}} = socket, _typed), do: socket

  def test(socket, typed) do
    form = keep_typed(socket.assigns.token_usage_form, typed)

    case settings(form, typed.token, socket.assigns.host_form_editing_id) do
      {:ok, settings} ->
        ref = make_ref()

        socket
        |> assign(:token_usage_form, %{form | errors: %{}, test: {:running, ref}})
        |> start_async({:test_token_usage, ref}, fn -> Service.test(settings) end)

      {:error, reason} ->
        assign(socket, :token_usage_form, put_errors(form, socket, reason))
    end
  end

  defp settings(form, token, host_id) do
    case Settings.cast(%{url: form.url, token: token}) do
      {:ok, :remove} ->
        {:error, :token_flow_url_required}

      {:ok, %{url: url, token: nil}} ->
        saved_settings(host_id, url)

      {:ok, %{url: url, token: token}} ->
        {:ok, %Settings{host_id: host_id || "", url: url, token: token, source: :saved}}

      error ->
        error
    end
  end

  # Compared with what is saved now, as this form can be older. So a saved token never goes
  # to another address.
  defp saved_settings(host_id, url) do
    case host_id && HostRegistry.token_usage(host_id) do
      %Settings{url: ^url, token: %Secret{}} = settings -> {:ok, settings}
      _ -> {:error, :token_required}
    end
  end

  defp stop_test(socket) do
    case socket.assigns.token_usage_form.test do
      {:running, ref} ->
        socket
        |> cancel_async({:test_token_usage, ref})
        |> assign(:token_usage_form, %{socket.assigns.token_usage_form | test: nil})

      _ ->
        socket
    end
  end

  def handle_async({:test_token_usage, ref}, outcome, socket) do
    case socket.assigns.token_usage_form do
      %{test: {:running, ^ref}} = form ->
        form = %{form | test: test_result(outcome, form.url)}
        {:noreply, assign(socket, :token_usage_form, form)}

      # Something was changed or closed meanwhile.
      _ ->
        {:noreply, socket}
    end
  end

  defp test_result({:ok, {:ok, answer}}, _url), do: {:ok, "✓ " <> answer_text(answer)}

  defp test_result({:ok, {:error, :unreachable}}, url) do
    text = failure_text(:unreachable)

    if in_container?() and Settings.loopback?(url),
      do:
        {:error,
         "#{text} RexWeb runs in a container, and #{URI.parse(String.trim(url)).host} is that container itself."},
      else: {:error, text}
  end

  defp test_result({:ok, {:error, reason}}, _url), do: {:error, failure_text(reason)}
  defp test_result({:exit, _}, _url), do: {:error, failure_text(:service_down)}

  defp in_container? do
    :rex_web
    |> Application.get_env(:container_files, @container_files)
    |> Enum.any?(&File.exists?/1)
  end

  ## Wording

  # Such as "Claude, Codex · AGY not found".
  defp answer_text(%{readers: readers, store: store}) do
    order = Summary.order_harnesses(Map.keys(readers))
    working = for harness <- order, readers[harness] == :ok, do: Summary.harness_name(harness)
    working = if working == [], do: "Connected", else: Enum.join(working, ", ")

    missing =
      for harness <- order,
          readers[harness] == :not_found,
          do: "#{Summary.harness_name(harness)} not found"

    store = if store_failing?(store), do: ["but it can't store new counts"], else: []
    Enum.join([working | failing_readers(readers)] ++ missing ++ store, " · ")
  end

  defp failing_readers(readers) do
    for harness <- Summary.order_harnesses(Map.keys(readers)),
        match?({:failing, _}, readers[harness]),
        do: "#{Summary.harness_name(harness)} can't be read"
  end

  defp store_failing?(store), do: match?({:failing, _}, store)

  @doc "Why token_flow gave no numbers, in plain words."
  @spec failure_text(Summary.reason() | :service_down) :: String.t()
  def failure_text(:unreachable), do: "Could not reach token_flow at this address."
  def failure_text(:timeout), do: "token_flow didn't answer in time."
  def failure_text(:unauthorized), do: "token_flow refused the token."

  def failure_text(:unavailable),
    do: "token_flow answered, but isn't ready yet. Try again later."

  def failure_text(:tls),
    do: "The certificate isn't trusted, or there is no HTTPS at this address."

  def failure_text(:token_unreadable), do: @unreadable

  def failure_text(:service_down),
    do: "RexWeb's token usage service isn't available now. Try again later."

  def failure_text(reason) when reason in [:not_token_flow, :too_large],
    do: "Something other than token_flow answered. Check the address and the port."

  @doc "What is wrong with the token usage of which host, for the host list."
  @spec problems(Service.snapshot()) :: %{(host_id :: String.t()) => String.t()}
  def problems(snapshot) do
    for host <- snapshot.hosts, text = problem(host.state), into: %{}, do: {host.id, text}
  end

  defp problem({:error, reason}), do: failure_text(reason)

  defp problem({:ok, %Now{readers: readers, store: store}}) do
    store = if store_failing?(store), do: ["token_flow can't store new counts"], else: []
    failing = failing_readers(readers) ++ store
    if failing != [], do: Enum.join(failing, " · ")
  end

  defp problem(:pending), do: nil
end
