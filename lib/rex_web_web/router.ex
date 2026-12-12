defmodule RexWebWeb.Router do
  use RexWebWeb, :router

  import RexWebWeb.Plugs.Security

  pipeline :browser do
    plug :validate_host
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {RexWebWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_security_headers
  end

  pipeline :health do
    plug :validate_host
    plug :accepts, ["json", "html"]
    plug :put_security_headers
  end

  pipeline :authenticated do
    plug :require_authenticated_session
  end

  pipeline :terminal_ws do
    plug :fetch_session
  end

  scope "/", RexWebWeb do
    pipe_through :health

    get "/healthz", HealthController, :show
    get "/readyz", HealthController, :ready
  end

  scope "/", RexWebWeb do
    pipe_through :browser

    get "/login", SessionController, :new
    post "/login", SessionController, :create
    post "/logout", SessionController, :delete
  end

  scope "/", RexWebWeb do
    pipe_through [:browser, :authenticated]

    get "/downloads/:token", DownloadController, :show

    live_session :authenticated,
      on_mount: [{RexWebWeb.Plugs.Security, :require_authenticated}] do
      live "/", WorkspaceLive, :index
      live "/hosts/:host_id/sessions/:session_id", WorkspaceLive, :session
      live "/hosts/:host_id/sessions/:session_id/windows/:window_id", WorkspaceLive, :window

      live "/hosts/:host_id/sessions/:session_id/windows/:window_id/panes/:block_id",
           WorkspaceLive,
           :pane
    end
  end

  scope "/" do
    pipe_through :terminal_ws

    get "/ws/terminal", RexWebWeb.Plugs.TerminalWsPlug, []
  end
end
