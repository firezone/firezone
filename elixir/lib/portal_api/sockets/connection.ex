defmodule PortalAPI.Sockets.Connection do
  @moduledoc """
  A device connection over a plain WebSocket.

  Every frame is a JSON text frame `{"event": name, "payload": object}`, in both directions.
  There is no topic, no join, no reply and no heartbeat message:

    * The upgrade request authenticates the device, as on the older paths. A refused
      connection gets the same HTTP problem details.
    * The portal sends `init` once the device is connected.
    * The portal sends a WebSocket ping every 10 seconds, which keeps NAT mappings open and lets
      the device notice a dead connection when nothing arrives for a while. The device's pongs
      keep the connection inside the portal's idle timeout.
    * The portal closes with 1000 when it ends the session, 1012 when the node drains, 1003 on
      a binary frame and 1007 on a frame that is not a message. When the device must not
      reconnect with the same credential, it closes with a code in the 4000 range and the
      reason: 4001 `token_expired`, 4002 `certificate_revoked` and 4003 `replaced`.

  The connection process runs the protocol module itself, so the device's state, presence and
  `Portal.PG` groups belong to the one process that holds the WebSocket.
  """

  alias Phoenix.Socket.Broadcast
  alias PortalAPI.Protocol.Socket

  @registry __MODULE__.Registry

  @ping_interval :timer.seconds(10)

  @close_codes %{"token_expired" => 4001, "certificate_revoked" => 4002, "replaced" => 4003}

  @doc "Starts the registry that lists the open connections of each socket module."
  def registry_child_spec do
    Registry.child_spec(keys: :duplicate, name: @registry)
  end

  @doc "The processes of the open connections of `handler`."
  @spec connections(module()) :: [pid()]
  def connections(handler) do
    for {pid, _value} <- Registry.lookup(@registry, handler), do: pid
  end

  @doc "The number of open connections of `handler`, by whether the device presented a client certificate."
  @spec counts_by_mtls(module()) :: %{boolean() => non_neg_integer()}
  def counts_by_mtls(handler) do
    for {_pid, %{mtls: mtls?}} <- Registry.lookup(@registry, handler),
        reduce: %{true => 0, false => 0} do
      counts -> Map.update!(counts, mtls?, &(&1 + 1))
    end
  end

  @doc """
  Authenticates the upgrade request. The options are:

    * `:handler` - the socket module of the path.
    * `:authenticate` - the socket module of the older path, whose `connect/3` checks the
      request and gives the device's assigns, and whose `id/1` names the device's
      `"disconnect"` topic.
    * `:protocol` - the protocol module that handles the connection.
    * `:assigns` - optional, a function of the connect info that gives more assigns, or an error.

  The connection's `protocol_version` assign is the version of the `:handler` module, see
  `PortalAPI.Sockets.protocol_version/1`.
  """
  def connect(%{endpoint: endpoint, params: params, connect_info: connect_info}, opts) do
    authenticate = Keyword.fetch!(opts, :authenticate)
    handler = Keyword.fetch!(opts, :handler)
    more_assigns = Keyword.get(opts, :assigns, fn _connect_info -> {:ok, %{}} end)
    socket = %Phoenix.Socket{endpoint: endpoint, handler: authenticate, transport: :websocket}

    with {:ok, socket} <- authenticate.connect(params, socket, connect_info),
         {:ok, assigns} <- more_assigns.(connect_info) do
      {:ok,
       %{
         handler: handler,
         protocol: Keyword.fetch!(opts, :protocol),
         id: authenticate.id(socket),
         socket: %Socket{
           assigns:
             socket.assigns
             |> Map.merge(assigns)
             |> Map.put(:protocol_version, PortalAPI.Sockets.protocol_version(handler))
         },
         stop_reason: nil
       }}
    end
  end

  def init(state) do
    {:ok, _owner} = Registry.register(@registry, state.handler, %{mtls: mtls?(state.socket)})
    :ok = Portal.PubSub.subscribe(state.id)
    schedule_ping()
    {:ok, %{state | socket: state.protocol.start(state.socket)}}
  end

  def handle_in({text, opcode: :text}, state) do
    case decode(text) do
      {:ok, event, payload} ->
        state.protocol.handle_in(event, payload, state.socket) |> handle_result(state)

      :error ->
        {:stop, :normal, 1007, state}
    end
  end

  def handle_in({_data, opcode: :binary}, state) do
    {:stop, :normal, 1003, state}
  end

  def handle_info({:socket_push, event, payload}, state) do
    {:push, encode(event, payload), state}
  end

  def handle_info(:socket_ping, state) do
    schedule_ping()
    {:push, {:ping, ""}, state}
  end

  def handle_info({:socket_close, reason}, state) do
    {:stop, :normal, close(reason), state}
  end

  def handle_info(:drain, state) do
    {:stop, {:shutdown, :restart}, %{state | stop_reason: {:shutdown, :draining}}}
  end

  def handle_info(%Broadcast{event: "disconnect", topic: topic}, %{id: topic} = state) do
    {:stop, :normal, 1000, %{state | stop_reason: {:shutdown, :disconnected}}}
  end

  def handle_info(message, state) do
    state.protocol.handle_info(message, state.socket) |> handle_result(state)
  end

  def terminate(reason, state) do
    state.protocol.terminate(state.stop_reason || reason, state.socket)
  end

  defp mtls?(%Socket{assigns: assigns}), do: Map.get(assigns, :attestation) != nil

  # The plain protocol has no replies, so a reply is dropped.
  defp handle_result({:noreply, socket}, state), do: {:ok, %{state | socket: socket}}
  defp handle_result({:reply, _reply, socket}, state), do: {:ok, %{state | socket: socket}}

  # The protocol stops only to end the session. Pushes and the reason for the close, sent right
  # before the stop, are still in the mailbox.
  defp handle_result({:stop, reason, socket}, state) do
    state = %{state | socket: socket, stop_reason: reason}
    {pushes, close} = pending_frames([], 1000)
    {:stop, :normal, close, pushes, state}
  end

  defp pending_frames(pushes, close) do
    receive do
      {:socket_push, event, payload} -> pending_frames([encode(event, payload) | pushes], close)
      {:socket_close, reason} -> pending_frames(pushes, close(reason))
    after
      0 -> {Enum.reverse(pushes), close}
    end
  end

  defp close(reason), do: {Map.fetch!(@close_codes, reason), reason}

  defp schedule_ping, do: Process.send_after(self(), :socket_ping, @ping_interval)

  defp encode(event, payload) do
    {:text, Phoenix.json_library().encode_to_iodata!(%{event: event, payload: payload})}
  end

  defp decode(text) do
    case Phoenix.json_library().decode(text) do
      {:ok, %{"event" => event, "payload" => payload}}
      when is_binary(event) and is_map(payload) ->
        {:ok, event, payload}

      _other ->
        :error
    end
  end
end
