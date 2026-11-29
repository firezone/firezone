defmodule PortalAPI.Client.Channel do
  use PortalAPI, :channel
  alias PortalAPI.Client.Protocol

  @impl true
  def join("client", _payload, socket) do
    {:ok, socket |> assign(:protocol_version, 1) |> Protocol.start()}
  end

  @impl true
  def handle_in("create_flow", payload, socket) do
    Protocol.handle_legacy_in("request_authorization", payload, socket)
  end

  def handle_in("request_authorization" = event, payload, socket) do
    Protocol.unknown_message(event, payload, socket)
  end

  def handle_in(event, payload, socket), do: Protocol.handle_legacy_in(event, payload, socket)

  @impl true
  defdelegate handle_info(message, socket), to: Protocol

  @impl true
  defdelegate terminate(reason, socket), to: Protocol
end
