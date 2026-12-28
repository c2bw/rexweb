defmodule RexWeb.HostProfile do
  @moduledoc """
  Operator-configured Rex host profile (M13/M14/M27).

  Supported kinds:
  - `:local_unix` — local Rex Unix domain socket (`socket_path` optional/default or absolute path).
  - `:bridge` — externally managed authenticated bridge socket (`socket_path` + `expected_host_id`).
  - `:ssh` — managed OpenSSH Unix-to-Unix tunnel profile (`ssh_host`, optional `ssh_user`,
    `ssh_port`, `remote_socket_path`, mounted `identity_file` path reference, `use_ssh_agent`,
    `known_hosts_path`, and `expected_host_id`).

  Security invariants:
  - Socket paths, mounted identity file paths, and known_hosts paths remain strictly server-side
    and are never serialized to browser views.
  - Inline private keys, passphrases, and passwords are rejected (`:private_key_not_allowed_in_profile`).
  - A token_flow access token is refused as well (`:token_not_allowed_in_profile`). The registry
    keeps it apart from the profile (`RexWeb.HostRegistry.save_host/4`).
  - Unverified remote schemes (`:tailscale`, `:remote`) remain explicitly gated (`:remote_transport_blocked`).
  """

  @id_pattern ~r/^[a-z0-9][a-z0-9_-]{0,63}$/
  @ssh_host_pattern ~r/^[a-zA-Z0-9][a-zA-Z0-9._:-]{0,252}$/
  @ssh_user_pattern ~r/^[a-zA-Z0-9_][a-zA-Z0-9._-]{0,63}$/
  @forbidden_secret_keys [
    :private_key,
    "private_key",
    :ssh_key,
    "ssh_key",
    :password,
    "password",
    :passphrase,
    "passphrase"
  ]

  @enforce_keys [:id, :name, :kind]
  defstruct [
    :revision,
    :id,
    :name,
    :kind,
    :socket_path,
    :expected_host_id,
    :ssh_host,
    :ssh_user,
    :remote_socket_path,
    :identity_file,
    :known_hosts_path,
    ssh_port: 22,
    use_ssh_agent: false,
    enabled?: true,
    capabilities: %{}
  ]

  @type kind :: :local_unix | :bridge | :ssh | :remote_blocked

  @type t :: %__MODULE__{
          id: String.t(),
          name: String.t(),
          kind: kind(),
          socket_path: String.t() | nil,
          expected_host_id: String.t() | nil,
          ssh_host: String.t() | nil,
          ssh_user: String.t() | nil,
          ssh_port: pos_integer(),
          remote_socket_path: String.t() | nil,
          identity_file: String.t() | nil,
          known_hosts_path: String.t() | nil,
          use_ssh_agent: boolean(),
          enabled?: boolean(),
          capabilities: map()
        }

  @spec new(map()) :: {:ok, t()} | {:error, atom()}
  def new(attrs) when is_map(attrs) do
    cond do
      contains_secret_material?(attrs) -> {:error, :private_key_not_allowed_in_profile}
      contains_token?(attrs) -> {:error, :token_not_allowed_in_profile}
      true -> build_profile(attrs)
    end
  end

  def new(_), do: {:error, :invalid_host_profile}

  defp build_profile(attrs) do
    id = fetch_field(attrs, :id)
    name = fetch_field(attrs, :name) || id
    kind = parse_kind(fetch_field(attrs, :kind) || :local_unix)
    socket = normalize_blank(fetch_field(attrs, :socket_path))
    enabled? = parse_bool(attrs, :enabled?, :enabled, true)
    expected_host_id = normalize_blank(fetch_field(attrs, :expected_host_id))

    ssh_host = normalize_blank(fetch_field(attrs, :ssh_host))
    ssh_user = normalize_blank(fetch_field(attrs, :ssh_user))
    ssh_port = parse_port(normalize_blank(fetch_field(attrs, :ssh_port)))
    remote_socket_path = normalize_blank(fetch_field(attrs, :remote_socket_path))
    identity_file = normalize_blank(fetch_field(attrs, :identity_file))
    known_hosts_path = normalize_blank(fetch_field(attrs, :known_hosts_path))
    use_ssh_agent = parse_bool(attrs, :use_ssh_agent, :use_ssh_agent, false)

    cond do
      not valid_id?(id) ->
        {:error, :invalid_host_id}

      not (is_binary(name) and byte_size(String.trim(name)) in 1..64) ->
        {:error, :invalid_host_name}

      kind == :remote_blocked ->
        {:error, :remote_transport_blocked}

      kind not in [:local_unix, :bridge, :ssh] ->
        {:error, :unsupported_host_kind}

      kind == :bridge and
          not (valid_abs_path?(socket) and
                 is_binary(expected_host_id) and byte_size(expected_host_id) in 1..128) ->
        {:error, :invalid_bridge_profile}

      kind == :local_unix and not (is_nil(socket) or valid_abs_path?(socket)) ->
        {:error, :invalid_socket_path}

      kind == :ssh and
          not valid_ssh_fields?(
            ssh_host,
            ssh_user,
            ssh_port,
            remote_socket_path,
            identity_file,
            known_hosts_path,
            expected_host_id
          ) ->
        {:error, :invalid_ssh_profile}

      true ->
        {:ok,
         %__MODULE__{
           id: id,
           name: String.trim(name),
           kind: kind,
           socket_path: if(kind in [:local_unix, :bridge], do: socket, else: nil),
           expected_host_id: if(kind in [:bridge, :ssh], do: expected_host_id, else: nil),
           ssh_host: if(kind == :ssh, do: ssh_host, else: nil),
           ssh_user: if(kind == :ssh, do: ssh_user, else: nil),
           ssh_port: if(kind == :ssh, do: ssh_port, else: 22),
           remote_socket_path: if(kind == :ssh, do: remote_socket_path, else: nil),
           identity_file: if(kind == :ssh, do: identity_file, else: nil),
           known_hosts_path: if(kind == :ssh, do: known_hosts_path, else: nil),
           use_ssh_agent: if(kind == :ssh, do: use_ssh_agent, else: false),
           enabled?: enabled?,
           capabilities: %{
             local_unix: kind == :local_unix,
             bridge_data: kind in [:bridge, :ssh],
             managed_ssh: kind == :ssh,
             downloads: true,
             loopback_forwards: true,
             uploads: false,
             remote_transport: kind in [:bridge, :ssh]
           }
         }}
    end
  end

  @doc """
  Returns a browser-safe summary map omitting server-side socket paths, mounted
  key paths, known_hosts paths, and credentials.
  """
  @spec public_summary(t(), String.t() | nil) :: map()
  def public_summary(%__MODULE__{} = profile, default_host_id \\ nil) do
    base = %{
      id: profile.id,
      name: profile.name,
      kind: profile.kind,
      enabled?: profile.enabled?,
      default?: profile.id == default_host_id,
      capabilities: profile.capabilities
    }

    if profile.kind == :ssh do
      Map.merge(base, %{
        ssh_host: profile.ssh_host,
        ssh_user: profile.ssh_user,
        ssh_port: profile.ssh_port,
        use_ssh_agent: profile.use_ssh_agent,
        has_identity_file: is_binary(profile.identity_file),
        has_remote_socket_path: is_binary(profile.remote_socket_path),
        has_expected_host_id: is_binary(profile.expected_host_id)
      })
    else
      base
    end
  end

  @doc """
  Serializes a validated profile for SQLite persistence (non-secret metadata only).
  """
  @spec to_storage_map(t()) :: map()
  def to_storage_map(%__MODULE__{} = p) do
    config =
      %{
        "socket_path" => p.socket_path,
        "expected_host_id" => p.expected_host_id,
        "ssh_host" => p.ssh_host,
        "ssh_user" => p.ssh_user,
        "ssh_port" => if(p.kind == :ssh, do: p.ssh_port, else: nil),
        "remote_socket_path" => p.remote_socket_path,
        "identity_file" => p.identity_file,
        "known_hosts_path" => p.known_hosts_path,
        "use_ssh_agent" => if(p.kind == :ssh, do: p.use_ssh_agent, else: nil)
      }
      |> Map.reject(fn {_k, v} -> is_nil(v) end)

    %{
      id: p.id,
      name: p.name,
      kind: p.kind,
      enabled?: p.enabled?,
      config: config
    }
  end

  defp valid_ssh_fields?(
         ssh_host,
         ssh_user,
         ssh_port,
         remote_socket_path,
         identity_file,
         known_hosts_path,
         expected_host_id
       ) do
    is_binary(ssh_host) and Regex.match?(@ssh_host_pattern, ssh_host) and
      (is_nil(ssh_user) or (is_binary(ssh_user) and Regex.match?(@ssh_user_pattern, ssh_user))) and
      is_integer(ssh_port) and ssh_port in 1..65_535 and
      (is_nil(remote_socket_path) or valid_ssh_remote_socket_path?(remote_socket_path)) and
      (is_nil(identity_file) or valid_abs_path?(identity_file)) and
      (is_nil(known_hosts_path) or valid_known_hosts_path?(known_hosts_path)) and
      (is_nil(expected_host_id) or
         (is_binary(expected_host_id) and byte_size(expected_host_id) in 1..128))
  end

  @doc false
  def valid_ssh_remote_socket_path?(path) when is_binary(path) do
    valid_abs_path?(path) and
      not String.contains?(path, [":", "%", "\"", "'"]) and
      not Regex.match?(~r/\s/, path)
  end

  def valid_ssh_remote_socket_path?(_), do: false

  @doc false
  def valid_known_hosts_path?(path) when is_binary(path) do
    valid_abs_path?(path) and
      not String.contains?(path, ["%", "\"", "'"]) and
      not Regex.match?(~r/\s/, path)
  end

  def valid_known_hosts_path?(_), do: false

  @doc false
  def valid_id?(id), do: is_binary(id) and Regex.match?(@id_pattern, id)

  @doc false
  def valid_abs_path?(path) when is_binary(path) do
    byte_size(path) in 1..1024 and
      String.valid?(path) and
      String.starts_with?(path, "/") and
      not Regex.match?(~r/[\x00-\x1F\x7F]/, path) and
      not Enum.any?(String.split(path, "/"), &(&1 == ".."))
  end

  def valid_abs_path?(_), do: false

  defp contains_secret_material?(attrs) do
    Enum.any?(@forbidden_secret_keys, fn key ->
      case Map.fetch(attrs, key) do
        {:ok, val} when val not in [nil, ""] -> true
        _ -> false
      end
    end) or
      Enum.any?(attrs, fn {_k, v} ->
        is_binary(v) and String.contains?(v, "-----BEGIN")
      end)
  end

  # Finds `token_flow_token` at any depth, and `token` anywhere below `token_flow`.
  defp contains_token?(value, names \\ ["token_flow_token"])

  defp contains_token?(map, names) when is_map(map) and not is_struct(map) do
    Enum.any?(map, fn {key, value} ->
      key = if is_atom(key), do: Atom.to_string(key), else: key

      cond do
        value in [nil, ""] -> false
        key in names -> true
        key == "token_flow" -> contains_token?(value, ["token" | names])
        true -> contains_token?(value, names)
      end
    end)
  end

  defp contains_token?(list, names) when is_list(list),
    do: Enum.any?(list, &contains_token?(&1, names))

  defp contains_token?(_, _), do: false

  defp fetch_field(attrs, key) do
    case Map.fetch(attrs, key) do
      {:ok, val} -> val
      :error -> Map.get(attrs, Atom.to_string(key))
    end
  end

  defp parse_bool(attrs, atom_key, str_key, default) do
    raw =
      cond do
        Map.has_key?(attrs, atom_key) -> Map.get(attrs, atom_key)
        Map.has_key?(attrs, Atom.to_string(str_key)) -> Map.get(attrs, Atom.to_string(str_key))
        true -> :missing
      end

    case raw do
      :missing -> default
      nil -> default
      val when val in [true, "true", "1", "yes", "on"] -> true
      _ -> false
    end
  end

  defp parse_port(nil), do: 22
  defp parse_port(p) when is_integer(p), do: p

  defp parse_port(p) when is_binary(p) do
    case Integer.parse(String.trim(p)) do
      {n, ""} -> n
      _ -> :invalid
    end
  end

  defp parse_port(_), do: :invalid

  defp normalize_blank(nil), do: nil

  defp normalize_blank(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp normalize_blank(other), do: other

  defp parse_kind(:local_unix), do: :local_unix
  defp parse_kind("local_unix"), do: :local_unix
  defp parse_kind(:bridge), do: :bridge
  defp parse_kind("bridge"), do: :bridge
  defp parse_kind(:ssh), do: :ssh
  defp parse_kind("ssh"), do: :ssh
  defp parse_kind(:remote), do: :remote_blocked
  defp parse_kind("remote"), do: :remote_blocked
  defp parse_kind(:tailscale), do: :remote_blocked
  defp parse_kind("tailscale"), do: :remote_blocked
  defp parse_kind(_), do: :unknown
end
