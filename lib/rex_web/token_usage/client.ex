defmodule RexWeb.TokenUsage.Client do
  @moduledoc """
  Asks a host's token_flow for its numbers.

  Whatever answers there isn't trusted: time and size are limited, a redirect is never
  followed, and a reply is checked in full before it is returned. Errors are plain atoms
  that hold nothing of the reply, and nothing is logged.

    * `:unreachable` - no connection, or it ended early
    * `:timeout` - no whole reply in time
    * `:unauthorized` - the token is wrong
    * `:unavailable` - token_flow can't give the numbers now, or a reverse proxy says that
      it isn't there
    * `:not_token_flow` - something else answered
    * `:too_large` - the reply is over 1 MB or in over 20,000 pieces, or its header is over
      16 KB
    * `:tls` - no trusted certificate for this name, or no HTTPS at all

  ## Options

    * `:timeout` - milliseconds for all of it, from the name lookup to the end of the
      reply. 8,000 by default.
    * `:cacerts` - trusted certificates for tests, instead of those of the system.
    * `:lookup` - for tests, in place of `:inet.getaddrs/2`, with the name as a string.
  """

  alias RexWeb.TokenUsage.{Now, Secret, Settings, Usage}

  @default_timeout 8_000
  @max_body_bytes 1_000_000
  # Each piece costs time, even if it is a single byte.
  @max_body_pieces 20_000
  @max_header_bytes 16_384
  @max_addresses 4
  @max_digits 1_000
  @ranges Usage.ranges()

  @type reason ::
          :unreachable
          | :timeout
          | :unauthorized
          | :unavailable
          | :not_token_flow
          | :too_large
          | :tls

  @spec default_timeout() :: pos_integer()
  def default_timeout, do: @default_timeout

  @doc "The present rates."
  @spec now(Settings.t(), keyword()) :: {:ok, Now.t()} | {:error, reason()}
  def now(%Settings{token: %Secret{}} = settings, opts \\ []),
    do: get(settings, "/v1/now", &Now.cast/1, opts)

  @doc "The usage in one of `RexWeb.TokenUsage.Usage.ranges/0`."
  @spec usage(Settings.t(), String.t(), keyword()) :: {:ok, Usage.t()} | {:error, reason()}
  def usage(%Settings{token: %Secret{}} = settings, range, opts \\ []) when range in @ranges,
    do: get(settings, "/v1/usage?range=" <> range, &Usage.cast(&1, range), opts)

  defp get(settings, path, cast, opts) do
    opts = Keyword.validate!(opts, [:cacerts, timeout: @default_timeout, lookup: &lookup/2])
    deadline = now_ms() + opts[:timeout]

    within(opts[:timeout], fn ->
      uri = URI.parse(settings.url)

      with {:ok, conn} <- connect(uri, deadline, opts),
           {:ok, body} <- request(conn, (uri.path || "") <> path, settings.token) do
        decode(body, cast)
      end
    end)
  end

  ## Deadline

  # A name lookup can't be given a time, and connecting can take longer than its own. So
  # all of it runs in a process that is killed at the deadline, which also closes its
  # connection. It is linked, so that it ends with the caller.
  defp within(timeout, fun) do
    reply_to = Process.alias([:reply])

    {pid, monitor} =
      Process.spawn(fn -> send(reply_to, {reply_to, guarded(fun)}) end, [:link, :monitor])

    result =
      receive do
        {^reply_to, result} -> result
        {:DOWN, ^monitor, :process, ^pid, _reason} -> {:crashed, "killed", []}
      after
        timeout -> {:error, :timeout}
      end

    # Nothing of it may stay in the caller's mailbox.
    Process.unlink(pid)
    Process.exit(pid, :kill)
    Process.demonitor(monitor, [:flush])
    Process.unalias(reply_to)
    flush(pid, reply_to)

    with {:crashed, what, stacktrace} <- result,
         do: reraise("the token_flow client crashed (#{what})", stacktrace)
  end

  # The message and stack trace of an error can hold the request with its token, so only
  # the kind of error and the places are kept.
  defp guarded(fun) do
    fun.()
  catch
    kind, reason ->
      what =
        case Exception.normalize(kind, reason, __STACKTRACE__) do
          %module{} -> inspect(module)
          _ -> Atom.to_string(kind)
        end

      {:crashed, what, Enum.map(__STACKTRACE__, &without_values/1)}
  end

  # Not only the arguments: `:error_info` can hold the value that caused the error.
  defp without_values({module, function, args, location}) do
    arity = if is_list(args), do: length(args), else: args
    {module, function, arity, Keyword.take(location, [:file, :line])}
  end

  defp without_values({_function, _args, _location}), do: {__MODULE__, :guarded, 1, []}

  defp flush(pid, reply_to) do
    receive do
      {:EXIT, ^pid, _} -> flush(pid, reply_to)
      {^reply_to, _} -> flush(pid, reply_to)
    after
      0 -> :ok
    end
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  ## Connecting

  defp connect(uri, deadline, opts) do
    with {:ok, tls} <- tls_options(uri.scheme, opts[:cacerts]) do
      case :inet.parse_strict_address(String.to_charlist(uri.host)) do
        {:ok, address} -> connect_any([address], uri, deadline, tls, 0)
        {:error, _} -> connect_by_name(uri, deadline, tls, opts[:lookup])
      end
    end
  end

  # IPv6 is only looked up if IPv4 fails, because many networks don't answer that lookup.
  defp connect_by_name(uri, deadline, tls, lookup) do
    with {:error, first} when first != :tls <-
           connect_family(:inet, uri, deadline, tls, lookup, 1),
         {:error, :unreachable} <- connect_family(:inet6, uri, deadline, tls, lookup, 0) do
      {:error, first}
    end
  end

  defp connect_family(family, uri, deadline, tls, lookup, reserved) do
    case lookup.(uri.host, family) do
      {:ok, addresses} ->
        addresses
        |> Enum.uniq()
        |> Enum.take(@max_addresses)
        |> connect_any(uri, deadline, tls, reserved)

      {:error, _} ->
        {:error, :unreachable}
    end
  end

  defp lookup(name, family), do: :inet.getaddrs(String.to_charlist(name), family)

  # Each address gets an equal share of the time that is left, and `reserved` shares are
  # left over. So one that doesn't answer never uses up the time for the others.
  defp connect_any([address | rest], uri, deadline, tls, reserved) do
    share = div(deadline - now_ms(), 1 + length(rest) + reserved)

    case open(uri, address, tls, max(share, 1)) do
      {:error, reason} when reason != :tls and rest != [] ->
        with {:error, :unreachable} <- connect_any(rest, uri, deadline, tls, reserved),
             do: {:error, reason}

      result ->
        result
    end
  end

  defp connect_any([], _uri, _deadline, _tls, _reserved), do: {:error, :unreachable}

  defp open(uri, address, tls, timeout) do
    opts = [
      # A certificate has the name without the dot of a full name.
      hostname: String.trim_trailing(uri.host, "."),
      mode: :passive,
      max_header_list_size: @max_header_bytes,
      transport_opts: [timeout: timeout] ++ tls
    ]

    scheme = if uri.scheme == "https", do: :https, else: :http

    case Mint.HTTP1.connect(scheme, address, uri.port, opts) do
      {:ok, conn} -> {:ok, conn}
      # The server took the connection, but doesn't speak TLS.
      {:error, %{reason: :closed}} when scheme == :https -> {:error, :tls}
      {:error, error} -> {:error, reason(error)}
    end
  end

  defp tls_options("http", _cacerts), do: {:ok, []}

  # Mint checks the certificate and the name. Without `log_level`, :ssl logs its errors.
  defp tls_options("https", cacerts) do
    {:ok, [cacerts: cacerts || :public_key.cacerts_get(), log_level: :none]}
  rescue
    # This system has no store of certificates.
    _ -> {:error, :tls}
  end

  ## Request

  defp request(conn, target, token) do
    headers = [
      {"accept", "application/json"},
      {"accept-encoding", "identity"},
      {"authorization", "Bearer " <> Secret.reveal(token)},
      {"connection", "close"},
      {"user-agent", "rexweb"}
    ]

    case Mint.HTTP1.request(conn, "GET", target, headers, nil) do
      {:ok, conn, _ref} ->
        read(conn, %{status: nil, size: 0, pieces: 0, body: []})

      {:error, conn, error} ->
        close(conn)
        {:error, reason(error)}
    end
  end

  # Waits as long as it takes, because the deadline ends the whole process.
  defp read(conn, reply) do
    {conn, responses, error} =
      case Mint.HTTP1.recv(conn, 0, :infinity) do
        {:ok, conn, responses} -> {conn, responses, nil}
        {:error, conn, error, responses} -> {conn, responses, error}
      end

    case Enum.reduce_while(responses, reply, &collect/2) do
      %{} = reply when is_nil(error) ->
        read(conn, reply)

      %{} ->
        close(conn)
        {:error, reason(error)}

      result ->
        close(conn)
        result
    end
  end

  # An interim response, after which the real one comes.
  defp collect({:status, _, status}, reply) when status in 100..199 and status != 101,
    do: {:cont, reply}

  defp collect({:status, _, 200}, reply), do: {:cont, %{reply | status: 200}}
  defp collect({:status, _, 401}, _reply), do: {:halt, {:error, :unauthorized}}

  # 502 and 504 are from a reverse proxy.
  defp collect({:status, _, status}, _reply) when status in [429, 500, 502, 503, 504],
    do: {:halt, {:error, :unavailable}}

  defp collect({:status, _, _}, _reply), do: {:halt, {:error, :not_token_flow}}

  defp collect({:headers, _, headers}, %{status: 200} = reply) do
    # Mint has checked that it is a number.
    with {_, length} <- List.keyfind(headers, "content-length", 0),
         true <- String.to_integer(length) > @max_body_bytes do
      {:halt, {:error, :too_large}}
    else
      _ -> {:cont, reply}
    end
  end

  defp collect({:headers, _, _}, reply), do: {:cont, reply}

  defp collect({:data, _, data}, reply) do
    size = reply.size + byte_size(data)
    pieces = reply.pieces + 1

    if size > @max_body_bytes or pieces > @max_body_pieces,
      do: {:halt, {:error, :too_large}},
      else: {:cont, %{reply | size: size, pieces: pieces, body: [reply.body, data]}}
  end

  defp collect({:done, _}, reply), do: {:halt, {:ok, IO.iodata_to_binary(reply.body)}}
  defp collect({:error, _, error}, _reply), do: {:halt, {:error, reason(error)}}

  defp close(conn), do: Mint.HTTP1.close(conn)

  defp reason(%Mint.TransportError{reason: :timeout}), do: :timeout
  defp reason(%Mint.TransportError{reason: reason}) when is_atom(reason), do: :unreachable
  # Such as `{:tls_alert, _}`. Only :ssl has reasons that are no atoms.
  defp reason(%Mint.TransportError{}), do: :tls

  defp reason(%Mint.HTTPError{reason: {limit, _, _}})
       when limit in [:max_header_list_size_exceeded, :response_line_too_long],
       do: :too_large

  defp reason(%Mint.HTTPError{}), do: :not_token_flow

  ## Reply

  defp decode(body, cast) do
    # `strings: :copy`, because parts of the body would keep all of it in memory.
    with false <- long_number?(body, 0),
         {:ok, json} <- Jason.decode(body, strings: :copy),
         {:ok, reply} <- cast.(json) do
      {:ok, reply}
    else
      _ -> {:error, :not_token_flow}
    end
  end

  # Reading a number takes time that grows with the square of its length.
  defp long_number?(_body, @max_digits), do: true

  defp long_number?(<<digit, rest::binary>>, count) when digit in ?0..?9,
    do: long_number?(rest, count + 1)

  defp long_number?(<<_, rest::binary>>, _count), do: long_number?(rest, 0)
  defp long_number?(<<>>, _count), do: false
end
