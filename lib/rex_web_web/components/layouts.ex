defmodule RexWebWeb.Layouts do
  @moduledoc """
  Root HTML layout for RexWeb.
  """
  use RexWebWeb, :html

  embed_templates "layouts/*"
end
