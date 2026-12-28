defmodule RexWeb.TokenUsage.SettingsStore do
  @moduledoc """
  The rules for changing, saving and loading the usage settings of hosts.

  `RexWeb.HostRegistry` holds the settings and opens the transactions. Tokens are written
  only encrypted, and settings from the hosts config file are never written.

  An encrypted token can only be read with the host id and the URL it was saved with, so
  that a URL changed in the database never gets the token.
  """

  alias RexWeb.Store
  alias RexWeb.TokenUsage.{Secret, Settings}

  @type by_host :: %{String.t() => Settings.t()}
  @type change :: :keep | :delete | {:put, Settings.t()}

  @doc """
  Compares checked input with a host's settings from the config file and its saved ones,
  and says what to write. Without input (`nil`) everything stays.
  """
  @spec change(
          String.t(),
          Settings.t() | nil,
          Settings.t() | nil,
          {:ok, Settings.change()} | {:error, atom()} | nil
        ) :: {:ok, change()} | {:error, atom()}
  def change(_host_id, _file, _saved, nil), do: {:ok, :keep}
  def change(_host_id, %Settings{}, _saved, _input), do: {:error, :token_usage_from_file}
  def change(_host_id, nil, _saved, {:error, reason}), do: {:error, reason}
  def change(_host_id, nil, _saved, {:ok, :remove}), do: {:ok, :delete}

  def change(_host_id, nil, saved, {:ok, %{url: url, token: nil}}) do
    case saved do
      %Settings{url: ^url, token: %Secret{}} -> {:ok, :keep}
      _ -> {:error, :token_required}
    end
  end

  def change(host_id, nil, _saved, {:ok, %{url: url, token: token}}),
    do: {:ok, {:put, %Settings{host_id: host_id, url: url, token: token, source: :saved}}}

  @spec write(Store.conn(), Secret.t() | nil, String.t(), change()) :: :ok | {:error, term()}
  def write(_store, _key, _host_id, :keep), do: :ok
  def write(store, _key, host_id, :delete), do: Store.delete_token_usage(store, host_id)
  def write(_store, nil, _host_id, {:put, _}), do: {:error, :secret_key_base_missing}

  def write(store, key, host_id, {:put, settings}) do
    sealed = Secret.seal(settings.token, key, context(host_id, settings.url))
    Store.put_token_usage(store, host_id, settings.url, sealed)
  end

  @spec load(Store.conn() | nil, Secret.t() | nil) :: {:ok, by_host()} | {:error, term()}
  def load(nil, _key), do: {:ok, %{}}

  def load(store, key) do
    with {:ok, rows} <- Store.list_token_usage(store) do
      {:ok,
       Map.new(rows, fn {host_id, url, sealed} ->
         token =
           case Secret.open(sealed, key, context(host_id, url)) do
             {:ok, token} -> token
             :error -> nil
           end

         {host_id, %Settings{host_id: host_id, url: url, token: token, source: :saved}}
       end)}
    end
  end

  # With its length, so that no other id and URL give the same.
  defp context(host_id, url), do: <<byte_size(host_id)::32, host_id::binary, url::binary>>

  @doc """
  Reads the usage settings in the config file. `profiles` are the checked entries of
  `hosts`, in the same order.
  """
  @spec read_config([map()], [RexWeb.HostProfile.t()]) ::
          {:ok, by_host()} | {:error, {:invalid_token_usage, String.t(), atom()}}
  def read_config(hosts, profiles) do
    hosts
    |> Enum.zip(profiles)
    |> Enum.reduce_while({:ok, %{}}, fn {attrs, %{id: id}}, {:ok, acc} ->
      case Settings.from_config(id, attrs) do
        {:ok, nil} -> {:cont, {:ok, acc}}
        {:ok, settings} -> {:cont, {:ok, Map.put(acc, id, settings)}}
        {:error, reason} -> {:halt, {:error, {:invalid_token_usage, id, reason}}}
      end
    end)
  end
end
