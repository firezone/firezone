defmodule PortalAPI.Client.Channel do
  use PortalAPI, :channel
  alias PortalAPI.Client.Protocol

  @impl true
  def join("client", _payload, socket) do
    {:ok,
     socket
     |> assign(:protocol_version, PortalAPI.Sockets.protocol_version(__MODULE__))
     |> Protocol.start()}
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
  def handle_info({tag, %{type: :gateway, id: gateway_id}, candidates}, socket)
      when tag in [:ice_candidates, :invalidate_ice_candidates] do
    if tag == :ice_candidates, do: Protocol.report_candidate_ips(socket, candidates)
    push(socket, Atom.to_string(tag), %{gateway_id: gateway_id, candidates: candidates})
    {:noreply, socket}
  end

  def handle_info(message, socket), do: Protocol.handle_info(message, socket)

  @impl true
  defdelegate terminate(reason, socket), to: Protocol
end
