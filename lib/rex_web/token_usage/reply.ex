defmodule RexWeb.TokenUsage.Reply do
  @moduledoc """
  Checks for what both replies of token_flow have in common.

  Names of harnesses and reasons are kept as strings, because the reply decides what they
  are. They are limited to characters that are harmless to show.
  """

  @max_harnesses 16
  @harness_pattern ~r/\A[a-z0-9_-]{1,32}\z/
  @reason_pattern ~r/\A[a-z0-9_]{1,64}\z/

  # The years 0 to 9999, which `DateTime.from_unix!/1` takes.
  @min_time -62_167_219_200
  @max_time 253_402_300_799

  @type by_harness(value) :: %{String.t() => value}
  @type state :: :ok | :not_found | {:failing, reason :: String.t()}

  @spec integer_in?(term(), integer(), integer()) :: boolean()
  def integer_in?(value, min, max), do: is_integer(value) and value >= min and value <= max

  @doc "Whether this is a time in Unix seconds."
  @spec time?(term()) :: boolean()
  def time?(value), do: integer_in?(value, @min_time, @max_time)

  @doc "Checks a map with a value for each harness, using `cast` for the values."
  @spec by_harness(term(), (term() -> {:ok, value} | :error)) :: {:ok, by_harness(value)} | :error
        when value: term()
  def by_harness(map, cast) when is_map(map) and map_size(map) <= @max_harnesses do
    Enum.reduce_while(map, {:ok, %{}}, fn {harness, value}, {:ok, acc} ->
      with true <- Regex.match?(@harness_pattern, harness), {:ok, value} <- cast.(value) do
        {:cont, {:ok, Map.put(acc, harness, value)}}
      else
        _ -> {:halt, :error}
      end
    end)
  end

  def by_harness(_map, _cast), do: :error

  @doc "Checks how the readers and the store are doing, and whether an import is going on."
  @spec status(map()) ::
          {:ok, %{readers: by_harness(state()), store: state(), importing?: boolean()}} | :error
  def status(%{"readers" => readers, "store" => store, "importing" => importing})
      when is_boolean(importing) do
    with {:ok, readers} <- by_harness(readers, &state/1), {:ok, store} <- state(store) do
      {:ok, %{readers: readers, store: store, importing?: importing}}
    end
  end

  def status(_), do: :error

  defp state(%{"state" => "ok"}), do: {:ok, :ok}
  defp state(%{"state" => "not_found"}), do: {:ok, :not_found}

  defp state(%{"state" => "failing", "reason" => reason}) when is_binary(reason),
    do: if(Regex.match?(@reason_pattern, reason), do: {:ok, {:failing, reason}}, else: :error)

  defp state(_), do: :error
end
