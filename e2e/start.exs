port = System.fetch_env!("PORT") |> String.to_integer()

Application.put_env(
  :rex_web,
  RexWebWeb.Endpoint,
  Keyword.merge(Application.fetch_env!(:rex_web, RexWebWeb.Endpoint),
    http: [ip: {127, 0, 0, 1}, port: port],
    secret_key_base: System.fetch_env!("SECRET_KEY_BASE"),
    server: true
  )
)

case System.fetch_env!("REXWEB_E2E_MODE") do
  "offline" ->
    {:ok, _} = RexWeb.BrowserBackend.start_link()
    Application.put_env(:rex_web, :rex_backend, RexWeb.BrowserBackend)
    # Asks only the servers that a test starts itself.
    Application.put_env(:rex_web, :token_usage_poll_enabled, true)

  "live" ->
    Application.put_env(:rex_web, :rex_backend, RexWeb.RexBackend.SDK)
end

{:ok, _} = Application.ensure_all_started(:rex_web)

case System.get_env("REXWEB_E2E_SAMPLES") do
  path when is_binary(path) and path != "" ->
    spawn(fn ->
      Stream.repeatedly(fn ->
        bridges = DynamicSupervisor.which_children(RexWeb.TerminalSupervisor)

        longest_mailbox =
          Enum.reduce(bridges, 0, fn {_, pid, _, _}, longest ->
            case Process.info(pid, :message_queue_len) do
              {:message_queue_len, count} -> max(longest, count)
              nil -> longest
            end
          end)

        sample = %{
          bridges: length(bridges),
          sockets: RexWeb.Auth.stats().active_terminal_sockets,
          processes: :erlang.system_info(:process_count),
          memory: :erlang.memory(:total),
          mailbox: longest_mailbox
        }

        File.write!(path <> ".next", Jason.encode!(sample))
        File.rename!(path <> ".next", path)
        Process.sleep(100)
      end)
      |> Stream.run()
    end)

  _ ->
    :ok
end
