defmodule RexWeb.Actions.Action do
  @moduledoc """
  Typed descriptor for an allowlisted RexWeb application action.
  """

  @type group :: :session | :tab | :pane | :workspace | :appearance

  @enforce_keys [:id, :group, :title, :description]
  defstruct [
    :id,
    :group,
    :title,
    :description,
    shortcut: nil,
    permission: :authenticated,
    destructive: false,
    confirm_message: nil,
    input_prompt: nil,
    availability: nil,
    validate_args: nil
  ]

  @type t :: %__MODULE__{
          id: String.t(),
          group: group(),
          title: String.t(),
          description: String.t(),
          shortcut: String.t() | nil,
          permission: :authenticated,
          destructive: boolean(),
          confirm_message: String.t() | nil,
          input_prompt: map() | nil,
          availability:
            (RexWeb.Actions.Context.t() -> :available | {:unavailable, String.t()}) | nil,
          validate_args:
            (map(), RexWeb.Actions.Context.t() -> {:ok, map()} | {:error, term()}) | nil
        }
end
