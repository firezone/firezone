defmodule PortalAPI.Protocol.Authorizations do
  @moduledoc """
  Policy authorizations a device's connection holds, shared by Clients and Gateways.
  """
  import PortalAPI.Protocol.Socket, only: [assign: 3]
  alias PortalAPI.Protocol.Socket

  alias Portal.{Account, Cache, Device, Telemetry}
  alias PortalAPI.Protocol.Durability
  alias PortalAPI.Protocol

  @doc """
  Accepts an authorization on the receiver's connection: records the grant, caches the
  authorization, and arms its durability timer. Returns whether the flow skips ICE, which needs
  the account feature and both devices to be capable, and whether it probes the path MTU, which
  needs both devices to be capable.
  """
  @spec accept(Socket.t(), Device.t(), Account.t(), map()) :: {boolean(), boolean(), Socket.t()}
  def accept(
        socket,
        %Device{} = receiver,
        %Account{} = account,
        %{initiator: %{id: initiator_id}} = request
      ) do
    iceless_feature_enabled = Account.iceless_enabled?(account)
    initiator_capable = request.initiator_iceless_capable == true
    receiver_capable = socket.assigns.iceless_capable == true

    Telemetry.authorization_granted(receiver.type,
      iceless_feature_enabled: iceless_feature_enabled,
      initiator_iceless_capable: initiator_capable,
      receiver_iceless_capable: receiver_capable
    )

    socket =
      socket
      |> assign(
        :authorizations_cache,
        put(socket.assigns.authorizations_cache, initiator_id, request)
      )
      |> Durability.arm_authorization(request[:policy_authorization])

    measure_path_mtu =
      request[:initiator_path_mtu_capable] == true and socket.assigns.path_mtu_capable == true

    {iceless_feature_enabled and initiator_capable and receiver_capable, measure_path_mtu, socket}
  end

  @doc """
  Whether the device on this connection derives WireGuard preshared keys itself: it is connected on
  `/client/v6`, `/gateway/v5` or `/device/v7`. For a device that doesn't, the portal derives them on
  its behalf with a stand-in key pair, see `Portal.Crypto.psk_stand_in_key_pair/2`.
  """
  @spec derives_psk?(Socket.t()) :: boolean()
  def derives_psk?(socket) do
    case socket.assigns do
      %{protocol_extension: PortalAPI.Device.V7.Channel} -> true
      %{gateway: _gateway, protocol_version: version} -> version >= 5
      %{protocol_version: version} -> version >= 6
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
    case Cache.Authorizations.delete(
           socket.assigns.authorizations_cache,
           id,
           initiating_device_id,
           resource_id
         ) do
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
    Cache.Authorizations.put(
      cache,
      policy_authorization_id,
      initiator_id,
      resource_id,
      expires_at
    )
  end

  defp put(cache, _initiator_id, _request), do: cache
end
