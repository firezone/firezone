defmodule PortalAPI.Gateway.V2.Channel do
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
  defdelegate handle_in(event, payload, socket), to: Protocol, as: :handle_legacy_in

  @impl true
  defdelegate handle_info(message, socket), to: Protocol

  @impl true
  defdelegate terminate(reason, socket), to: Protocol
end
