# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

config :rex_web,
  generators: [timestamp_type: :utc_datetime],
  activity_poll_enabled: true,
  token_usage_poll_enabled: true

# Configures the endpoint
config :rex_web, RexWebWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: RexWebWeb.ErrorHTML, json: RexWebWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: RexWeb.PubSub,
  live_view: [signing_salt: "hNRJmW4L"]

# Configure esbuild (the version is required)
config :esbuild,
  version: "0.25.4",
  rex_web: [
    args:
      ~w(js/app.js --inject:js/terminal/frame.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --alias:@=.),
    cd: Path.expand("../assets", __DIR__),
    env: %{
      "NODE_PATH" => [
        Path.expand("../deps", __DIR__),
        Path.expand("../assets/node_modules", __DIR__),
        Mix.Project.build_path()
      ]
    }
  ]

# Configure tailwind (the version is required)
config :tailwind,
  version: "4.1.7",
  rex_web: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: Path.expand("..", __DIR__)
  ]

# Configures Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

# Use Jason for JSON parsing in Phoenix
config :phoenix,
  json_library: Jason,
  filter_parameters: [
    "password",
    "token",
    # LiveView gets a form as one encoded string. A crash report shows it as the last message,
    # and there `host[token_flow_token]=...` looks like this.
    "token%5D",
    "script_prompt",
    "script_messages",
    "cli_flags"
  ]

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
