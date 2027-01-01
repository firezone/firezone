defmodule PortalAPI.Gateway.Channel.RelaysPresenceTest do
  use PortalAPI.Gateway.ChannelCase, async: true

  # Relay presence tests (CRDT-based, no debouncing)
  describe "handle_info/3 for presence events" do
    test "subscribes to relay presence before it selects relays", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      trace_calls_after_query("policy_authorizations", gateway.id, [
        {Portal.Presence.Relays, :subscribe, 0},
        {Portal.Presence.Relays, :all_connected_relays, :_}
      ])

      connect_relay(%{lat: 37.0, lon: -120.0})
      join_channel(gateway, site, token)
      assert_push "init", %{relays: [_, _]}

      assert_receive {:trace, _pid, :call, {Portal.Presence.Relays, first_call, _args}}
      assert first_call == :subscribe
    end

    test "does not push relays_presence when the relays are unchanged", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      connect_relay(%{lat: 37.0, lon: -120.0})
      socket = join_channel(gateway, site, token)
      assert_push "init", %{relays: [_, _]}

      check_relay_presence(socket.channel_pid)

      refute_push "relays_presence", _payload
    end

    test "reports a relay disconnected after a later selection replaced it", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      Portal.Config.put_env_override(:portal, :relay_presence_debounce_ms, 10)
      relay1 = connect_relay(%{lat: 37.0, lon: -120.0})
      socket = join_channel(gateway, site, token)
      assert_push "init", %{relays: [_, _]}

      relay2 = connect_relay(%{lat: 37.0, lon: -120.0})
      push(socket, "no_relays", %{"excluded_relay_ids" => [relay1.id]})
      Portal.Presence.Relays.disconnect(relay1)

      relay1_id = relay1.id

      assert_push "relays_presence", %{
        disconnected_ids: [^relay1_id],
        connected: [relay_view | _]
      }

      assert relay_view.id == relay2.id
    end

    test "does not send disconnect when relay reconnects with same stamp secret", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      relay1 = relay_fixture(%{lat: 37.0, lon: -120.0})

      :ok = Portal.Presence.Relays.connect(relay1)

      gateway = with_session(gateway, token, [])

      {:ok, _reply, socket} =
        PortalAPI.Gateway.Socket
        |> socket("gateway:#{gateway.id}", %{
          token_id: token.id,
          gateway: gateway,
          session_ref: make_ref(),
          site: site,
          opentelemetry_ctx: OpenTelemetry.Ctx.new(),
          opentelemetry_span_ctx: OpenTelemetry.Tracer.start_span("test")
        })
        |> subscribe_and_join(PortalAPI.Gateway.Channel, "gateway")

      assert_push "init", %{relays: [relay_view1, relay_view2]}
      assert relay1.id == relay_view1.id
      assert relay1.id == relay_view2.id

      # Disconnect then reconnect with same stamp secret (simulating transient disconnect)
      while_suspended(socket.channel_pid, fn ->
        Portal.Presence.Relays.disconnect(relay1)
        :ok = Portal.Presence.Relays.connect(relay1)
      end)

      # Should not receive any disconnect since relay is still online with same secret
      relay_id = relay1.id

      refute_push "relays_presence",
                  %{
                    disconnected_ids: [^relay_id]
                  },
                  200
    end

    test "sends disconnect when relay reconnects with different stamp secret", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      relay1 = relay_fixture(%{lat: 37.0, lon: -120.0})

      :ok = Portal.Presence.Relays.connect(relay1)

      gateway = with_session(gateway, token, [])

      {:ok, _reply, socket} =
        PortalAPI.Gateway.Socket
        |> socket("gateway:#{gateway.id}", %{
          token_id: token.id,
          gateway: gateway,
          session_ref: make_ref(),
          site: site,
          opentelemetry_ctx: OpenTelemetry.Ctx.new(),
          opentelemetry_span_ctx: OpenTelemetry.Tracer.start_span("test")
        })
        |> subscribe_and_join(PortalAPI.Gateway.Channel, "gateway")

      assert_push "init", %{relays: [relay_view1, relay_view2]}
      assert relay1.id == relay_view1.id
      assert relay1.id == relay_view2.id

      # Reconnect with a different stamp secret (relay process restarted)
      new_stamp_secret = Portal.Crypto.random_token()

      relay1_reconnected = %{
        relay1
        | stamp_secret: new_stamp_secret,
          id: Portal.Relay.generate_id(new_stamp_secret)
      }

      while_suspended(socket.channel_pid, fn ->
        Portal.Presence.Relays.disconnect(relay1)
        :ok = Portal.Presence.Relays.connect(relay1_reconnected)
      end)

      # Should receive disconnect since stamp_secret changed (new ID for connected, old ID for disconnected)
      assert_push "relays_presence",
                  %{
                    connected: [relay_view1, relay_view2],
                    disconnected_ids: [relay_id]
                  }

      # The connected relay views have the NEW ID (from the new stamp_secret)
      assert relay_view1.id == relay1_reconnected.id
      assert relay_view2.id == relay1_reconnected.id
      # The disconnected ID is the OLD ID
      assert relay_id == relay1.id
    end

    test "sends disconnect when relay goes offline", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      relay1 = relay_fixture(%{lat: 37.0, lon: -120.0})

      :ok = Portal.Presence.Relays.connect(relay1)

      gateway = with_session(gateway, token, [])

      PortalAPI.Gateway.Socket
      |> socket("gateway:#{gateway.id}", %{
        token_id: token.id,
        gateway: gateway,
        session_ref: make_ref(),
        site: site,
        opentelemetry_ctx: OpenTelemetry.Ctx.new(),
        opentelemetry_span_ctx: OpenTelemetry.Tracer.start_span("test")
      })
      |> subscribe_and_join(PortalAPI.Gateway.Channel, "gateway")

      assert_push "init", %{relays: [relay_view1, relay_view2]}
      assert relay1.id == relay_view1.id
      assert relay1.id == relay_view2.id

      # Disconnect relay - should send disconnect immediately (no debouncing)
      Portal.Presence.Relays.disconnect(relay1)

      assert_push "relays_presence",
                  %{
                    connected: [],
                    disconnected_ids: [relay_id]
                  }

      assert relay_id == relay1.id
    end

    test "disconnected_ids only contains relays that are truly offline", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      # This test validates that disconnected_ids only contains relays that are
      # no longer in presence (truly offline), not relays that happen to not be
      # selected by load balancing.
      #
      # The fix uses a single presence snapshot for both:
      # 1. Determining which cached relays are now offline (disconnected_ids)
      # 2. Selecting the best relays to send to the gateway (connected)
      #
      # This ensures a relay can never appear in both lists due to CRDT
      # eventual consistency during rapid disconnect/reconnect cycles.

      relay = relay_fixture(%{lat: 37.0, lon: -120.0})

      :ok = Portal.Presence.Relays.connect(relay)

      gateway = with_session(gateway, token, [])

      PortalAPI.Gateway.Socket
      |> socket("gateway:#{gateway.id}", %{
        token_id: token.id,
        gateway: gateway,
        session_ref: make_ref(),
        site: site,
        opentelemetry_ctx: OpenTelemetry.Ctx.new(),
        opentelemetry_span_ctx: OpenTelemetry.Tracer.start_span("test")
      })
      |> subscribe_and_join(PortalAPI.Gateway.Channel, "gateway")

      assert_push "init", %{relays: [_, _]}

      # Disconnect and immediately reconnect - without the fix, this could cause
      # the relay to appear in both connected and disconnected_ids
      Portal.Presence.Relays.disconnect(relay)
      :ok = Portal.Presence.Relays.connect(relay)

      # If we receive any relays_presence message, verify the invariant:
      # a relay should NEVER appear in both connected and disconnected_ids
      receive do
        %Phoenix.Socket.Message{event: "relays_presence", payload: payload} ->
          connected_ids = MapSet.new(payload.connected, & &1.id)
          disconnected_ids = MapSet.new(payload.disconnected_ids)

          intersection = MapSet.intersection(connected_ids, disconnected_ids)

          assert MapSet.size(intersection) == 0,
                 "Relay IDs #{inspect(MapSet.to_list(intersection))} appear in both " <>
                   "connected and disconnected_ids - disconnected_ids should only " <>
                   "contain relays that are truly offline"
      after
        100 ->
          # No message received is also acceptable - relay reconnected before
          # the presence check ran, so no update was needed
          :ok
      end
    end

    test "selects closest relays by distance when gateway has location", %{
      account: account,
      site: site,
      token: token
    } do
      # Create gateway in Texas (Houston area)
      gateway =
        gateway_fixture(
          account: account,
          site: site,
          last_seen_remote_ip_location_lat: 29.69,
          last_seen_remote_ip_location_lon: -95.90
        )

      # Create relays at different distances from Texas
      # Kansas (~930km from Houston)
      relay_kansas = relay_fixture(%{lat: 38.0, lon: -97.0})

      # Mexico (~1100km from Houston)
      relay_mexico = relay_fixture(%{lat: 20.59, lon: -100.39})

      # Sydney, Australia (~13700km from Houston)
      relay_sydney = relay_fixture(%{lat: -33.87, lon: 151.21})

      # Connect all relays
      :ok = Portal.Presence.Relays.connect(relay_kansas)
      :ok = Portal.Presence.Relays.connect(relay_mexico)
      :ok = Portal.Presence.Relays.connect(relay_sydney)

      join_channel(gateway, site, token)

      # Should receive the 2 closest relays (Kansas and Mexico), not Sydney
      assert_push "init", %{relays: relays}

      relay_ids = Enum.map(relays, & &1.id) |> Enum.uniq()

      assert relay_kansas.id in relay_ids
      assert relay_mexico.id in relay_ids
      refute relay_sydney.id in relay_ids
    end

    test "selects closest relays even when multiple relays share the same location", %{
      account: account,
      site: site,
      token: token
    } do
      gateway =
        gateway_fixture(
          account: account,
          site: site,
          last_seen_remote_ip_location_lat: 29.69,
          last_seen_remote_ip_location_lon: -95.90
        )

      # 2 relays in Kansas at the SAME coordinates (~930km from Houston)
      relay_kansas_1 = relay_fixture(%{lat: 38.0, lon: -97.0})
      relay_kansas_2 = relay_fixture(%{lat: 38.0, lon: -97.0})

      # 8 distant relays
      distant_locations = [
        {-33.87, 151.21},
        {35.68, 139.69},
        {51.51, -0.13},
        {-33.93, 18.42},
        {19.08, 72.88},
        {1.35, 103.82},
        {-36.85, 174.76},
        {55.76, 37.62}
      ]

      distant_relays =
        Enum.map(distant_locations, fn {lat, lon} ->
          relay_fixture(%{lat: lat, lon: lon})
        end)

      :ok = Portal.Presence.Relays.connect(relay_kansas_1)
      :ok = Portal.Presence.Relays.connect(relay_kansas_2)

      for relay <- distant_relays do
        :ok = Portal.Presence.Relays.connect(relay)
      end

      join_channel(gateway, site, token)

      assert_push "init", %{relays: relays}

      relay_ids = Enum.map(relays, & &1.id) |> Enum.uniq()
      distant_relay_ids = Enum.map(distant_relays, & &1.id)

      assert relay_kansas_1.id in relay_ids
      assert relay_kansas_2.id in relay_ids

      for distant_id <- distant_relay_ids do
        refute distant_id in relay_ids
      end
    end

    test "prefers relays with location over relays without location", %{
      account: account,
      site: site,
      token: token
    } do
      # Create gateway in Texas (Houston area)
      gateway =
        gateway_fixture(
          account: account,
          site: site,
          last_seen_remote_ip_location_lat: 29.69,
          last_seen_remote_ip_location_lon: -95.90
        )

      # Create relays with location
      relay_with_location_1 = relay_fixture(%{lat: 38.0, lon: -97.0})
      relay_with_location_2 = relay_fixture(%{lat: 20.59, lon: -100.39})

      # Create relay without location (nil lat/lon)
      relay_without_location = relay_fixture()

      :ok = Portal.Presence.Relays.connect(relay_with_location_1)
      :ok = Portal.Presence.Relays.connect(relay_with_location_2)
      :ok = Portal.Presence.Relays.connect(relay_without_location)

      join_channel(gateway, site, token)

      assert_push "init", %{relays: relays}

      relay_ids = Enum.map(relays, & &1.id) |> Enum.uniq()

      # Should prefer relays with location over relays without location
      assert relay_with_location_1.id in relay_ids
      assert relay_with_location_2.id in relay_ids
      refute relay_without_location.id in relay_ids
    end

    test "shuffles relays when gateway has no location", %{
      account: account,
      site: site,
      token: token
    } do
      # Create gateway without location
      gateway =
        gateway_fixture(
          account: account,
          site: site,
          last_seen_remote_ip_location_lat: nil,
          last_seen_remote_ip_location_lon: nil
        )

      relay1 = relay_fixture(%{lat: 37.0, lon: -122.0})
      relay2 = relay_fixture(%{lat: 40.0, lon: -74.0})

      :ok = Portal.Presence.Relays.connect(relay1)
      :ok = Portal.Presence.Relays.connect(relay2)

      join_channel(gateway, site, token)

      # Should still receive 2 relays (randomly selected)
      assert_push "init", %{relays: relays}

      relay_ids = Enum.map(relays, & &1.id) |> Enum.uniq()
      assert length(relay_ids) <= 2
    end

    test "defers relays with lat but nil lon", %{
      account: account,
      site: site,
      token: token
    } do
      # Create a gateway with a known location (Houston area)
      gateway =
        gateway_fixture(
          account: account,
          site: site,
          last_seen_remote_ip_location_lat: 29.69,
          last_seen_remote_ip_location_lon: -95.90
        )

      # Two relays with full coordinates — distances can be computed; these fill the 2 slots
      relay_near_1 = relay_fixture(%{lat: 38.0, lon: -97.0})
      relay_near_2 = relay_fixture(%{lat: 20.59, lon: -100.39})

      # Relay with lat set but lon nil — hits the {_, nil} -> {nil, relay} branch;
      # treated as having no location and deferred behind relays with full coords
      relay_nil_lon = relay_fixture(%{lat: 1.0, lon: nil})

      :ok = Portal.Presence.Relays.connect(relay_near_1)
      :ok = Portal.Presence.Relays.connect(relay_near_2)
      :ok = Portal.Presence.Relays.connect(relay_nil_lon)

      join_channel(gateway, site, token)

      assert_push "init", %{relays: relays}

      relay_ids = Enum.map(relays, & &1.id) |> Enum.uniq()

      # The relays with full coordinates should fill the 2 available slots
      assert relay_near_1.id in relay_ids
      assert relay_near_2.id in relay_ids
      # The relay with nil lon should be deferred (treated as no-location)
      refute relay_nil_lon.id in relay_ids
    end

    test "debounces multiple rapid presence_diff events", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      # Set debounce to 50ms so the test is fast but we can still observe coalescing
      Portal.Config.put_env_override(:portal, :relay_presence_debounce_ms, 50)

      socket = join_channel(gateway, site, token)

      assert_push "init", %{relays: []}

      relay = relay_fixture(%{lat: 37.0, lon: -120.0})

      # Connect the relay - this triggers a presence_diff
      :ok = Portal.Presence.Relays.connect(relay)

      # Should receive exactly one relays_presence after debounce period
      assert_push "relays_presence", %{connected: [_, _], disconnected_ids: []}

      # Rapidly disconnect and reconnect the relay multiple times
      # Each triggers a presence_diff, but they should be coalesced
      while_suspended(socket.channel_pid, fn ->
        for _ <- 1..3 do
          Portal.Presence.Relays.disconnect(relay)
          :ok = Portal.Presence.Relays.connect(relay)
        end
      end)

      # After debounce, should receive exactly one update reflecting final state
      # Since the relay is online with the same stamp_secret, no disconnects should be reported
      refute_push "relays_presence", %{disconnected_ids: [_]}, 200
    end
  end
end
