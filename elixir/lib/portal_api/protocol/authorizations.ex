defmodule PortalAPI.Protocol.Authorizations do
  @moduledoc """
  Policy authorizations a device's connection holds, shared by Clients and Gateways.
  """
  import PortalAPI.Protocol.Socket, only: [assign: 3]
  alias PortalAPI.Protocol.Socket

  alias Portal.{Account, Cache, Device, Telemetry}
  alias PortalAPI.Protocol.DevicePsk
  alias PortalAPI.Protocol.Durability
  alias PortalAPI.Protocol

  @type mode :: %{use_iceless: boolean(), psk_mode: :device | :portal}

  @doc """
  Accepts an authorization on the receiver's connection: records the grant, caches the
  authorization, and arms its durability timer. Returns how the pair connects:

    * `use_iceless`: whether the flow skips ICE, which needs the account feature and both devices
      to be capable.
    * `psk_mode`: whether the devices derive the preshared key (`:device`) or use the portal's
      (`:portal`). See `PortalAPI.Protocol.DevicePsk`.

  Every device-mode input is read with a default, so a request built by a portal node that predates
  them uses the portal's preshared key.
  """
  @spec accept(Socket.t(), Device.t(), Account.t(), map()) :: {mode(), Socket.t()}
  def accept(socket, %Device{} = receiver, %Account{} = account, %{initiator: %{id: initiator_id}} = request) do
    iceless_feature_enabled = Account.iceless_enabled?(account)
    initiator_capable = request.initiator_iceless_capable == true
    receiver_capable = socket.assigns.iceless_capable == true

    psk_inputs = psk_inputs(socket, receiver, account, request)
    psk_fallback_reason = DevicePsk.fallback_reason(psk_inputs)

    Telemetry.authorization_granted(receiver.type,
      iceless_feature_enabled: iceless_feature_enabled,
      initiator_iceless_capable: initiator_capable,
      receiver_iceless_capable: receiver_capable,
      psk_fallback_reason: psk_fallback_reason,
      initiator_endpoint: Map.get(request, :initiator_endpoint),
      receiver_endpoint: endpoint(socket)
    )

    socket =
      socket
      |> assign(:authorizations_cache, put(socket.assigns.authorizations_cache, initiator_id, request))
      |> Durability.arm_authorization(request[:policy_authorization])

    mode = %{
      use_iceless: iceless_feature_enabled and initiator_capable and receiver_capable,
      psk_mode: if(psk_fallback_reason, do: :portal, else: :device)
    }

    {mode, socket}
  end

  defp psk_inputs(socket, receiver, account, request) do
    %{
      disabled: DevicePsk.disabled?(),
      account_enabled: Account.device_psk_enabled?(account) or DevicePsk.all_accounts?(),
      initiator_capable: DevicePsk.capable?(Map.get(request, :initiator_device_psk_versions)),
      receiver_capable: DevicePsk.capable?(Map.get(socket.assigns, :device_psk_versions)),
      initiator_blocked:
        DevicePsk.blocked?(Map.get(request, :initiator_component), Map.get(request, :initiator_version)),
      receiver_blocked: DevicePsk.blocked?(DevicePsk.component(receiver), receiver.last_seen_version),
      has_key: is_binary(Map.get(request, :psk_public_key))
    }
  end

  @doc """
  Names the endpoint a device is connected to, for telemetry: `device/v1`, or the kind of device,
  its protocol version and whether it uses a plain WebSocket or a Phoenix channel, such as
  `client/v4/websocket` or `gateway/v3/channel`.
  """
  @spec endpoint(Socket.t()) :: String.t()
  def endpoint(socket) do
    assigns = socket.assigns

    if Map.get(assigns, :protocol_extension) == PortalAPI.Device.V1.Channel do
      "device/v1"
    else
      kind = if Map.has_key?(assigns, :gateway), do: "gateway", else: "client"
      transport = if is_struct(socket, Socket), do: "websocket", else: "channel"
      "#{kind}/v#{Map.get(assigns, :protocol_version)}/#{transport}"
    end
  end

  @doc """
  Tells the initiator's connection that the receiver accepted, with what the initiator needs to
  connect to it.
  """
  @spec reply(pid(), reference(), Device.t(), map()) :: :ok
  def reply(initiator_pid, ref, %Device{} = receiver, attrs) do
    reply =
      receiver
      |> Map.take([:name, :slug, :public_key, :ipv4, :ipv6])
      |> Map.put(:receiver_id, receiver.id)
      |> Map.merge(attrs)

    send(initiator_pid, {:authorized, ref, reply})
    :ok
  end

  @doc """
  Tells the initiator's connection that the receiver failed the authorization, so the initiator
  hears it at once instead of when its request times out. `attrs` holds the `resource_id` and
  the `reason` the initiator gets.
  """
  @spec fail(pid(), reference(), Device.t(), %{resource_id: Ecto.UUID.t(), reason: atom()}) :: :ok
  def fail(initiator_pid, ref, %Device{} = receiver, %{resource_id: _resource_id, reason: reason} = attrs) do
    Telemetry.authorization_failed(receiver.type, reason)
    send(initiator_pid, {:authorization_failed, ref, Map.put(attrs, :receiver_id, receiver.id)})
    :ok
  end

  @doc """
  Drops a policy authorization from the connection's cache: on a CDC delete, a failed insert, or a
  durability timeout. The device is told to end the flow only if the authorization has not
  expired yet, because the device already ends expired ones.
  """
  @spec revoke(Socket.t(), Portal.PolicyAuthorization.t()) :: {:noreply, Socket.t()}
  def revoke(socket, %Portal.PolicyAuthorization{
        id: id,
        initiating_device_id: initiating_device_id,
        resource_id: resource_id
      }) do
    case Cache.Authorizations.delete(socket.assigns.authorizations_cache, id, initiating_device_id, resource_id) do
      {:ok, expires_at_unix, authorizations_cache} ->
        if expires_at_unix > DateTime.to_unix(DateTime.utc_now(), :second) do
          Protocol.push(
            socket,
            "reject_access",
            %{client_id: initiating_device_id, resource_id: resource_id},
            :inbound
          )
        end

        {:noreply, assign(socket, :authorizations_cache, authorizations_cache)}

      :error ->
        {:noreply, socket}
    end
  end

  defp put(cache, initiator_id, %{
         resource: %{id: resource_id},
         policy_authorization_id: policy_authorization_id,
         expires_at: %DateTime{} = expires_at
       })
       when not is_nil(initiator_id) and not is_nil(policy_authorization_id) do
    Cache.Authorizations.put(cache, policy_authorization_id, initiator_id, resource_id, expires_at)
  end

  defp put(cache, _initiator_id, _request), do: cache
end
