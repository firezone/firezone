defmodule PortalAPI.Client.V3.Channel do
  @moduledoc """
  The v3 client control protocol: v2 plus device names. Clients on this channel
  resolve `<slug>.firezone.network` with `resolve_device_domain`, list the device
  pools in `firezone.network` and the devices in them with `browse_device_domain`,
  ask for access to a resolved device with `request_device_access`, and receive
  dynamic device pools in their resource list.
  """
  use PortalAPI, :channel
  alias PortalAPI.Client.Protocol

  @impl true
  def join("client", _payload, socket) do
    {:ok, socket |> assign(:protocol_version, 3) |> Protocol.start()}
  end

  @impl true
  defdelegate handle_in(event, payload, socket), to: Protocol, as: :handle_legacy_in

  @impl true
  defdelegate handle_info(message, socket), to: Protocol

  @impl true
  defdelegate terminate(reason, socket), to: Protocol
end
