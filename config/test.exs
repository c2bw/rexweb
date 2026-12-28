import Config

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :rex_web, RexWebWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  check_origin: ["http://127.0.0.1:4002", "http://localhost:4002"],
  secret_key_base: "K12Vshjg2CdgFOdrLSPTj53S7mEgq4TASvQbh5cIhHgNkHlLMIx2PsmODWwNpEuE",
  server: false

config :rex_web,
  static_gzip: false,
  activity_poll_enabled: false,
  token_usage_poll_enabled: false,
  readiness_cache_ttl_ms: 0,
  rex_backend: RexWeb.RexBackend.Fake,
  allowed_origins: ["http://127.0.0.1:4002", "http://localhost:4002"],
  allowed_hosts: ["127.0.0.1", "localhost"],
  operator_username: "operator",
  operator_password_hash: nil

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true
