defmodule PortalAPI.Relay.Channel do
  use PortalAPI, :channel
  alias PortalAPI.Relay.Protocol

  @impl true
  def join("relay", %{"stamp_secret" => stamp_secret} = payload, socket)
      when is_binary(stamp_secret) and byte_size(stamp_secret) in 1..256 do
    socket =
      socket
      |> assign(
        stamp_secret: stamp_secret,
        turn_account_validation: payload["turn_account_validation"] == true
      )
      |> Protocol.start()

    :ok = PortalAPI.Sockets.Connection.register(socket.handler)
    {:ok, socket}
  end

  def join("relay", _payload, _socket) do
    {:error, %{reason: :invalid_stamp_secret}}
  end

  @impl true
  defdelegate handle_in(event, payload, socket), to: Protocol

  @impl true
  defdelegate handle_info(message, socket), to: Protocol

  @impl true
  defdelegate terminate(reason, socket), to: Protocol
end
