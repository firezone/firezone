defmodule PortalAPI.Protocol.Socket do
  @moduledoc """
  The state of a device connection, and the ways to change it.

  The plain WebSocket paths keep the state in this struct. The Phoenix channels of the older
  paths keep it in a `Phoenix.Socket`. The protocol modules work with either one.
  """

  defstruct assigns: %{}

  @type t :: %__MODULE__{assigns: map()} | Phoenix.Socket.t()

  @spec assign(t(), Keyword.t() | map()) :: t()
  def assign(socket, attrs) do
    %{socket | assigns: Enum.into(attrs, socket.assigns)}
  end

  @spec assign(t(), atom(), term()) :: t()
  def assign(socket, key, value) do
    %{socket | assigns: Map.put(socket.assigns, key, value)}
  end

  @doc """
  Sends an event to the device. On a plain connection, the connection process holds the
  WebSocket, so it sends the frame when it reads the message.
  """
  @spec push(t(), String.t(), map()) :: :ok
  def push(%__MODULE__{}, event, payload) do
    send(self(), {:socket_push, event, payload})
    :ok
  end

  def push(%Phoenix.Socket{} = socket, event, payload) do
    Phoenix.Channel.push(socket, event, payload)
  end

  @doc """
  Tells the device why its session ends, before the protocol stops. A Phoenix channel pushes
  `disconnect` with the reason. A plain connection closes with a code for the reason.
  """
  @spec disconnect(t(), String.t()) :: :ok
  def disconnect(%__MODULE__{}, reason) do
    send(self(), {:socket_close, reason})
    :ok
  end

  def disconnect(%Phoenix.Socket{} = socket, reason) do
    Phoenix.Channel.push(socket, "disconnect", %{reason: reason})
  end

  @doc """
  Closes the WebSocket of a Phoenix channel, as stopping the channel alone leaves it open. A
  plain connection closes when the protocol stops it.
  """
  @spec close(t()) :: :ok
  def close(%__MODULE__{}), do: :ok

  def close(%Phoenix.Socket{transport_pid: transport_pid}) do
    send(transport_pid, :socket_drain)
    :ok
  end
end
