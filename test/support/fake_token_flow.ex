defmodule RexWeb.FakeTokenFlow do
  @moduledoc """
  A token_flow for tests, on a random port of this machine. Any number can run at once.

      fake = start_supervised!(FakeTokenFlow)
      settings = FakeTokenFlow.settings(fake, "box")
      FakeTokenFlow.reply(fake, :now, FakeTokenFlow.now(rates: %{}))
      FakeTokenFlow.reply(fake, "1h", :hang)
      FakeTokenFlow.requests(fake)

  To start several with `start_supervised!`, give each an `:id`:
  `start_supervised!({FakeTokenFlow, id: :b})`.

  Without `reply/3` it answers like the real one: it asks for the token, knows all ranges,
  and has the same numbers each time, with bars that end now.

  ## Replies

    * a map - status 200 with this as JSON
    * `{status, body}` or `{status, headers, body}` - the body is a map or a binary
    * `{:redirect, url}`
    * `{:delay, ms, reply}` - waits before it answers
    * `{:drip, ms, reply}` - sends one byte, waits, sends the next
    * `:hang` - never answers
    * `{:endless, binary}` - sends this again and again after the header of a good reply
    * `{:raw, binary}` - sends this and closes, without adding a header
    * `:close` - closes without an answer
    * `:default` - the realistic one
    * a function that gets the request and returns one of these

  ## Options

    * `:id` - for `start_supervised!`
    * `:token` - a random one by default
    * `:ip` - `{127, 0, 0, 1}` by default; IPv6 works too
    * `:port` - to start it again where it was
    * `:tls` - `true` for HTTPS with a new certificate for `localhost` and `127.0.0.1`, or
      a list of other names. `cacerts/1` returns the authority that signed it.
  """

  use GenServer

  alias RexWeb.TokenUsage.{Secret, Settings}

  @harnesses ~w(claude codex agy)
  @fields [:input, :cache_write, :cache_read, :output]

  # Seconds of a bar and number of bars, as in token_flow.
  @ranges %{
    "5m" => {10, 30},
    "30m" => {60, 30},
    "1h" => {120, 30},
    "6h" => {600, 36},
    "24h" => {3_600, 24},
    "7d" => {21_600, 28},
    "30d" => {86_400, 30},
    "1y" => {604_800, 52}
  }

  @type request :: %{
          method: String.t(),
          path: String.t(),
          query: %{String.t() => String.t()},
          headers: %{String.t() => String.t()}
        }

  def child_spec(opts) do
    {id, opts} = Keyword.pop(opts, :id, __MODULE__)
    %{id: id, start: {__MODULE__, :start_link, [opts]}, restart: :temporary}
  end

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts)

  @doc "The address without a path, such as `http://127.0.0.1:41234`."
  def url(fake), do: GenServer.call(fake, :info).url
  def port(fake), do: GenServer.call(fake, :info).port
  def token(fake), do: GenServer.call(fake, :info).token
  def cacerts(fake), do: GenServer.call(fake, :info).cacerts

  @doc "Settings that lead here, as the host registry returns them."
  def settings(fake, host_id \\ "box") do
    %{url: url, token: token} = GenServer.call(fake, :info)
    %Settings{host_id: host_id, url: url, token: Secret.wrap(token), source: :saved}
  end

  @doc "Sets the reply for `:now`, a range such as `\"1h\"`, or `:all`, which clears the others."
  def reply(fake, what, reply), do: GenServer.call(fake, {:reply, what, reply})

  @doc "All requests so far, the oldest first, also refused ones."
  @spec requests(GenServer.server()) :: [request()]
  def requests(fake), do: GenServer.call(fake, :requests)

  def clear_requests(fake), do: GenServer.call(fake, :clear_requests)

  @doc "The number of connections that are open now."
  def connections(fake), do: GenServer.call(fake, :connections)

  @doc "The realistic reply to `/v1/now`, with changes such as `importing: true`."
  def now(changes \\ []) do
    rates = %{
      "claude" => %{input: 151.2, output: 28.5},
      "codex" => %{input: 19.75, output: 3.5},
      "agy" => %{input: 0.0, output: 0.0}
    }

    Map.merge(
      %{at: System.os_time(:second), rates: rates} |> Map.merge(status()),
      Map.new(changes)
    )
  end

  @doc "The realistic reply to `/v1/usage`, with changes such as `bars: []`."
  def usage(range, changes \\ []) do
    {bar, count} = Map.fetch!(@ranges, range)
    newest = div(System.os_time(:second), bar) * bar
    from = newest - (count - 1) * bar

    bars =
      for index <- 0..(count - 1) do
        harnesses = Map.new(@harnesses, &{&1, counts(&1, index, bar)})
        %{start: from + index * bar, harnesses: harnesses, models: models(harnesses)}
      end

    totals =
      Map.new(@harnesses, fn harness ->
        all = Enum.map(bars, & &1.harnesses[harness])

        {harness,
         Map.new(@fields, fn field -> {field, all |> Enum.map(& &1[field]) |> Enum.sum()} end)}
      end)

    %{range: range, from: from, to: newest + bar, bar_seconds: bar, totals: totals, bars: bars}
    |> Map.merge(status())
    |> Map.merge(Map.new(changes))
  end

  defp status do
    readers = %{
      "claude" => %{state: "ok"},
      "codex" => %{state: "ok"},
      "agy" => %{state: "not_found"}
    }

    %{readers: readers, store: %{state: "ok"}, importing: false}
  end

  # All of a harness is of one model, but Claude's cache writes are of another.
  defp models(harnesses) do
    zero = counts(0)

    Map.new(harnesses, fn
      {harness, ^zero} ->
        {harness, []}

      {"claude", counts} ->
        {"claude",
         [
           Map.put(%{zero | cache_write: counts.cache_write}, :model, "claude-large"),
           Map.put(%{counts | cache_write: 0}, :model, "claude-small")
         ]}

      {harness, counts} ->
        {harness, [Map.put(counts, :model, "#{harness}-model")]}
    end)
  end

  # Codex pauses now and then, and AGY isn't used at all.
  defp counts("claude", index, bar), do: counts((rem(index * 7, 5) + 1) * bar)
  defp counts("codex", index, bar) when rem(index, 4) != 0, do: counts(rem(index, 3) * bar)
  defp counts(_harness, _index, _bar), do: counts(0)

  defp counts(size),
    do: %{input: size * 12, cache_write: size * 30, cache_read: size * 900, output: size * 9}

  ## Process

  @impl true
  def init(opts) do
    # So that `terminate/2` runs, also when the test ends.
    Process.flag(:trap_exit, true)
    ip = Keyword.get(opts, :ip, {127, 0, 0, 1})
    family = if tuple_size(ip) == 8, do: :inet6, else: :inet
    port = Keyword.get(opts, :port, 0)
    options = [:binary, family, ip: ip, active: false, reuseaddr: true, backlog: 128]
    {tls, cacerts} = certificate(Keyword.get(opts, :tls, false))

    with {:ok, listener} <- :gen_tcp.listen(port, options),
         {:ok, port} <- :inet.port(listener) do
      fake = self()
      scheme = if tls, do: "https", else: "http"

      info = %{
        url: URI.to_string(%URI{scheme: scheme, host: to_string(:inet.ntoa(ip)), port: port}),
        port: port,
        token:
          Keyword.get_lazy(opts, :token, fn -> Base.encode16(:crypto.strong_rand_bytes(32)) end),
        cacerts: cacerts
      }

      acceptor = spawn_link(fn -> accept(fake, listener, tls) end)

      {:ok,
       %{
         info: info,
         listener: listener,
         acceptor: acceptor,
         connections: MapSet.new(),
         replies: %{},
         requests: []
       }}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call(:info, _from, state), do: {:reply, state.info, state}

  def handle_call({:reply, :all, reply}, _from, state),
    do: {:reply, :ok, %{state | replies: %{all: reply}}}

  def handle_call({:reply, what, reply}, _from, state)
      when what == :now or is_map_key(@ranges, what),
      do: {:reply, :ok, put_in(state.replies[what], reply)}

  def handle_call(:requests, _from, state), do: {:reply, Enum.reverse(state.requests), state}
  def handle_call(:clear_requests, _from, state), do: {:reply, :ok, %{state | requests: []}}
  def handle_call(:connections, _from, state), do: {:reply, MapSet.size(state.connections), state}

  def handle_call(:connected, {pid, _}, state) do
    Process.monitor(pid)
    {:reply, :ok, update_in(state.connections, &MapSet.put(&1, pid))}
  end

  def handle_call({:request, request}, _from, state) do
    what = if request.path =~ ~r{/v1/now\z}, do: :now, else: request.query["range"]
    reply = Map.get(state.replies, what) || Map.get(state.replies, :all, :default)
    {:reply, {reply, state.info.token}, update_in(state.requests, &[request | &1])}
  end

  @impl true
  def handle_info({:DOWN, _, :process, pid, _}, state),
    do: {:noreply, update_in(state.connections, &MapSet.delete(&1, pid))}

  def handle_info({:EXIT, acceptor, reason}, %{acceptor: acceptor} = state),
    do: {:stop, reason, state}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    :gen_tcp.close(state.listener)
    # The connections are linked to it.
    Process.exit(state.acceptor, :kill)
  end

  ## Connections

  defp accept(fake, listener, tls) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        pid =
          spawn_link(fn ->
            receive do: (:go -> :ok)
            GenServer.call(fake, :connected)
            serve(fake, socket, tls)
          end)

        :ok = :gen_tcp.controlling_process(socket, pid)
        send(pid, :go)
        accept(fake, listener, tls)

      {:error, _} ->
        :ok
    end
  end

  defp serve(fake, socket, nil), do: answer(fake, {:gen_tcp, socket})

  defp serve(fake, socket, tls) do
    case :ssl.handshake(socket, tls, 5_000) do
      {:ok, socket} -> answer(fake, {:ssl, socket})
      _refused_by_client -> :ok
    end
  end

  defp answer(fake, conn) do
    with {:ok, request} <- read_request(conn, "") do
      {reply, token} = GenServer.call(fake, {:request, request})
      respond(conn, reply, request, token)
    end

    close(conn)
  end

  defp read_request(conn, buffer) do
    if String.ends_with?(buffer, "\r\n\r\n") do
      [line | headers] = String.split(buffer, "\r\n", trim: true)
      [method, target, _version] = String.split(line, " ")
      uri = URI.parse(target)

      headers =
        Map.new(headers, fn header ->
          [name, value] = String.split(header, ":", parts: 2)
          {String.downcase(name), String.trim(value)}
        end)

      query = URI.decode_query(uri.query || "")
      {:ok, %{method: method, path: uri.path, query: query, headers: headers}}
    else
      with {:ok, data} <- recv(conn), do: read_request(conn, buffer <> data)
    end
  end

  defp respond(conn, :default, request, token),
    do: respond(conn, default(request, token), request, token)

  defp respond(conn, reply, request, token) when is_function(reply, 1),
    do: respond(conn, reply.(request), request, token)

  defp respond(conn, {:delay, ms, reply}, request, token) do
    Process.sleep(ms)
    respond(conn, reply, request, token)
  end

  defp respond(_conn, :close, _request, _token), do: :ok
  defp respond(conn, :hang, _request, _token), do: wait_closed(conn)
  defp respond(conn, {:raw, data}, _request, _token), do: send_data(conn, data)

  defp respond(conn, {:endless, data}, _request, _token) do
    with :ok <- send_data(conn, "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n\r\n"),
         do: repeat(conn, data)
  end

  defp respond(conn, {:drip, ms, reply}, request, token) do
    reply = if reply == :default, do: default(request, token), else: reply

    reply
    |> encode()
    |> IO.iodata_to_binary()
    |> :binary.bin_to_list()
    |> Enum.reduce_while(:ok, fn byte, :ok ->
      Process.sleep(ms)
      if send_data(conn, <<byte>>) == :ok, do: {:cont, :ok}, else: {:halt, :ok}
    end)
  end

  defp respond(conn, reply, _request, _token), do: send_data(conn, encode(reply))

  defp default(request, token) do
    range = request.query["range"]

    cond do
      request.headers["authorization"] != "Bearer " <> token -> {401, %{error: "unauthorized"}}
      request.path =~ ~r{/v1/now\z} -> now()
      not (request.path =~ ~r{/v1/usage\z}) -> {404, %{error: "not_found"}}
      is_map_key(@ranges, range) -> usage(range)
      true -> {400, %{error: "unknown_range"}}
    end
  end

  defp encode({:raw, data}), do: data
  defp encode({:redirect, url}), do: encode({302, [{"location", url}], ""})
  defp encode({status, body}), do: encode({status, [], body})
  defp encode(%{} = body), do: encode({200, [], body})

  defp encode({status, headers, body}) do
    body = if is_binary(body), do: body, else: Jason.encode!(body)

    headers =
      [
        {"content-type", "application/json"},
        {"cache-control", "no-store"},
        {"content-length", byte_size(body)}
      ] ++ headers

    [
      "HTTP/1.1 #{status} #{Plug.Conn.Status.reason_phrase(status)}\r\n",
      Enum.map(headers, fn {name, value} -> "#{name}: #{value}\r\n" end),
      "\r\n",
      body
    ]
  end

  defp repeat(conn, data) do
    if send_data(conn, data) == :ok, do: repeat(conn, data), else: :ok
  end

  defp wait_closed(conn) do
    with {:ok, _} <- recv(conn), do: wait_closed(conn)
  end

  defp recv({module, socket}), do: module.recv(socket, 0)
  defp send_data({module, socket}, data), do: module.send(socket, data)
  defp close({module, socket}), do: module.close(socket)

  ## Certificate

  defp certificate(false), do: {nil, []}

  defp certificate(true),
    do: certificate([{:dNSName, ~c"localhost"}, {:iPAddress, <<127, 0, 0, 1>>}])

  defp certificate(names) do
    names = {:Extension, {2, 5, 29, 17}, false, names}
    key = [digest: :sha256, key: {:namedCurve, :secp256r1}]
    chain = %{root: key, intermediates: [], peer: [extensions: [names]] ++ key}

    %{server_config: server, client_config: client} =
      :public_key.pkix_test_data(%{server_chain: chain, client_chain: chain})

    {[log_level: :none] ++ Keyword.take(server, [:cert, :key, :cacerts]), client[:cacerts]}
  end
end
