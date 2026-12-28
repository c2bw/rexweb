defmodule RexWeb.TokenUsage.Secret do
  @moduledoc """
  A secret that doesn't show itself when it is inspected or printed, for example in
  the last message and state of a crash report.

  The value sits in a closure, so Erlang's own formatting and `inspect(x, structs: false)`
  don't show it either. `seal/3` and `open/3` convert it to and from the only form that
  may be stored: AES-256-GCM, bound to a context, which is not secret.
  """

  @enforce_keys [:reveal]
  @derive {Inspect, only: []}
  defstruct [:reveal]

  @opaque t :: %__MODULE__{reveal: (-> binary())}

  @version 1
  @nonce_bytes 12
  @tag_bytes 16
  @key_salt "rexweb token usage settings v1"

  @spec wrap(binary()) :: t()
  def wrap(value) when is_binary(value), do: %__MODULE__{reveal: fn -> value end}

  @spec reveal(t()) :: binary()
  def reveal(%__MODULE__{reveal: reveal}), do: reveal.()

  @doc "Derives the key for `seal/3` and `open/3`, or `nil` without a `secret_key_base`."
  @spec derive_key(String.t() | nil) :: t() | nil
  def derive_key(secret_key_base) when is_binary(secret_key_base) and secret_key_base != "" do
    wrap(Plug.Crypto.KeyGenerator.generate(secret_key_base, @key_salt, length: 32))
  end

  def derive_key(_), do: nil

  @doc "Encrypts a secret. Only `open/3` with the same key and context can read it."
  @spec seal(t(), t(), binary()) :: binary()
  def seal(%__MODULE__{} = secret, %__MODULE__{} = key, context) when is_binary(context) do
    nonce = :crypto.strong_rand_bytes(@nonce_bytes)
    {encrypted, tag} = aead(key, nonce, reveal(secret), context, @tag_bytes, true)

    <<@version, nonce::binary, tag::binary, encrypted::binary>>
  end

  @spec open(term(), t() | nil, binary()) :: {:ok, t()} | :error
  def open(
        <<@version, nonce::binary-size(@nonce_bytes), tag::binary-size(@tag_bytes),
          encrypted::binary>>,
        %__MODULE__{} = key,
        context
      ) do
    case aead(key, nonce, encrypted, context, tag, false) do
      value when is_binary(value) -> {:ok, wrap(value)}
      :error -> :error
    end
  end

  def open(_sealed, _key, _context), do: :error

  # The stack trace of an error would hold the arguments: the token and the key.
  defp aead(key, nonce, input, context, tag, encrypt?) do
    :crypto.crypto_one_time_aead(
      :aes_256_gcm,
      reveal(key),
      nonce,
      input,
      context,
      tag,
      encrypt?
    )
  rescue
    error -> reraise error, Plug.Crypto.prune_args_from_stacktrace(__STACKTRACE__)
  end
end
