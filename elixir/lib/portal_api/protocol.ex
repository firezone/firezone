defmodule PortalAPI.Protocol do
  @moduledoc """
  Pushes an event in the vocabulary of the socket's protocol.

  The protocol modules speak the client and gateway protocols. A protocol built on top of them
  sets `protocol_extension` to a module that exports `encode/3`, which turns an event and its
  payload into its own. `context` carries what an encoder needs beyond the payload.
  """
  alias PortalAPI.Protocol.Socket

  @spec push(Socket.t(), String.t(), term(), term()) :: :ok
  def push(socket, event, payload, context \\ nil) do
    {event, payload} = encode(socket.assigns[:protocol_extension], event, payload, context)

    Socket.push(socket, event, payload)
  end

  defp encode(nil, event, payload, _context), do: {event, payload}

  defp encode(extension, event, payload, context) do
    if function_exported?(extension, :encode, 3) do
      extension.encode(event, payload, context)
    else
      {event, payload}
    end
  end
end
