defmodule PortalAPI.Protocol.AuthorizationsTest do
  use ExUnit.Case, async: true
  alias Portal.Account
  alias Portal.Accounts.Features
  alias Portal.Device
  alias PortalAPI.Protocol.Authorizations
  alias PortalAPI.Protocol.Socket

  @key Base.encode64(:binary.copy(<<7>>, 32))

  describe "accept/4 PSK mode" do
    setup do
      %{
        socket: receiver_socket(MapSet.new([1])),
        receiver: %Device{id: Ecto.UUID.generate(), type: :gateway, last_seen_version: "1.5.0"},
        account: %Account{features: %Features{device_psk: true}},
        request: device_request()
      }
    end

    test "is device mode when every input allows it", ctx do
      assert psk_mode(ctx) == :device
    end

    test "is portal mode with the emergency switch on", ctx do
      Portal.Config.put_env_override(:portal, :device_psk_disabled, true)
      assert psk_mode(ctx) == :portal

      Portal.Config.put_env_override(:portal, :device_psk_disabled, false)
      assert psk_mode(ctx) == :device
    end

    test "follows the account feature, or the setting for every account", ctx do
      ctx = %{ctx | account: %Account{features: %Features{device_psk: false}}}
      assert psk_mode(ctx) == :portal

      Portal.Config.put_env_override(:portal, :device_psk_all_accounts, true)
      assert psk_mode(ctx) == :device
    end

    test "needs both devices to list version 1", ctx do
      assert psk_mode(%{ctx | socket: receiver_socket(MapSet.new())}) == :portal
      assert psk_mode(%{ctx | socket: receiver_socket(MapSet.new([2]))}) == :portal
      assert psk_mode(%{ctx | request: %{ctx.request | initiator_device_psk_versions: MapSet.new()}}) == :portal
    end

    test "is portal mode when either device's version is blocked", ctx do
      Portal.Config.put_env_override(:portal, :device_psk_blocked_versions, %{"gateway" => ["1.5.0"]})
      assert psk_mode(ctx) == :portal

      Portal.Config.put_env_override(:portal, :device_psk_blocked_versions, %{"apple" => ["1.6.2"]})
      assert psk_mode(ctx) == :portal

      Portal.Config.put_env_override(:portal, :device_psk_blocked_versions, %{"apple" => ["1.6.1"]})
      assert psk_mode(ctx) == :device
    end

    test "needs the initiator's key", ctx do
      assert psk_mode(%{ctx | request: %{ctx.request | psk_public_key: nil}}) == :portal
    end

    test "is portal mode for a request built without the device PSK fields", ctx do
      request =
        Map.drop(ctx.request, [
          :initiator_device_psk_versions,
          :initiator_component,
          :initiator_version,
          :initiator_endpoint,
          :psk_public_key
        ])

      assert psk_mode(%{ctx | request: request}) == :portal
    end

    test "is portal mode on a connection made before it kept the capability", ctx do
      socket = %Socket{assigns: Map.delete(ctx.socket.assigns, :device_psk_versions)}
      assert psk_mode(%{ctx | socket: socket}) == :portal
    end

    test "keeps the ICE-less decision apart", ctx do
      ctx = %{ctx | account: %Account{features: %Features{device_psk: true, iceless: true}}}

      assert {%{use_iceless: false, psk_mode: :device}, _socket} =
               Authorizations.accept(ctx.socket, ctx.receiver, ctx.account, ctx.request)

      socket = %Socket{assigns: %{ctx.socket.assigns | iceless_capable: true}}
      request = %{ctx.request | initiator_iceless_capable: true}

      assert {%{use_iceless: true, psk_mode: :device}, _socket} =
               Authorizations.accept(socket, ctx.receiver, ctx.account, request)
    end

    test "reports why the pair fell back, and the endpoints", ctx do
      test_pid = self()
      handler_id = "authorizations-test-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:portal, :authorization, :granted],
        fn _event, _measurements, metadata, _config -> send(test_pid, {:granted, self(), metadata}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      Authorizations.accept(ctx.socket, ctx.receiver, ctx.account, %{ctx.request | psk_public_key: nil})

      assert_receive {:granted, ^test_pid, metadata}
      assert metadata.psk_fallback_reason == :missing_key
      assert metadata.initiator_endpoint == "client/v4/websocket"
      assert metadata.receiver_endpoint == "gateway/v3/websocket"
    end
  end

  describe "fail/4" do
    test "tells the initiator which receiver failed which resource, and why" do
      ref = make_ref()
      receiver = %Device{id: Ecto.UUID.generate(), type: :gateway}
      resource_id = Ecto.UUID.generate()

      assert :ok = Authorizations.fail(self(), ref, receiver, %{resource_id: resource_id, reason: :psk_rejected})

      assert_received {:authorization_failed, ^ref, failure}
      assert failure == %{receiver_id: receiver.id, resource_id: resource_id, reason: :psk_rejected}
    end
  end

  describe "endpoint/1" do
    test "names plain WebSocket and Phoenix channel connections" do
      assert Authorizations.endpoint(%Socket{assigns: %{protocol_version: 4}}) == "client/v4/websocket"

      assert Authorizations.endpoint(%Socket{assigns: %{protocol_version: 3, gateway: %Device{}}}) ==
               "gateway/v3/websocket"

      assert Authorizations.endpoint(%Phoenix.Socket{assigns: %{protocol_version: 2}}) == "client/v2/channel"

      assert Authorizations.endpoint(%Phoenix.Socket{assigns: %{protocol_version: 1, gateway: %Device{}}}) ==
               "gateway/v1/channel"
    end

    test "names /device/v1 for either kind of device" do
      assigns = %{protocol_version: 3, protocol_extension: PortalAPI.Device.V1.Channel}
      assert Authorizations.endpoint(%Phoenix.Socket{assigns: assigns}) == "device/v1"
    end
  end

  defp psk_mode(%{socket: socket, receiver: receiver, account: account, request: request}) do
    {%{psk_mode: psk_mode}, _socket} = Authorizations.accept(socket, receiver, account, request)
    psk_mode
  end

  defp receiver_socket(versions) do
    %Socket{
      assigns: %{
        iceless_capable: false,
        device_psk_versions: versions,
        authorizations_cache: nil,
        protocol_version: 3,
        gateway: %Device{}
      }
    }
  end

  defp device_request do
    %{
      initiator: %{id: Ecto.UUID.generate()},
      resource: %{id: Ecto.UUID.generate()},
      initiator_iceless_capable: false,
      initiator_device_psk_versions: MapSet.new([1]),
      initiator_component: :apple,
      initiator_version: "1.6.2",
      initiator_endpoint: "client/v4/websocket",
      psk_public_key: @key
    }
  end
end
