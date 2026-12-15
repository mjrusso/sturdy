import Config

config :sturdy_playground, SturdyPlaygroundWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "Rui6fm+EjkWMmdB+/1HO5CzuWQtQzDv0uykgBdF3DGV1dJpyuvMq98E4abVPwBjj",
  server: false

config :logger, level: :warning

config :phoenix, :plug_init_mode, :runtime

config :phoenix_live_view,
  enable_expensive_runtime_checks: true

config :phoenix,
  sort_verified_routes_query_params: true

config :sturdy_playground, call_delay_scale: 0
