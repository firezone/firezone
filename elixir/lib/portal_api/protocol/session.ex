defmodule PortalAPI.Protocol.Session do
  @moduledoc """
  The lifecycle of a device's connection, shared by Clients and Gateways: how it ends, how it
  applies changes, and how it stays registered in `Portal.PG` and tracked in presence when
  those processes crash.
  """
  import PortalAPI.Protocol.Socket, only: [assign: 3]
  alias PortalAPI.Protocol.Socket

  alias Portal.{Account, Changes.Change, Device, PG, PolicyAuthorization, Presence}
  alias PortalAPI.Protocol.{Authorizations, Durability}

  require Logger

  @doc """
  On an abnormal exit, drains the whole WebSocket instead of only letting the channel die.
  connlib ignores `phx_error` and keeps the transport, rejoining on it with the
  transport-scoped session_ref, whose earlier flush confirmation could cancel the new
  session's durability timer. A drain forces a full reconnect through `Socket.connect/3` and a
  new session_ref. Graceful stops already send `phx_close`.
  """
  @spec terminate(term(), Socket.t()) :: :ok
  def terminate(reason, socket) do
    if abnormal_exit?(reason) do
      Socket.close(socket)
    end

    :ok
  end

  @doc """
  Tells the device its token expired, then closes. The push comes first so that the device
  does not reconnect at once.
  """
  @spec disconnect(Socket.t()) :: {:stop, :shutdown, Socket.t()}
  def disconnect(socket) do
    :ok = Socket.disconnect(socket, "token_expired")
    close_transport(socket)
  end

  @doc """
  Tells `pids`, other connections of the same device, that this one replaces them. The claim
  names when this connection registered, so that of two that register at once only one ends.
  """
  @spec supersede(Socket.t(), [pid()]) :: :ok
  def supersede(socket, pids) do
    claim = claim(socket)
    for pid <- pids, pid != self(), do: send(pid, {:superseded, claim})
    :ok
  end

  @doc """
  Handles another connection's claim to replace this one. The older of the two ends: it tells
  the device "replaced", and the device stops rather than reconnecting, which would take the
  session back. When this one is the newer, it claims back, which ends the other.
  """
  @spec handle_superseded({integer(), pid()}, Socket.t()) ::
          {:stop, :shutdown, Socket.t()} | {:noreply, Socket.t()}
  def handle_superseded({_registered_at, pid} = other, socket) do
    own = claim(socket)

    if own < other do
      Logger.info("Disconnecting replaced device connection")
      :ok = Socket.disconnect(socket, "replaced")
      close_transport(socket)
    else
      send(pid, {:superseded, own})
      {:noreply, socket}
    end
  end

  @doc """
  Stops the channel and its transport. Stopping the channel alone leaves the transport up, and
  a rejoin on it reuses the assigns from `Socket.connect/3` without checking them again.
  """
  @spec close_transport(Socket.t()) :: {:stop, :shutdown, Socket.t()}
  def close_transport(socket) do
    :ok = Socket.close(socket)
    {:stop, :shutdown, socket}
  end

  @doc """
  Applies a change once: a change at or below the last applied LSN is a replay. Changes that
  every device handles the same way are handled here, and all others by `handle_change`.
  """
  @spec apply_change(
          Socket.t(),
          Device.t(),
          Change.t(),
          (Change.t(), Socket.t() -> result)
        ) :: result
        when result: {:noreply, Socket.t()} | {:stop, term(), Socket.t()}
  def apply_change(socket, %Device{} = device, %Change{lsn: lsn} = change, handle_change) do
    if lsn > Map.get(socket.assigns, :last_lsn, 0) do
      result = device_change(change, device, socket) || handle_change.(change, socket)

      case result do
        {:noreply, socket} -> {:noreply, assign(socket, :last_lsn, lsn)}
        result -> result
      end
    else
      {:noreply, socket}
    end
  end

  @doc """
  Monitors the `Portal.PG` scope. Returns `{:joined, socket, previous_pid}` when the connection
  must join its groups, with `previous_pid` nil on the first registration. While the scope is
  down, `:register` is sent again shortly.
  """
  @spec monitor_pg_scope(Socket.t()) ::
          {:joined, Socket.t(), pid() | nil} | {:noreply, Socket.t()}
  def monitor_pg_scope(socket) do
    current_pid = socket.assigns[:pg_scope_pid]

    case PG.scope_pid() do
      nil ->
        Logger.error("Portal.PG scope is not running, retrying registration shortly")
        Process.send_after(self(), :register, 50)
        {:noreply, socket}

      ^current_pid ->
        {:noreply, socket}

      new_pid ->
        Process.monitor(new_pid)
        registered_at = socket.assigns[:registered_at] || System.os_time()

        socket =
          socket
          |> assign(:pg_scope_pid, new_pid)
          |> assign(:registered_at, registered_at)

        {:joined, socket, current_pid}
    end
  end

  @doc """
  Tracks the device's presence and monitors each Presence tracker shard, so that the connection
  can track again if one crashes. Monitoring the supervisor is not sufficient, because a shard
  crash under `:one_for_one` does not stop the supervisor. While Presence is down,
  `:track_presence` is sent again shortly.
  """
  @spec track_presence(Socket.t(), Portal.Device.t(), Ecto.UUID.t(), map()) ::
          Socket.t()
  def track_presence(socket, device, token_id, meta) do
    case Process.whereis(Portal.Presence) do
      nil ->
        Process.send_after(self(), :track_presence, 50)
        socket

      sup_pid ->
        :ok = Presence.Devices.connect(device, token_id, meta)

        for {_pid, ref} <- socket.assigns[:presence_monitors] || [] do
          Process.demonitor(ref, [:flush])
        end

        monitors =
          for {_, pid, _, _} <- Supervisor.which_children(sup_pid), is_pid(pid) do
            {pid, Process.monitor(pid)}
          end

        assign(socket, :presence_monitors, monitors)
    end
  end

  @doc "What a `:DOWN` message is for: the `Portal.PG` scope, a Presence shard, or neither."
  @spec monitored(Socket.t(), pid()) :: :pg_scope | :presence | nil
  def monitored(socket, pid) do
    cond do
      pid == socket.assigns[:pg_scope_pid] -> :pg_scope
      List.keymember?(socket.assigns[:presence_monitors] || [], pid, 0) -> :presence
      true -> nil
    end
  end

  # Disabling an account is broadcast as its deletion. X.509 credentials have no token row for
  # the account hook to delete, so the connection cuts itself.
  defp device_change(
         %Change{op: :delete, old_struct: %Account{id: id}},
         %Device{account_id: id},
         socket
       ),
       do: disconnect(socket)

  # Fail closed if a disable is ever broadcast as an update.
  defp device_change(%Change{op: :update, struct: %Account{is_disabled: true}}, _device, socket),
    do: disconnect(socket)

  # A deleted device does not always lose its tokens, for example a headless one, so it must
  # reconnect.
  defp device_change(%Change{op: :delete, old_struct: %Device{id: id}}, %Device{id: id}, socket),
    do: close_transport(socket)

  defp device_change(
         %Change{op: :delete, old_struct: %PolicyAuthorization{receiving_device_id: id} = pa},
         %Device{id: id},
         socket
       ) do
    socket
    |> Durability.cancel_authorization(pa.id)
    |> Authorizations.revoke(pa)
  end

  defp device_change(%Change{}, _device, _socket), do: nil

  defp abnormal_exit?(:normal), do: false
  defp abnormal_exit?(:shutdown), do: false
  defp abnormal_exit?({:shutdown, _reason}), do: false
  defp abnormal_exit?(_reason), do: true

  defp claim(socket), do: {socket.assigns.registered_at, self()}
end
