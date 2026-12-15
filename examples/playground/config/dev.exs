import Config

config :sturdy_playground, SturdyPlaygroundWeb.Endpoint,
  # The app compiles and runs any code typed into it. Keep it on loopback.
  http: [ip: {127, 0, 0, 1}],
  check_origin: false,
  code_reloader: true,
  debug_errors: true,
  secret_key_base: "/84CZu+bfuriWhjwlOGztRvZC4etJKO1q/73F3ylxIx1Fsqjc0tY5vFjGPAlZaDO",
  watchers: [
    esbuild: {Esbuild, :install_and_run, [:sturdy_playground, ~w(--sourcemap=inline --watch)]},
    tailwind: {Tailwind, :install_and_run, [:sturdy_playground, ~w(--watch)]}
  ]

config :logger, :default_formatter, format: "[$level] $message\n"

config :phoenix, :stacktrace_depth, 20

config :phoenix, :plug_init_mode, :runtime

config :phoenix_live_view,
  debug_heex_annotations: true,
  debug_attributes: true,
  enable_expensive_runtime_checks: true
