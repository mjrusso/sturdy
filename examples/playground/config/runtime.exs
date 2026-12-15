import Config

config :sturdy_playground, SturdyPlaygroundWeb.Endpoint,
  http: [port: String.to_integer(System.get_env("PORT", "4000"))]

if config_env() == :dev do
  config :sturdy_playground, SturdyPlaygroundWeb.Endpoint,
    live_reload: [
      web_console_logger: true,
      patterns: [
        ~r"priv/static/.*\.(js|css|png|jpeg|jpg|gif|svg)$"E,
        ~r"lib/sturdy_playground_web/router\.ex$"E,
        ~r"lib/sturdy_playground_web/(controllers|live|components)/.*\.(ex|heex)$"E
      ]
    ]
end
