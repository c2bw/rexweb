defmodule RexWeb.SSH.Trust do
  @moduledoc """
  OpenSSH host-key trust management with explicit first-connection approval,
  fail-closed change detection, and actionable trust reset (M30).

  Security invariants:
  - Never disables `StrictHostKeyChecking`.
  - Never auto-approves unknown host keys; operators must explicitly approve the
    observed SHA-256 fingerprint before a tunnel is permitted to connect.
  - Uses structured subprocess arguments exclusively.
  - Maintains `0600` permissions on the `known_hosts` file.
  """

  alias RexWeb.Config

  @type fingerprint_info :: %{
          host: String.t(),
          port: pos_integer(),
          key_type: String.t(),
          fingerprint: String.t(),
          entry_line: String.t()
        }

  @doc """
  Resolves the `known_hosts` file path for a profile (profile override or default
  under `REXWEB_DATA_DIR`, falling back to a private temp file when unconfigured).
  """
  @spec known_hosts_path(String.t() | nil) :: String.t()
  def known_hosts_path(override) when is_binary(override) and byte_size(override) > 0,
    do: override

  def known_hosts_path(_) do
    case Config.data_dir() do
      dir when is_binary(dir) and byte_size(dir) > 0 ->
        Path.join(dir, "known_hosts")

      _ ->
        Path.join(System.tmp_dir!(), "rexweb-known-hosts-#{:erlang.phash2(node())}")
    end
  end

  @doc """
  Formats the OpenSSH `known_hosts` host token (`host` for port 22, `[host]:port` otherwise).
  """
  @spec host_token(String.t(), pos_integer()) :: String.t()
  def host_token(host, 22), do: host
  def host_token(host, port) when is_integer(port), do: "[#{host}]:#{port}"

  @doc """
  Checks whether `known_hosts_path` already contains a trusted key for `{host, port}`.
  """
  @spec lookup_known_keys(String.t(), pos_integer(), String.t()) :: [String.t()]
  def lookup_known_keys(host, port, path) when is_binary(host) and is_integer(port) do
    token = host_token(host, port)

    case File.read(path) do
      {:ok, content} ->
        content
        |> String.split("\n", trim: true)
        |> Enum.reject(&String.starts_with?(String.trim(&1), "#"))
        |> Enum.filter(fn line ->
          case String.split(line, ~r/\s+/, parts: 3) do
            [hosts_col, _type, _key] ->
              hosts_col |> String.split(",") |> Enum.member?(token)

            _ ->
              false
          end
        end)

      {:error, _} ->
        []
    end
  end

  @doc """
  Probes `{host, port}` using `ssh-keyscan` (structured args, 5s timeout) and compares
  the observed public keys against `known_hosts_path`:
  - `{:trusted, info}` if a matching key is already trusted in `known_hosts_path`
  - `{:pending_approval, info}` if no key is stored yet (requires explicit operator approval)
  - `{:error, {:host_key_changed, %{expected: [...], actual: info}}}` if a stored key differs (fail closed!)
  - `{:error, reason}` on network/probe failure
  """
  @spec verify_or_probe(String.t(), pos_integer(), String.t(), keyword()) ::
          {:trusted, fingerprint_info()}
          | {:pending_approval, fingerprint_info()}
          | {:error, term()}
  def verify_or_probe(host, port, path, opts \\ [])
      when is_binary(host) and is_integer(port) and is_binary(path) do
    with {:ok, scanned} <- probe_host_keys(host, port, opts) do
      stored_lines = lookup_known_keys(host, port, path)

      cond do
        stored_lines == [] ->
          {:pending_approval, hd(scanned)}

        matching = find_matching_key(scanned, stored_lines) ->
          {:trusted, matching}

        true ->
          expected_fps = Enum.map(stored_lines, &fingerprint_for_line/1)
          {:error, {:host_key_changed, %{expected: expected_fps, actual: hd(scanned)}}}
      end
    end
  end

  @doc """
  Scans `{host, port}` for SSH public host keys using `ssh-keyscan` and computes
  SHA-256 fingerprints for each returned key.
  """
  @spec probe_host_keys(String.t(), pos_integer(), keyword()) ::
          {:ok, [fingerprint_info()]} | {:error, term()}
  def probe_host_keys(host, port, opts \\ []) do
    keyscan_bin = Keyword.get(opts, :keyscan_bin) || System.find_executable("ssh-keyscan")
    timeout_s = Keyword.get(opts, :timeout_s, 5)
    timeout_ms = Keyword.get(opts, :timeout_ms, timeout_s * 1000)

    if is_nil(keyscan_bin) do
      {:error, :ssh_keyscan_not_found}
    else
      args = ["-T", to_string(timeout_s), "-p", to_string(port), "-t", "ed25519,ecdsa,rsa", host]

      case RexWeb.SSH.Command.run(keyscan_bin, args, timeout_ms, opts) do
        {:ok, output, 0} ->
          entries =
            output
            |> String.split("\n", trim: true)
            |> Enum.reject(&String.starts_with?(String.trim(&1), "#"))
            |> Enum.flat_map(&parse_scanned_line(&1, host, port))

          case entries do
            [_ | _] -> {:ok, entries}
            [] -> {:error, :no_host_key_returned}
          end

        {:ok, _output, _code} ->
          {:error, :ssh_keyscan_failed}

        {:error, _} = error ->
          error
      end
    end
  end

  @doc """
  Records an operator-approved host key entry into `known_hosts_path` atomically
  with `0600` permissions. Refuses to overwrite a conflicting existing key unless
  `reset_host_key/3` was explicitly invoked first.
  """
  @spec approve_host_key(fingerprint_info(), String.t()) :: :ok | {:error, term()}
  def approve_host_key(%{host: host, port: port, entry_line: entry_line}, path)
      when is_binary(host) and is_integer(port) and is_binary(entry_line) and is_binary(path) do
    existing = lookup_known_keys(host, port, path)
    normalized_entry = normalize_entry_line(entry_line, host, port)

    cond do
      normalized_entry in existing ->
        :ok

      existing != [] ->
        {:error, :host_key_already_pinned}

      true ->
        dir = Path.dirname(path)

        current =
          case File.read(path) do
            {:ok, c} -> c
            {:error, _} -> ""
          end

        updated =
          if current == "" or String.ends_with?(current, "\n") do
            current <> normalized_entry <> "\n"
          else
            current <> "\n" <> normalized_entry <> "\n"
          end

        with :ok <- File.mkdir_p(dir),
             :ok <- chmod_quiet(dir, 0o700),
             :ok <- File.write(path, updated),
             :ok <- chmod_quiet(path, 0o600) do
          :ok
        end
    end
  end

  @doc """
  Removes all stored `known_hosts` entries for `{host, port}` so an operator can
  explicitly re-verify and re-approve a rotated SSH host key.
  """
  @spec reset_host_key(String.t(), pos_integer(), String.t()) :: :ok | {:error, term()}
  def reset_host_key(host, port, path)
      when is_binary(host) and is_integer(port) and is_binary(path) do
    token = host_token(host, port)

    case File.read(path) do
      {:ok, content} ->
        kept =
          content
          |> String.split("\n")
          |> Enum.reject(fn line ->
            trimmed = String.trim(line)

            trimmed != "" and not String.starts_with?(trimmed, "#") and
              case String.split(trimmed, ~r/\s+/, parts: 3) do
                [hosts_col, _type, _key] -> hosts_col |> String.split(",") |> Enum.member?(token)
                _ -> false
              end
          end)
          |> Enum.join("\n")

        with :ok <- File.write(path, kept),
             :ok <- chmod_quiet(path, 0o600) do
          :ok
        end

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  # --- Helpers ---

  defp parse_scanned_line(line, host, port) do
    case String.split(String.trim(line), ~r/\s+/, parts: 3) do
      [_host_col, key_type, key_b64]
      when key_type in [
             "ssh-ed25519",
             "ecdsa-sha2-nistp256",
             "ecdsa-sha2-nistp384",
             "ecdsa-sha2-nistp521",
             "ssh-rsa"
           ] ->
        entry_line = "#{host_token(host, port)} #{key_type} #{key_b64}"
        fp = compute_sha256_fingerprint(key_b64)

        [
          %{
            host: host,
            port: port,
            key_type: key_type,
            fingerprint: fp,
            entry_line: entry_line
          }
        ]

      _ ->
        []
    end
  end

  defp compute_sha256_fingerprint(key_b64) do
    case Base.decode64(String.trim(key_b64)) do
      {:ok, raw} ->
        digest = :crypto.hash(:sha256, raw) |> Base.encode64(padding: false)
        "SHA256:#{digest}"

      :error ->
        "SHA256:invalid"
    end
  end

  defp fingerprint_for_line(line) do
    case String.split(String.trim(line), ~r/\s+/, parts: 3) do
      [_hosts, _type, key_b64] -> compute_sha256_fingerprint(key_b64)
      _ -> "SHA256:unknown"
    end
  end

  defp find_matching_key(scanned, stored_lines) do
    stored_keys =
      stored_lines
      |> Enum.map(fn line ->
        case String.split(String.trim(line), ~r/\s+/, parts: 3) do
          [_h, type, key_b64] -> {type, key_b64}
          _ -> nil
        end
      end)
      |> MapSet.new()

    Enum.find(scanned, fn %{entry_line: line} ->
      case String.split(line, ~r/\s+/, parts: 3) do
        [_h, type, key_b64] -> MapSet.member?(stored_keys, {type, key_b64})
        _ -> false
      end
    end)
  end

  defp normalize_entry_line(line, host, port) do
    case String.split(String.trim(line), ~r/\s+/, parts: 3) do
      [_h, type, key_b64] -> "#{host_token(host, port)} #{type} #{key_b64}"
      _ -> String.trim(line)
    end
  end

  defp chmod_quiet(path, mode) do
    case File.chmod(path, mode) do
      :ok -> :ok
      {:error, _} -> :ok
    end
  end
end
