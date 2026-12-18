defmodule PortalAPI.Gateway.Channel do
  use PortalAPI, :channel
  alias PortalAPI.Gateway.Protocol

  @impl true
  def join("gateway", _payload, socket) do
    :ok = PortalAPI.Sockets.Connection.register(socket.handler)

    {:ok,
     socket
     |> assign(:protocol_version, PortalAPI.Sockets.protocol_version(__MODULE__))
     |> Protocol.start()}
  end

  @impl true
  def handle_in("flow_authorized", payload, socket) do
    Protocol.handle_in("authorization_created", payload, socket)
  end

  def handle_in("authorization_created" = event, payload, socket) do
    Protocol.unknown_message(event, payload, socket)
  end

  def handle_in(event, payload, socket), do: Protocol.handle_legacy_in(event, payload, socket)

  @impl true
  defdelegate handle_info(message, socket), to: Protocol

  @impl true
  defdelegate terminate(reason, socket), to: Protocol
end
