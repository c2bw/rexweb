defmodule RexWebWeb.ConnCase do
  @moduledoc """
  This module defines the test case to be used by
  tests that require setting up a connection.

  Such tests rely on `Phoenix.ConnTest` and also
  import other functionality to make it easier
  to build common data structures and query the data layer.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. If you are using
  PostgreSQL, you can even run database tests asynchronously
  by setting `use RexWebWeb.ConnCase, async: true`, although
  this option is not recommended for other databases.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      # The default endpoint for testing
      @endpoint RexWebWeb.Endpoint

      use RexWebWeb, :verified_routes

      # Import conveniences for testing with connections
      import Plug.Conn
      import Phoenix.ConnTest
      import RexWebWeb.ConnCase
    end
  end

  setup _tags do
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end

  @doc """
  Makes the token usage service send now what it holds back.

  It sends at most one snapshot per second. So the change of a host, also one that an earlier
  test removed, can arrive up to a second later and replace a snapshot that a test has made up.
  Call this before such a snapshot is sent.
  """
  def flush_token_usage do
    service = RexWeb.TokenUsage.Service

    :sys.replace_state(service, fn state ->
      %{state | published_at: state.published_at - state.config.broadcast_ms}
    end)

    send(service, :tick)
    %{snapshot: %{hosts: hosts}, published: %{hosts: hosts}} = :sys.get_state(service)
    :ok
  end
end
