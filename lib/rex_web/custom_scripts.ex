defmodule RexWeb.CustomScripts do
  @moduledoc "The operator's saved prompts and reusable coding harnesses."

  alias RexWeb.HostRegistry

  @key "custom_scripts"
  @harness_key "custom_script_harnesses"
  @max_title 120
  @max_prompt 16_384
  @max_flags 4096
  @prompt_marker "{prompt}"
  @message_keys Enum.map(0..7, &Integer.to_string/1)

  def max_title, do: @max_title
  def max_prompt, do: @max_prompt
  def max_flags, do: @max_flags
  def message_keys, do: @message_keys

  def list(registry \\ HostRegistry), do: HostRegistry.get_preference(@key, registry) || []

  def harnesses(registry \\ HostRegistry),
    do: HostRegistry.get_preference(@harness_key, registry) || []

  def save_harness(expected, params, registry \\ HostRegistry) do
    flags = Map.get(params, "cli_flags", "")

    with {:ok, name} <- validate_title(params["name"], :invalid_harness_name),
         {:ok, command} <- validate_command(params["command"]),
         {:ok, _args} <- parse_flags(flags) do
      entry = %{
        "id" => entry_id(expected),
        "name" => name,
        "command" => command,
        "cli_flags" => flags
      }

      change(@harness_key, expected, entry, :harness_changed, registry)
    end
  end

  def delete_harness(expected, registry \\ HostRegistry),
    do: change(@harness_key, expected, nil, :harness_changed, registry)

  def save(expected, params, registry \\ HostRegistry) do
    prompt = params["script_prompt"]
    harness_id = Map.get(params, "harness_id", "")

    with {:ok, title} <- validate_title(params["title"], :invalid_script_title),
         :ok <- validate_prompt(prompt),
         :ok <- validate_harness_id(harness_id, registry) do
      entry =
        (expected || %{})
        |> Map.merge(%{
          "id" => entry_id(expected),
          "title" => title,
          "script_prompt" => prompt,
          "harness_id" => harness_id
        })

      change(@key, expected, entry, :script_changed, registry)
    end
  end

  def delete(expected, registry \\ HostRegistry),
    do: change(@key, expected, nil, :script_changed, registry)

  def command(%{"command" => command, "cli_flags" => flags}, script, messages) do
    with {:ok, prompt} <- assemble_prompt(script["script_prompt"], messages),
         {:ok, args} <- parse_flags(flags) do
      args =
        cond do
          Enum.any?(args, &String.contains?(&1, @prompt_marker)) ->
            Enum.map(args, &String.replace(&1, @prompt_marker, fn _ -> prompt end))

          "--" in args ->
            args ++ [prompt]

          true ->
            args ++ ["--", prompt]
        end

      {:ok, [command | args]}
    end
  end

  def command(_, _, _), do: {:error, :unknown_harness}

  def draft_messages(messages) when is_map(messages) do
    messages
    |> Map.take(@message_keys)
    |> Map.filter(fn {_key, value} -> is_binary(value) end)
    |> Map.put_new("0", "")
  end

  def draft_messages(_), do: %{"0" => ""}

  defp assemble_prompt(header, messages) do
    parts = Enum.map(@message_keys, &Map.get(messages, &1, ""))

    if Enum.all?(parts, &valid_prompt_text?/1) do
      parts = Enum.reject(parts, &(String.trim(&1) == ""))
      prompt = Enum.join([header | parts], "\n\n")

      if byte_size(prompt) <= @max_prompt, do: {:ok, prompt}, else: {:error, :invalid_run_prompt}
    else
      {:error, :invalid_run_prompt}
    end
  end

  def previous_flags(%{"startup" => %{"harness" => harness, "cli_flags" => flags}})
      when is_binary(flags) and flags != "",
      do: {harness, flags}

  def previous_flags(%{"startup" => %{"harness" => harness} = startup}) do
    fields =
      case harness do
        "codex" -> [{"codex_model", "--model"}, {"codex_profile", "--profile"}]
        "agy" -> [{"agy_model", "--model"}, {"agy_effort", "--effort"}]
        _ -> []
      end

    flags =
      for {key, flag} <- fields,
          value = startup[key],
          is_binary(value) and value != "",
          do: flag <> "=" <> value

    if flags != [], do: {harness, Enum.join(flags, " ")}
  end

  def previous_flags(_), do: nil

  defp validate_harness_id("", _registry), do: :ok

  defp validate_harness_id(id, registry) do
    if Enum.any?(harnesses(registry), &(&1["id"] == id)),
      do: :ok,
      else: {:error, :unknown_harness}
  end

  defp validate_command(command) when is_binary(command) and byte_size(command) <= 4096 do
    with true <- String.valid?(command) and not Regex.match?(~r/[\x00-\x1F\x7F]/, command),
         command <- String.trim(command),
         true <- valid_executable_ref?(command) do
      {:ok, command}
    else
      _ -> {:error, :invalid_harness_command}
    end
  end

  defp validate_command(_), do: {:error, :invalid_harness_command}

  defp valid_executable_ref?(command) do
    cond do
      command in ["", "/", "./", "../"] ->
        false

      String.ends_with?(command, "/") ->
        false

      String.starts_with?(command, ["/", "./", "../"]) ->
        true

      true ->
        Regex.match?(~r/\A[\w.+][\w.+-]*\z/, command)
    end
  end

  defp parse_flags(flags) when is_binary(flags) and byte_size(flags) <= @max_flags do
    if String.valid?(flags) and not String.contains?(flags, ["\0", "\n", "\r"]) do
      args = OptionParser.split(flags)
      occurrences = Enum.sum_by(args, &length(:binary.matches(&1, @prompt_marker)))
      if occurrences <= 1, do: {:ok, args}, else: {:error, :invalid_startup_options}
    else
      {:error, :invalid_startup_options}
    end
  rescue
    RuntimeError -> {:error, :invalid_startup_options}
  end

  defp parse_flags(_), do: {:error, :invalid_startup_options}

  defp entry_id(nil), do: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
  defp entry_id(entry), do: entry["id"]

  defp change(key, expected, replacement, conflict, registry) do
    HostRegistry.update_preference(
      key,
      fn entries ->
        entries = entries || []

        cond do
          is_nil(expected) ->
            {:ok, entries ++ [replacement]}

          expected in entries ->
            {:ok,
             Enum.flat_map(entries, fn
               ^expected -> List.wrap(replacement)
               entry -> [entry]
             end)}

          true ->
            {:error, conflict}
        end
      end,
      registry
    )
  end

  defp validate_title(title, error) when is_binary(title) and byte_size(title) <= @max_title do
    if String.valid?(title) and not String.contains?(title, ["\0", "\n", "\r"]) and
         String.trim(title) != "",
       do: {:ok, String.trim(title)},
       else: {:error, error}
  end

  defp validate_title(_, error), do: {:error, error}

  defp validate_prompt(prompt) do
    if valid_prompt_text?(prompt) and String.trim(prompt) != "",
      do: :ok,
      else: {:error, :invalid_script_prompt}
  end

  defp valid_prompt_text?(text) when is_binary(text) and byte_size(text) <= @max_prompt,
    do: String.valid?(text) and not String.contains?(text, "\0")

  defp valid_prompt_text?(_), do: false
end
