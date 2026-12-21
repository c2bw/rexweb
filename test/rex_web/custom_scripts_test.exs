defmodule RexWeb.CustomScriptsTest do
  use ExUnit.Case, async: true

  alias RexWeb.{CustomScripts, HostRegistry}

  setup do
    %{registry: start_supervised!({HostRegistry, name: nil, db_path: nil, no_local_host?: true})}
  end

  test "an empty catalog accepts reusable harnesses with operator-defined commands and flags", %{
    registry: registry
  } do
    assert CustomScripts.harnesses(registry) == []

    assert :ok =
             CustomScripts.save_harness(
               nil,
               %{
                 "name" => "Codex Review",
                 "command" => "codex",
                 "cli_flags" =>
                   ~s(--dangerously-bypass-approvals-and-sandbox --add-dir "/tmp/review files")
               },
               registry
             )

    [harness] = CustomScripts.harnesses(registry)

    assert :ok =
             CustomScripts.save(
               nil,
               %{
                 "title" => "Review",
                 "script_prompt" => "Review.",
                 "harness_id" => harness["id"]
               },
               registry
             )

    [script] = CustomScripts.list(registry)
    assert script["harness_id"] == harness["id"]

    messages = %{
      "1" => " ",
      "2" => "- Keep \"quotes\" and $HOME.",
      "0" => "Check\nthese changes."
    }

    prompt = "Review.\n\nCheck\nthese changes.\n\n- Keep \"quotes\" and $HOME."

    assert {:ok,
            [
              "codex",
              "--dangerously-bypass-approvals-and-sandbox",
              "--add-dir",
              "/tmp/review files",
              "--",
              ^prompt
            ]} =
             CustomScripts.command(harness, script, messages)

    assert :ok =
             CustomScripts.save_harness(
               harness,
               %{harness | "cli_flags" => "--no-alt-screen"},
               registry
             )

    [edited] = CustomScripts.harnesses(registry)
    assert edited["id"] == script["harness_id"]
    assert {:error, :harness_changed} = CustomScripts.delete_harness(harness, registry)
    assert :ok = CustomScripts.delete_harness(edited, registry)
    assert [^script] = CustomScripts.list(registry)
  end

  test "supports exact prompt placement without assuming a specific harness", %{
    registry: registry
  } do
    assert :ok =
             CustomScripts.save_harness(
               nil,
               %{
                 "name" => "Project agent",
                 "command" => "/opt/project tools/agent",
                 "cli_flags" => ~s(--workspace "/tmp/review files" --initial={prompt})
               },
               registry
             )

    [harness] = CustomScripts.harnesses(registry)
    script = %{"script_prompt" => "- Existing prompt"}
    messages = %{"0" => "$HOME\n{prompt}"}

    assert {:ok,
            [
              "/opt/project tools/agent",
              "--workspace",
              "/tmp/review files",
              "--initial=- Existing prompt\n\n$HOME\n{prompt}"
            ]} =
             CustomScripts.command(harness, script, messages)

    too_long = %{"0" => String.duplicate("x", CustomScripts.max_prompt())}
    assert {:error, :invalid_run_prompt} = CustomScripts.command(harness, script, too_long)
  end

  test "validates the executable, quotes, and prompt marker count", %{registry: registry} do
    params = %{"name" => "Review", "command" => "review", "cli_flags" => ""}

    for bad_cmd <- ["review --mode=plan", "/", "./", "../", "/usr/bin/", "/bin/a\e"] do
      assert {:error, :invalid_harness_command} =
               CustomScripts.save_harness(nil, %{params | "command" => bad_cmd}, registry)
    end

    for flags <- [~s(--workspace "unclosed), "{prompt} --initial={prompt}"] do
      assert {:error, :invalid_startup_options} =
               CustomScripts.save_harness(nil, %{params | "cli_flags" => flags}, registry)
    end
  end

  test "legacy scripts retain their old settings without adding built-in harnesses", %{
    registry: registry
  } do
    legacy = %{
      "id" => "legacy",
      "title" => "Old script",
      "script_prompt" => "Keep this prompt.",
      "startup" => %{"harness" => "codex", "codex_profile" => "review"}
    }

    assert :ok = HostRegistry.put_preference("custom_scripts", [legacy], registry)
    assert CustomScripts.previous_flags(legacy) == {"codex", "--profile=review"}
    assert CustomScripts.harnesses(registry) == []
    assert :ok = CustomScripts.save(legacy, %{legacy | "title" => "Updated"}, registry)

    assert [%{"title" => "Updated", "startup" => startup, "harness_id" => ""}] =
             CustomScripts.list(registry)

    assert startup == legacy["startup"]
  end
end
