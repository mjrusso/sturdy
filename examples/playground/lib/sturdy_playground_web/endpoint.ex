defmodule SturdyPlaygroundWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :sturdy_playground

  @session_options [
    store: :cookie,
    key: "_sturdy_playground_key",
    signing_salt: "YaQAUZBU",
    same_site: "Lax"
  ]

  socket "/live", Phoenix.LiveView.Socket,
    websocket: [connect_info: [session: @session_options]],
    longpoll: [connect_info: [session: @session_options]]

  plug Plug.Static,
    at: "/",
    from: :sturdy_playground,
    gzip: not code_reloading?,
    only: SturdyPlaygroundWeb.static_paths(),
    raise_on_missing_only: code_reloading?

  if code_reloading? do
    socket "/phoenix/live_reload/socket", Phoenix.LiveReloader.Socket
    plug Phoenix.LiveReloader
    plug Phoenix.CodeReloader
  end

  plug Plug.RequestId

  plug Plug.Parsers,
    parsers: [:urlencoded, :multipart],
    pass: ["*/*"]

  plug Plug.MethodOverride
  plug Plug.Head
  plug Plug.Session, @session_options
  plug SturdyPlaygroundWeb.Router
end
