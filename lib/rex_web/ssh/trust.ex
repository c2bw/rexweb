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

  require Logger

  alias RexWeb.Config

  @type fingerprint_info :: %{
          host: String.t(),
          port: pos_integer(),
          key_type: String.t(),
          fingerprint: String.t(),
          entry_line: String.t()
        }

  @allowed_key_types [
    "ssh-ed25519",
    "ecdsa-sha2-nistp256",
    "ecdsa-sha2-nistp384",
    "ecdsa-sha2-nistp521",
    "ssh-rsa"
  ]

  @key_type_priority %{
    "ssh-ed25519" => 0,
    "ecdsa-sha2-nistp256" => 1,
    "ecdsa-sha2-nistp384" => 2,
    "ecdsa-sha2-nistp521" => 3,
    "ssh-rsa" => 4
  }

  @doc """
  Resolves the `known_hosts` file path for a profile (profile override or default
  under `REXWEB_DATA_DIR`, falling back to a private per-node `0700` directory
  when unconfigured).
  """
  @spec known_hosts_path(String.t() | nil) :: String.t()
  def known_hosts_path(override) when is_binary(override) and byte_size(override) > 0,
    do: override

  def known_hosts_path(_) do
    case Config.data_dir() do
      dir when is_binary(dir) and byte_size(dir) > 0 ->
        Path.join(dir, "known_hosts")

      _ ->
        Path.join(private_fallback_dir(), "known_hosts")
    end
  end

  defp private_fallback_dir do
    key = {__MODULE__, :fallback_dir}

    case :persistent_term.get(key, nil) do
      dir when is_binary(dir) ->
        if File.dir?(dir), do: dir, else: create_private_fallback_dir(key)

      nil ->
        create_private_fallback_dir(key)
    end
  end

  defp create_private_fallback_dir(key) do
    base =
      case System.get_env("XDG_RUNTIME_DIR") do
        dir when is_binary(dir) and byte_size(dir) > 0 ->
          if File.dir?(dir), do: dir, else: System.tmp_dir!()

        _ ->
          System.tmp_dir!()
      end

    dir = make_exclusive_private_dir(base, "rexweb-known-hosts")
    :persistent_term.put(key, dir)
    dir
  end

  @doc false
  def make_exclusive_private_dir(base, prefix, attempts \\ 8)

  def make_exclusive_private_dir(_base, _prefix, 0) do
    raise "Failed to create exclusive private directory"
  end

  def make_exclusive_private_dir(base, prefix, attempts) do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    dir = Path.join(base, "#{prefix}-#{suffix}")

    case File.mkdir(dir) do
      :ok ->
        :ok = File.chmod(dir, 0o700)
        dir

      {:error, :eexist} ->
        make_exclusive_private_dir(base, prefix, attempts - 1)

      {:error, reason} ->
        raise "Failed to create private directory #{dir}: #{inspect(reason)}"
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
          case String.split(String.trim(line), ~r/\s+/) do
            [hosts_col, _type, _key | _] ->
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
      args = [
        "-T",
        to_string(timeout_s),
        "-p",
        to_string(port),
        "-t",
        "ed25519,ecdsa,rsa",
        "--",
        host
      ]

      case RexWeb.SSH.Command.run(keyscan_bin, args, timeout_ms, opts) do
        {:ok, output, 0} ->
          entries =
            output
            |> String.split("\n", trim: true)
            |> Enum.reject(&String.starts_with?(String.trim(&1), "#"))
            |> Enum.flat_map(&parse_scanned_line(&1, host, port))
            |> Enum.sort_by(&Map.get(@key_type_priority, &1.key_type, 99))

          case entries do
            [_ | _] -> {:ok, entries}
            [] -> {:error, :no_host_key_returned}
          end

        {:ok, output, code} ->
          reason = classify_keyscan_exit(code, output)
          Logger.warning("SSH host-key scan failed port=#{port} code=#{code} reason=#{reason}")
          {:error, reason}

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
    with {:ok, normalized_entry} <- validate_entry_line(entry_line, host, port) do
      existing = lookup_known_keys(host, port, path)
      existing_normalized = Enum.map(existing, &canonical_key_pair/1)
      target_pair = canonical_key_pair(normalized_entry)

      cond do
        target_pair in existing_normalized ->
          :ok

        existing != [] ->
          {:error, :host_key_already_pinned}

        true ->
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

          atomic_write_private(path, updated)
      end
    end
  end

  def approve_host_key(_, _), do: {:error, :invalid_host_key}

  @doc """
  Removes all stored `known_hosts` entries for `{host, port}` so an operator can
  explicitly re-verify and re-approve a rotated SSH host key. Preserves unrelated
  hosts on comma-separated multi-host lines.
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
          |> Enum.flat_map(&strip_host_from_line(&1, token))
          |> Enum.join("\n")

        atomic_write_private(path, kept)

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc false
  @spec classify_keyscan_exit(integer(), String.t()) :: atom()
  def classify_keyscan_exit(_code, output) when is_binary(output) do
    down = String.downcase(output)

    cond do
      dns_failure_output?(down) ->
        :dns_resolution_failed

      String.contains?(down, "connection timed out") ->
        :ssh_connection_timeout

      String.contains?(down, "connection refused") ->
        :connection_refused

      true ->
        :ssh_keyscan_failed
    end
  end

  defp dns_failure_output?(down) do
    String.contains?(down, "could not resolve hostname") or
      (String.contains?(down, "getaddrinfo") and
         String.contains?(down, [
           "name or service not known",
           "temporary failure in name resolution",
           "no address associated with hostname",
           "name does not resolve",
           "nodename nor servname provided",
           "try again"
         ]))
  end

  # --- Helpers ---

  defp strip_host_from_line(line, token) do
    trimmed = String.trim(line)

    if trimmed == "" or String.starts_with?(trimmed, "#") do
      [line]
    else
      case String.split(trimmed, ~r/\s+/, parts: 2) do
        [hosts_col, rest] ->
          hosts = String.split(hosts_col, ",")

          if Enum.member?(hosts, token) do
            case Enum.reject(hosts, &(&1 == token)) do
              [] -> []
              remaining -> ["#{Enum.join(remaining, ",")} #{rest}"]
            end
          else
            [line]
          end

        _ ->
          [line]
      end
    end
  end

  defp parse_scanned_line(line, host, port) do
    case String.split(String.trim(line), ~r/\s+/) do
      [_host_col, key_type, key_b64 | _] when key_type in @allowed_key_types ->
        case Base.decode64(key_b64) do
          {:ok, raw} when byte_size(raw) > 0 ->
            entry_line = "#{host_token(host, port)} #{key_type} #{key_b64}"
            digest = :crypto.hash(:sha256, raw) |> Base.encode64(padding: false)

            [
              %{
                host: host,
                port: port,
                key_type: key_type,
                fingerprint: "SHA256:#{digest}",
                entry_line: entry_line
              }
            ]

          _ ->
            []
        end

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
    case String.split(String.trim(line), ~r/\s+/) do
      [_hosts, _type, key_b64 | _] -> compute_sha256_fingerprint(key_b64)
      _ -> "SHA256:unknown"
    end
  end

  defp find_matching_key(scanned, stored_lines) do
    stored_keys =
      stored_lines
      |> Enum.map(&canonical_key_pair/1)
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    Enum.find(scanned, fn %{entry_line: line} ->
      MapSet.member?(stored_keys, canonical_key_pair(line))
    end)
  end

  defp canonical_key_pair(line) do
    case String.split(String.trim(line), ~r/\s+/) do
      [_h, type, key_b64 | _] -> {type, key_b64}
      _ -> nil
    end
  end

  defp validate_entry_line(line, host, port) when is_binary(line) do
    if String.valid?(line) and not Regex.match?(~r/[\x00-\x1F\x7F]/, line) do
      case String.split(String.trim(line), ~r/\s+/) do
        [_h, key_type, key_b64] when key_type in @allowed_key_types ->
          case Base.decode64(key_b64) do
            {:ok, raw} when byte_size(raw) > 0 ->
              {:ok, "#{host_token(host, port)} #{key_type} #{key_b64}"}

            _ ->
              {:error, :invalid_host_key}
          end

        _ ->
          {:error, :invalid_host_key}
      end
    else
      {:error, :invalid_host_key}
    end
  end

  defp atomic_write_private(path, content) do
    dir = Path.dirname(path)
    existed_dir? = File.dir?(dir)

    with :ok <- File.mkdir_p(dir),
         :ok <- maybe_chmod_new_dir(dir, existed_dir?),
         {:ok, tmp_path} <- write_exclusive_temp(dir, content),
         :ok <- File.rename(tmp_path, path) do
      :ok
    end
  end

  defp maybe_chmod_new_dir(_dir, true), do: :ok
  defp maybe_chmod_new_dir(dir, false), do: File.chmod(dir, 0o700)

  defp write_exclusive_temp(dir, content) do
    tmp =
      Path.join(
        dir,
        ".known_hosts.tmp.#{Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)}"
      )

    case File.open(tmp, [:write, :binary, :exclusive]) do
      {:ok, io} ->
        result =
          try do
            with :ok <- File.chmod(tmp, 0o600),
                 :ok <- IO.binwrite(io, content),
                 :ok <- :file.sync(io) do
              :ok
            end
          after
            _ = File.close(io)
          end

        case result do
          :ok ->
            {:ok, tmp}

          {:error, reason} ->
            _ = File.rm(tmp)
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end
end
