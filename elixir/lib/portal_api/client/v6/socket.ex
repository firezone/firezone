defmodule PortalAPI.Client.V6.Socket do
  @moduledoc """
  The `/client/v6` socket: client protocol 5 over a plain WebSocket, in which the Client
  derives each connection's preshared key itself. See `PortalAPI.Sockets.Connection` for the
  framing.
  """
  @behaviour Phoenix.Socket.Transport

  alias PortalAPI.Sockets.Connection

  @impl true
  def child_spec(_opts), do: :ignore

  @impl true
  def connect(transport_info) do
    Connection.connect(transport_info,
      handler: __MODULE__,
      authenticate: PortalAPI.Client.Socket,
      protocol: PortalAPI.Client.Protocol,
      assigns: fn _connect_info -> {:ok, %{protocol_version: 5}} end
    )
  end

  @impl true
  defdelegate init(state), to: Connection

  @impl true
  defdelegate handle_in(message, state), to: Connection

  @impl true
  defdelegate handle_info(message, state), to: Connection

  @impl true
  defdelegate terminate(reason, state), to: Connection

  @doc false
  def connections, do: Connection.connections(__MODULE__)
end
