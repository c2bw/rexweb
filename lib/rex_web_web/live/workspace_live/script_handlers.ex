defmodule RexWebWeb.WorkspaceLive.ScriptHandlers do
  @moduledoc false

  import Phoenix.Component, only: [assign: 2, assign: 3, to_form: 2]
  import Phoenix.LiveView, only: [stream: 4]

  alias RexWeb.{CustomScripts, HostProfile, WorkspaceController}

  @events [
    "new_custom_script",
    "select_custom_script",
    "cancel_custom_script",
    "save_custom_script",
    "delete_custom_script",
    "edit_script_harness",
    "save_script_harness",
    "delete_script_harness",
    "change_custom_script_run",
    "append_custom_script_message",
    "remove_custom_script_message",
    "launch_custom_script"
  ]

  def events, do: @events

  def handle_event("new_custom_script", _, %{assigns: %{active_panel: :custom_scripts}} = socket) do
    {:noreply, open_script_form(socket, :edit, nil, %{"harness_id" => ""})}
  end

  def handle_event(
        "edit_script_harness",
        params,
        %{assigns: %{active_panel: :custom_scripts, script_mode: nil}} = socket
      ) do
    case Map.fetch(params, "id") do
      :error ->
        {:noreply, open_script_form(socket, :harness, nil, %{})}

      {:ok, id} ->
        case Enum.find(CustomScripts.harnesses(), &(&1["id"] == id)) do
          nil ->
            {:noreply, script_list(socket, script_error(:harness_changed))}

          harness ->
            {:noreply, open_script_form(socket, :harness, harness, Map.drop(harness, ["id"]))}
        end
    end
  end

  def handle_event(
        "save_script_harness",
        %{"script" => params},
        %{assigns: %{active_panel: :custom_scripts, script_mode: :harness}} = socket
      )
      when is_map(params) do
    case CustomScripts.save_harness(socket.assigns.script_selection, params) do
      :ok -> {:noreply, script_list(socket)}
      {:error, reason} -> {:noreply, script_form_error(socket, params, reason)}
    end
  end

  def handle_event(
        "delete_script_harness",
        _,
        %{
          assigns: %{
            active_panel: :custom_scripts,
            script_mode: :harness,
            script_selection: %{} = harness
          }
        } = socket
      ) do
    case CustomScripts.delete_harness(harness) do
      :ok ->
        {:noreply, script_list(socket)}

      {:error, :harness_changed} ->
        {:noreply, script_list(socket, script_error(:harness_changed))}

      {:error, _} ->
        {:noreply, assign(socket, :panel_error, "Could not delete the coding harness.")}
    end
  end

  def handle_event(
        "select_custom_script",
        %{"id" => id, "mode" => mode},
        %{assigns: %{active_panel: :custom_scripts}} = socket
      )
      when mode in ["edit", "run"] do
    socket = assign(socket, :script_harnesses, CustomScripts.harnesses())

    socket =
      case Enum.find(CustomScripts.list(), &(&1["id"] == id)) do
        nil ->
          script_list(socket, "This script was deleted in another tab.")

        script when mode == "edit" ->
          fields =
            script
            |> Map.take(["title", "script_prompt"])
            |> Map.put(
              "harness_id",
              script_default_harness(script, socket.assigns.script_harnesses)
            )

          open_script_form(socket, :edit, script, fields)

        script ->
          destination = socket.assigns.selected_session_id || ""

          open_script_form(socket, :run, script, %{
            "destination" => destination,
            "harness_id" => script_default_harness(script, socket.assigns.script_harnesses),
            "script_messages" => CustomScripts.draft_messages(nil)
          })
      end

    {:noreply, socket}
  end

  def handle_event(
        "cancel_custom_script",
        _,
        %{assigns: %{active_panel: :custom_scripts}} = socket
      ) do
    {:noreply, script_list(socket)}
  end

  def handle_event(
        "save_custom_script",
        %{"script" => params},
        %{assigns: %{active_panel: :custom_scripts, script_mode: :edit}} = socket
      )
      when is_map(params) do
    case CustomScripts.save(socket.assigns.script_selection, params) do
      :ok ->
        {:noreply, script_list(socket)}

      {:error, reason} ->
        {:noreply, script_form_error(socket, params, reason)}
    end
  end

  def handle_event(
        "change_custom_script_run",
        %{"script" => params},
        %{assigns: %{active_panel: :custom_scripts, script_mode: :run}} = socket
      )
      when is_map(params) do
    fields = Map.merge(socket.assigns.script_form.params, script_form_fields(params))
    {:noreply, assign(socket, script_form: to_form(fields, as: :script), panel_error: nil)}
  end

  def handle_event(
        "append_custom_script_message",
        _,
        %{assigns: %{active_panel: :custom_scripts, script_mode: :run}} = socket
      ) do
    fields = socket.assigns.script_form.params
    messages = fields["script_messages"]
    key = Enum.find(CustomScripts.message_keys(), &(not Map.has_key?(messages, &1)))

    fields =
      if key, do: Map.put(fields, "script_messages", Map.put(messages, key, "")), else: fields

    {:noreply, assign(socket, :script_form, to_form(fields, as: :script))}
  end

  def handle_event(
        "remove_custom_script_message",
        %{"key" => key},
        %{assigns: %{active_panel: :custom_scripts, script_mode: :run}} = socket
      )
      when is_binary(key) do
    fields = socket.assigns.script_form.params
    messages = fields["script_messages"]

    fields =
      if is_map(messages) and map_size(messages) > 1 do
        Map.put(fields, "script_messages", Map.delete(messages, key))
      else
        fields
      end

    {:noreply, assign(socket, :script_form, to_form(fields, as: :script))}
  end

  def handle_event(
        "delete_custom_script",
        _,
        %{
          assigns: %{
            active_panel: :custom_scripts,
            script_mode: :edit,
            script_selection: %{} = script
          }
        } = socket
      ) do
    case CustomScripts.delete(script) do
      :ok -> {:noreply, script_list(socket)}
      {:error, :script_changed} -> {:noreply, script_list(socket, script_error(:script_changed))}
      {:error, _} -> {:noreply, assign(socket, :panel_error, "Could not delete the script.")}
    end
  end

  def handle_event(
        "launch_custom_script",
        %{"script" => params},
        %{assigns: %{active_panel: :custom_scripts, script_mode: :run, script_selection: script}} =
          socket
      )
      when is_map(params) do
    harnesses = CustomScripts.harnesses()
    harness = Enum.find(harnesses, &(&1["id"] == params["harness_id"]))

    with true <- script in CustomScripts.list(),
         {:ok, harness} <- current_script_harness(harness, socket.assigns.script_harnesses),
         {:ok, command} <-
           CustomScripts.command(
             harness,
             script,
             CustomScripts.draft_messages(params["script_messages"])
           ),
         {:ok, destination} <- script_destination(params["destination"], socket.assigns.sessions),
         {:ok, cwd_opts} <- script_cwd(params["cwd"]),
         ctrl when is_pid(ctrl) <- socket.assigns.controller,
         :ok <-
           WorkspaceController.launch_script(
             ctrl,
             destination,
             [label: script["title"], command: command] ++ cwd_opts
           ) do
      {:noreply, socket |> script_list() |> assign(:active_panel, nil)}
    else
      false ->
        {:noreply, script_list(socket, script_error(:script_changed))}

      {:error, :outcome_unknown} ->
        {:noreply, script_list(socket, script_error(:outcome_unknown))}

      {:error, :harness_changed} ->
        {:noreply,
         socket
         |> assign(:script_harnesses, harnesses)
         |> script_form_error(params, :harness_changed)}

      {:error, reason} ->
        {:noreply, script_form_error(socket, params, reason)}

      _ ->
        {:noreply, script_form_error(socket, params, :not_connected)}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  def script_list(socket, error \\ nil) do
    harnesses = CustomScripts.harnesses()

    socket
    |> assign(
      script_selection: nil,
      script_form: nil,
      script_mode: nil,
      panel_error: error,
      script_harnesses: harnesses
    )
    |> stream(:custom_scripts, CustomScripts.list(), reset: true)
    |> stream(:script_harnesses_list, harnesses, reset: true)
  end

  defp open_script_form(socket, mode, selection, params) do
    assign(socket,
      script_selection: selection,
      script_form: to_form(params, as: :script),
      script_mode: mode,
      panel_error: nil
    )
  end

  defp script_form_error(socket, params, reason) do
    fields = Map.merge(socket.assigns.script_form.params, script_form_fields(params))
    assign(socket, script_form: to_form(fields, as: :script), panel_error: script_error(reason))
  end

  defp script_form_fields(params) do
    fields =
      params
      |> Map.take([
        "title",
        "script_prompt",
        "destination",
        "cwd",
        "harness_id",
        "cli_flags",
        "name",
        "command"
      ])
      |> Map.filter(fn {_key, value} -> is_binary(value) end)

    case Map.fetch(params, "script_messages") do
      {:ok, messages} ->
        Map.put(fields, "script_messages", CustomScripts.draft_messages(messages))

      :error ->
        fields
    end
  end

  defp script_default_harness(script, harnesses) do
    id = script["harness_id"]
    if Enum.any?(harnesses, &(&1["id"] == id)), do: id, else: ""
  end

  defp current_script_harness(nil, _), do: {:error, :harness_changed}

  defp current_script_harness(harness, viewed_harnesses) do
    if harness in viewed_harnesses, do: {:ok, harness}, else: {:error, :harness_changed}
  end

  defp script_destination("", _sessions), do: {:ok, :new}

  defp script_destination(id, sessions) when is_binary(id) do
    if Enum.any?(sessions, &(&1.id == id)), do: {:ok, id}, else: {:error, :session_unavailable}
  end

  defp script_destination(_, _), do: {:error, :session_unavailable}

  defp script_cwd(cwd) when cwd in [nil, ""], do: {:ok, []}

  defp script_cwd(cwd) when is_binary(cwd) do
    if HostProfile.valid_abs_path?(cwd),
      do: {:ok, [cwd: cwd]},
      else: {:error, :invalid_cwd}
  end

  defp script_cwd(_), do: {:error, :invalid_cwd}

  defp script_error(:invalid_script_title),
    do: "Enter a one-line name up to #{CustomScripts.max_title()} bytes."

  defp script_error(:invalid_script_prompt),
    do: "Enter a prompt up to #{CustomScripts.max_prompt()} bytes."

  defp script_error(:invalid_run_prompt),
    do:
      "The saved prompt and additional messages must fit within #{CustomScripts.max_prompt()} bytes."

  defp script_error(:invalid_startup_options),
    do: "Enter valid CLI flags with balanced quotes and at most one {prompt} placeholder."

  defp script_error(:invalid_harness_name), do: "Enter a one-line name for the coding harness."

  defp script_error(:invalid_harness_command),
    do: "Enter one executable name or path. Put its arguments in CLI flags."

  defp script_error(:harness_changed),
    do: "The coding harness changed or is unavailable. Check your selection."

  defp script_error(:script_changed),
    do: "This script changed in another tab. Reopen it before trying again."

  defp script_error(:unknown_harness), do: "Choose a saved coding harness."
  defp script_error(:invalid_cwd), do: "Enter an absolute directory on the selected Rex host."
  defp script_error(:session_unavailable), do: "Choose an available session or create a new one."
  defp script_error(:not_connected), do: "Connect to a Rex host to run a script."

  defp script_error(:outcome_unknown),
    do: "Rex did not confirm the launch. Check the destination before trying again."

  defp script_error(:launch_failed),
    do:
      "Rex could not launch the harness. Check the working directory and the harness installation on this host."

  defp script_error(_), do: "Could not save the script."
end
