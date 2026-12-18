defmodule PortalAPI.Gateway.V3.Channel do
  @moduledoc """
  The v3 gateway control protocol: v2 plus metrics export. Gateways on this
  channel receive `metrics_config` pushes after joining, when their token is
  refreshed, and when a metrics rule matching them changes.
  """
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
