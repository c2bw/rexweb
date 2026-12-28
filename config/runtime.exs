import Config

if System.get_env("PHX_SERVER") do
  config :rex_web, RexWebWeb.Endpoint, server: true
end

port = String.to_integer(System.get_env("PORT") || "4000")

if config_env() == :dev do
  if bind = System.get_env("REXWEB_DEV_BIND") do
    case :inet.parse_ipv4strict_address(String.to_charlist(bind)) do
      {:ok, ip} -> config :rex_web, RexWebWeb.Endpoint, http: [ip: ip, port: port]
      {:error, _} -> raise "REXWEB_DEV_BIND must be an IPv4 address, such as 0.0.0.0"
    end
  end
end

read_secret_env = fn env_var, file_env_var ->
  case System.get_env(file_env_var) do
    path when is_binary(path) and byte_size(path) > 0 ->
      case File.read(path) do
        {:ok, content} ->
          trimmed = String.trim(content)

          if trimmed == "" do
            raise "#{file_env_var} points to an empty file: #{path}"
          else
            trimmed
          end

        {:error, reason} ->
          raise "Failed to read #{file_env_var} (#{path}): #{inspect(reason)}"
      end

    _ ->
      System.get_env(env_var)
  end
end

if socket_path = System.get_env("REXWEB_REX_SOCKET") do
  config :rex_web, :rex_socket, socket_path
end

if data_dir = System.get_env("REXWEB_DATA_DIR") do
  trimmed = String.trim(data_dir)
  if trimmed != "", do: config(:rex_web, :data_dir, trimmed)
end

if System.get_env("REXWEB_NO_LOCAL_HOST") in ["1", "true", "TRUE", "yes"] do
  config :rex_web, :no_local_host, true
end

# The input can hold a token that doesn't belong there, so an error says only where it is.
decode_hosts! = fn json, source ->
  case Jason.decode(json) do
    {:ok, decoded} ->
      decoded

    {:error, %{position: position}} ->
      raise "#{source} contains invalid JSON at position #{position}"
  end
end

cond do
  hosts_file = System.get_env("REXWEB_HOSTS_CONFIG") ->
    case File.read(hosts_file) do
      {:ok, raw} ->
        config :rex_web,
               :declarative_hosts,
               decode_hosts!.(raw, "REXWEB_HOSTS_CONFIG (#{hosts_file})")

      {:error, reason} ->
        raise "Failed to read REXWEB_HOSTS_CONFIG (#{hosts_file}): #{inspect(reason)}"
    end

  hosts_json = System.get_env("REXWEB_HOSTS_JSON") ->
    config :rex_web, :declarative_hosts, decode_hosts!.(hosts_json, "REXWEB_HOSTS_JSON")

  true ->
    :ok
end

if username = System.get_env("REXWEB_OPERATOR_USERNAME") do
  config :rex_web, :operator_username, username
end

if password_hash =
     read_secret_env.("REXWEB_OPERATOR_PASSWORD_HASH", "REXWEB_OPERATOR_PASSWORD_HASH_FILE") do
  config :rex_web, :operator_password_hash, password_hash
end

if scrollback = System.get_env("REXWEB_SCROLLBACK_LINES") do
  case Integer.parse(scrollback) do
    {lines, ""} when lines in 0..20_000 -> config :rex_web, :terminal_scrollback_lines, lines
    _ -> raise "REXWEB_SCROLLBACK_LINES must be an integer between 0 and 20000"
  end
end

validate_origin! = fn origin ->
  uri = URI.parse(origin)

  valid? =
    uri.scheme in ["http", "https"] and
      is_binary(uri.host) and
      byte_size(uri.host) > 0 and
      not String.contains?(origin, ["*", " ", "\t", "\r", "\n", ";"]) and
      uri.path in [nil, ""] and
      is_nil(uri.query) and
      is_nil(uri.fragment) and
      is_nil(uri.userinfo)

  unless valid? do
    raise """
    Invalid origin in REXWEB_ALLOWED_ORIGINS: #{inspect(origin)}.
    Use exact http:// or https:// origins without wildcards, paths, or whitespace (e.g. https://rex.internal).
    """
  end

  origin
end

allowed_origins_from_env =
  case System.get_env("REXWEB_ALLOWED_ORIGINS") do
    origins_env when is_binary(origins_env) and byte_size(origins_env) > 0 ->
      origins =
        origins_env
        |> String.split(",", trim: true)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))
        |> Enum.map(validate_origin!)

      config :rex_web, :allowed_origins, origins
      config :rex_web, RexWebWeb.Endpoint, check_origin: origins

      if is_nil(System.get_env("REXWEB_ALLOWED_HOSTS")) do
        derived_hosts =
          origins
          |> Enum.map(&URI.parse/1)
          |> Enum.map(& &1.host)
          |> Enum.reject(&is_nil/1)
          |> Enum.uniq()

        if derived_hosts != [] do
          config :rex_web, :allowed_hosts, derived_hosts
        end
      end

      origins

    _ ->
      if config_env() == :dev do
        default_hosts = ["127.0.0.1", "localhost"]
        default_origins = Enum.map(default_hosts, &"http://#{&1}:#{port}")

        config :rex_web, :allowed_origins, default_origins
        config :rex_web, :allowed_hosts, default_hosts
        config :rex_web, RexWebWeb.Endpoint, check_origin: default_origins
        default_origins
      else
        nil
      end
  end

if hosts_env = System.get_env("REXWEB_ALLOWED_HOSTS") do
  hosts =
    hosts_env
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))

  config :rex_web, :allowed_hosts, hosts
end

secure_cookies =
  case System.get_env("REXWEB_SECURE_COOKIES") do
    val when val in ["1", "true", "TRUE", "yes"] -> true
    _ -> false
  end

config :rex_web, :secure_cookies, secure_cookies

if config_env() == :prod do
  secret_key_base =
    read_secret_env.("SECRET_KEY_BASE", "SECRET_KEY_BASE_FILE") ||
      raise """
      environment variable SECRET_KEY_BASE (or SECRET_KEY_BASE_FILE) is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  _operator_hash =
    read_secret_env.("REXWEB_OPERATOR_PASSWORD_HASH", "REXWEB_OPERATOR_PASSWORD_HASH_FILE") ||
      raise """
      environment variable REXWEB_OPERATOR_PASSWORD_HASH (or REXWEB_OPERATOR_PASSWORD_HASH_FILE) is missing.
      Generate a PBKDF2-SHA256 hash using RexWeb.Auth.hash_password/1.
      """

  allowed_origins =
    case allowed_origins_from_env do
      [_ | _] = list ->
        list

      _ ->
        raise """
        environment variable REXWEB_ALLOWED_ORIGINS is missing.
        Set explicit allowed origins (no wildcards), e.g. https://rex.internal
        """
    end

  bind_ip =
    case System.get_env("REXWEB_BIND_IP") do
      nil ->
        {127, 0, 0, 1}

      "" ->
        {127, 0, 0, 1}

      raw_ip ->
        case :inet.parse_address(String.to_charlist(String.trim(raw_ip))) do
          {:ok, ip} ->
            ip

          {:error, _} ->
            raise "REXWEB_BIND_IP must be a valid IPv4 or IPv6 address (e.g. 127.0.0.1 or 0.0.0.0), got: #{inspect(raw_ip)}"
        end
    end

  host = System.get_env("PHX_HOST") || "127.0.0.1"

  url_scheme =
    if secure_cookies or Enum.all?(allowed_origins, &String.starts_with?(&1, "https://")) do
      "https"
    else
      "http"
    end

  config :rex_web, RexWebWeb.Endpoint,
    url: [host: host, port: port, scheme: url_scheme],
    http: [
      ip: bind_ip,
      port: port
    ],
    check_origin: allowed_origins,
    secret_key_base: secret_key_base
end
