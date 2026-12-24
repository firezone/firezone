defmodule PortalAPI.Endpoint do
  use Phoenix.Endpoint, otp_app: :portal

  @serializer [
    {PortalAPI.Sockets.Serializer, "~> 1.0.0"},
    {Phoenix.Socket.V2.JSONSerializer, "~> 2.0.0"}
  ]

  # Health checks - early in pipeline for fast responses
  plug Portal.Health

  if Application.compile_env(:portal, :sql_sandbox) do
    plug Phoenix.Ecto.SQL.Sandbox
  end

  plug Plug.MethodOverride
  plug :put_hsts_header
  plug Plug.Head

  plug Plug.Static,
    at: "/.well-known",
    from: {:portal, "priv/static/.well-known"},
    only: ["openai-apps-challenge"],
    content_types: %{"openai-apps-challenge" => "text/plain"}

  if code_reloading? do
    plug Phoenix.CodeReloader
  end

  plug Plug.RequestId
  plug PortalAPI.Plugs.PutDynamicRepo
  # TODO: Rework LoggerJSON to use Telemetry and integrate it
  # https://hexdocs.pm/phoenix/Phoenix.Logger.html
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint], log: {__MODULE__, :log_level, []}

  # Shorter than the 30s read deadline of connlib, so a connection that died without a close is
  # gone before its device reconnects.
  @plain_socket_timeout :timer.seconds(27)

  socket "/gateway", PortalAPI.Gateway.Socket,
    websocket: [
      check_origin: :conn,
      serializer: @serializer,
      connect_info: [:trace_context_headers, :user_agent, :peer_data, :x_headers],
      error_handler: {PortalAPI.Sockets, :handle_error, []},
      timeout: :timer.seconds(37)
    ],
    longpoll: false,
    drainer: false

  socket "/gateway/v2", PortalAPI.Gateway.V2.Socket,
    websocket: [
      check_origin: :conn,
      serializer: @serializer,
      connect_info: [:trace_context_headers, :user_agent, :peer_data, :x_headers],
      error_handler: {PortalAPI.Sockets, :handle_error, []},
      timeout: :timer.seconds(37)
    ],
    longpoll: false,
    drainer: false

  socket "/gateway/v3", PortalAPI.Gateway.V3.Socket,
    websocket: [
      check_origin: :conn,
      serializer: @serializer,
      connect_info: [:trace_context_headers, :user_agent, :peer_data, :x_headers],
      error_handler: {PortalAPI.Sockets, :handle_error, []},
      timeout: :timer.seconds(37)
    ],
    longpoll: false,
    drainer: false

  socket "/gateway/v4", PortalAPI.Gateway.V4.Socket,
    websocket: [
      check_origin: :conn,
      connect_info: [:trace_context_headers, :user_agent, :peer_data, :x_headers],
      error_handler: {PortalAPI.Sockets, :handle_error, []},
      timeout: @plain_socket_timeout
    ],
    longpoll: false

  socket "/gateway/v5", PortalAPI.Gateway.V5.Socket,
    websocket: [
      check_origin: :conn,
      connect_info: [:trace_context_headers, :user_agent, :peer_data, :x_headers],
      error_handler: {PortalAPI.Sockets, :handle_error, []},
      timeout: @plain_socket_timeout
    ],
    longpoll: false

  # Client sockets take `:uri` so device trust can tell a connect on the
  # mutual-TLS origin from one on the plain API origin.
  socket "/client", PortalAPI.Client.Socket,
    websocket: [
      check_origin: :conn,
      serializer: @serializer,
      connect_info: [:trace_context_headers, :user_agent, :peer_data, :x_headers, :uri],
      error_handler: {PortalAPI.Sockets, :handle_error, []},
      timeout: :timer.seconds(37)
    ],
    longpoll: false,
    drainer: false

  socket "/client/v2", PortalAPI.Client.V2.Socket,
    websocket: [
      check_origin: :conn,
      serializer: @serializer,
      connect_info: [:trace_context_headers, :user_agent, :peer_data, :x_headers, :uri],
      error_handler: {PortalAPI.Sockets, :handle_error, []},
      timeout: :timer.seconds(37)
    ],
    longpoll: false,
    drainer: false

  socket "/client/v3", PortalAPI.Client.V3.Socket,
    websocket: [
      check_origin: :conn,
      serializer: @serializer,
      connect_info: [:trace_context_headers, :user_agent, :peer_data, :x_headers, :uri],
      error_handler: {PortalAPI.Sockets, :handle_error, []},
      timeout: :timer.seconds(37)
    ],
    longpoll: false,
    drainer: false

  socket "/client/v4", PortalAPI.Client.V4.Socket,
    websocket: [
      check_origin: :conn,
      serializer: @serializer,
      connect_info: [:trace_context_headers, :user_agent, :peer_data, :x_headers, :uri],
      error_handler: {PortalAPI.Sockets, :handle_error, []},
      timeout: :timer.seconds(37)
    ],
    longpoll: false,
    drainer: false

  socket "/client/v5", PortalAPI.Client.V5.Socket,
    websocket: [
      check_origin: :conn,
      connect_info: [:trace_context_headers, :user_agent, :peer_data, :x_headers, :uri],
      error_handler: {PortalAPI.Sockets, :handle_error, []},
      timeout: @plain_socket_timeout
    ],
    longpoll: false

  socket "/client/v6", PortalAPI.Client.V6.Socket,
    websocket: [
      check_origin: :conn,
      connect_info: [:trace_context_headers, :user_agent, :peer_data, :x_headers, :uri],
      error_handler: {PortalAPI.Sockets, :handle_error, []},
      timeout: @plain_socket_timeout
    ],
    longpoll: false

  socket "/device/v7", PortalAPI.Device.V7.Socket,
    websocket: [
      check_origin: :conn,
      serializer: @serializer,
      connect_info: [:trace_context_headers, :user_agent, :peer_data, :x_headers, :uri],
      error_handler: {PortalAPI.Sockets, :handle_error, []},
      timeout: :timer.seconds(37)
    ],
    longpoll: false,
    drainer: false

  socket "/relay", PortalAPI.Relay.Socket,
    websocket: [
      check_origin: :conn,
      serializer: @serializer,
      connect_info: [:trace_context_headers, :user_agent, :peer_data, :x_headers],
      error_handler: {PortalAPI.Sockets, :handle_error, []},
      timeout: :timer.seconds(41)
    ],
    longpoll: false,
    drainer: false

  socket "/relay/v2", PortalAPI.Relay.V2.Socket,
    websocket: [
      check_origin: :conn,
      connect_info: [:trace_context_headers, :user_agent, :peer_data, :x_headers],
      error_handler: {PortalAPI.Sockets, :handle_error, []},
      timeout: @plain_socket_timeout
    ],
    longpoll: false

  plug :fetch_user_agent

  plug PortalAPI.Plugs.RescueRouterErrors

  plug Sentry.PlugContext

  def fetch_user_agent(%Plug.Conn{} = conn, _opts) do
    case Plug.Conn.get_req_header(conn, "user-agent") do
      [user_agent | _] -> Plug.Conn.assign(conn, :user_agent, user_agent)
      _ -> conn
    end
  end

  # Flow-log uploads are high-volume; telemetry already counts them.
  @doc false
  def log_level(%Plug.Conn{path_info: ["ingestion" | _]}), do: :debug
  def log_level(%Plug.Conn{}), do: :info

  def put_hsts_header(conn, _opts) do
    scheme =
      config(:url, [])
      |> Keyword.get(:scheme)

    if scheme == "https" do
      put_resp_header(
        conn,
        "strict-transport-security",
        "max-age=63072000; includeSubDomains; preload"
      )
    else
      conn
    end
  end
end
