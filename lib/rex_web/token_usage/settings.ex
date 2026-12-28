defmodule RexWeb.TokenUsage.Settings do
  @moduledoc """
  Where a host's token_flow answers and the token it asks for.

  Settings are typed in the host form (`source: :saved`) or come from the hosts config
  file (`source: :file`). `token` is `nil` when the saved token can't be decrypted.
  """

  alias RexWeb.HostProfile
  alias RexWeb.TokenUsage.Secret

  @max_url_bytes 2_048
  @token_pattern ~r/\A[\x21-\x7E]{32,512}\z/
  @url_pattern ~r/\A[\x21-\x7E]+\z/
  @host_pattern ~r/\A[a-z0-9_-]+(\.[a-z0-9_-]+)*\.?\z/
  @max_token_file_bytes 4_096

  @enforce_keys [:host_id, :url, :token, :source]
  defstruct [:host_id, :url, :token, :source]

  @type t :: %__MODULE__{
          host_id: String.t(),
          url: String.t(),
          token: Secret.t() | nil,
          source: :saved | :file
        }

  @type change :: :remove | %{url: String.t(), token: Secret.t() | nil}

  @doc """
  Checks typed settings, without comparing them to saved ones: a map with `:url`,
  `:token` and the boolean `:remove?`, of which only `:url` is required.

  A blank URL or `remove?: true` removes the settings, and a blank token is `nil`. A
  missing or `nil` URL or an unknown key is an error, so that a mistake never removes
  anything.
  The result holds the token only as a `Secret`.
  """
  @spec cast(term()) :: {:ok, change()} | {:error, atom()}
  def cast(attrs) when is_map(attrs) do
    case {Map.keys(attrs) -- [:url, :token, :remove?], Map.get(attrs, :remove?, false), attrs} do
      {[], true, _} -> {:ok, :remove}
      {[], false, %{url: url}} when not is_nil(url) -> cast_change(url, Map.get(attrs, :token))
      _ -> {:error, :invalid_token_usage}
    end
  end

  def cast(_), do: {:error, :invalid_token_usage}

  defp cast_change(url, token) do
    with {:ok, url} <- cast_url(url), {:ok, token} <- cast_token(token) do
      {:ok, if(url, do: %{url: url, token: token}, else: :remove)}
    end
  end

  @doc "Whether the address is this machine itself (or, in a container, that container)."
  @spec loopback?(String.t()) :: boolean()
  def loopback?(url), do: match?({_scheme, true}, scheme_and_loopback(url))

  @doc "Whether the token would cross the network without encryption."
  @spec unencrypted?(String.t()) :: boolean()
  def unencrypted?(url), do: scheme_and_loopback(url) == {"http", false}

  defp scheme_and_loopback(url) do
    with {:ok, url} when is_binary(url) <- cast_url(url) do
      %URI{scheme: scheme, host: host} = URI.parse(url)
      {scheme, loopback_host?(String.trim_trailing(host, "."))}
    end
  end

  defp loopback_host?("localhost"), do: true

  defp loopback_host?(host) do
    case :inet.parse_strict_address(String.to_charlist(host)) do
      {:ok, {127, _, _, _}} -> true
      {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
      _ -> false
    end
  end

  @doc """
  Reads `token_flow_url` and `token_flow_token_file` of a host in the config file.
  Errors never contain the content of either.
  """
  @spec from_config(String.t(), map()) :: {:ok, t() | nil} | {:error, atom()}
  def from_config(host_id, attrs) do
    path = config_field(attrs, :token_flow_token_file)

    with {:ok, url} <- cast_url(config_field(attrs, :token_flow_url)) do
      case {url, path in [nil, ""]} do
        {nil, true} ->
          {:ok, nil}

        {nil, false} ->
          {:error, :token_flow_url_required}

        {_, true} ->
          {:error, :token_file_required}

        {_, false} ->
          with {:ok, token} <- read_token_file(path) do
            {:ok, %__MODULE__{host_id: host_id, url: url, token: token, source: :file}}
          end
      end
    end
  end

  defp config_field(attrs, key), do: Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key))

  defp read_token_file(path) do
    with true <- HostProfile.valid_abs_path?(path) || {:error, :invalid_token_file_path},
         {:ok, content} <- read_small_file(path),
         {:ok, nil} <- cast_token(content) do
      {:error, :invalid_token_flow_token}
    end
  end

  # Only regular files: a pipe or device could block the start.
  defp read_small_file(path) do
    with {:ok, %{type: :regular, size: size}} <- File.stat(path),
         {:size, true} <- {:size, size <= @max_token_file_bytes},
         {:ok, content} <- File.read(path) do
      {:ok, content}
    else
      {:size, false} -> {:error, :invalid_token_flow_token}
      _ -> {:error, :unreadable_token_file}
    end
  end

  defp cast_token(nil), do: {:ok, nil}
  defp cast_token(%Secret{} = secret), do: secret |> Secret.reveal() |> cast_token()

  defp cast_token(token) when is_binary(token) do
    trimmed = if String.valid?(token), do: String.trim(token), else: token

    cond do
      trimmed == "" -> {:ok, nil}
      Regex.match?(@token_pattern, trimmed) -> {:ok, Secret.wrap(trimmed)}
      true -> {:error, :invalid_token_flow_token}
    end
  end

  defp cast_token(_), do: {:error, :invalid_token_flow_token}

  # Returns one spelling per address, so that two URLs can be compared.
  defp cast_url(nil), do: {:ok, nil}

  defp cast_url(url) when is_binary(url) do
    trimmed = if String.valid?(url), do: String.trim(url), else: url

    cond do
      trimmed == "" -> {:ok, nil}
      byte_size(trimmed) > @max_url_bytes -> {:error, :invalid_token_flow_url}
      true -> normalize_url(trimmed)
    end
  end

  defp cast_url(_), do: {:error, :invalid_token_flow_url}

  defp normalize_url(url) do
    with true <- Regex.match?(@url_pattern, url),
         {:ok, %URI{userinfo: nil, query: nil, fragment: nil, host: host} = uri}
         when is_binary(host) <- URI.new(url),
         scheme = String.downcase(uri.scheme || ""),
         true <- scheme in ["http", "https"],
         host = String.downcase(host),
         true <- valid_host?(host),
         port = uri.port || URI.default_port(scheme),
         true <- port in 1..65_535 do
      path = String.trim_trailing(uri.path || "", "/")
      {:ok, URI.to_string(%URI{scheme: scheme, host: host, port: port, path: path})}
    else
      _ -> {:error, :invalid_token_flow_url}
    end
  end

  defp valid_host?(host) do
    Regex.match?(@host_pattern, host) or
      match?({:ok, _}, :inet.parse_ipv6strict_address(String.to_charlist(host)))
  end
end
