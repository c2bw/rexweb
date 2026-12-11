defmodule RexWebWeb.PageController do
  use RexWebWeb, :controller

  def home(conn, _params) do
    render(conn, :home)
  end
end
