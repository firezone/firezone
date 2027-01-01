defmodule PortalAPI.Client.Channel.RelaysPresenceTest do
  use PortalAPI.Client.ChannelCase, async: true

  describe "handle_info/2 for presence events" do
    test "subscribes to relay presence before it selects relays", %{
      client: client,
      subject: subject
    } do
      trace_calls_after_query("policy_authorizations", client.id, [
        {Portal.Presence.Relays, :subscribe, 0},
        {Portal.Presence.Relays, :all_connected_relays, :_}
      ])

      connect_relay(%{lat: 37.0, lon: -120.0})
      join_channel(client, subject)
      assert_push "init", %{relays: [_, _]}

      assert_receive {:trace, _pid, :call, {Portal.Presence.Relays, first_call, _args}}
      assert first_call == :subscribe
    end

    test "does not push relays_presence when the relays are unchanged", %{
      client: client,
      subject: subject
    } do
      connect_relay(%{lat: 37.0, lon: -120.0})
      socket = join_channel(client, subject)
      assert_push "init", %{relays: [_, _]}

      check_relay_presence(socket.channel_pid)

      refute_push "relays_presence", _payload
    end

    test "reports a relay disconnected after a later selection replaced it", %{
      client: client,
      subject: subject
    } do
      Portal.Config.put_env_override(:portal, :relay_presence_debounce_ms, 10)
      relay1 = connect_relay(%{lat: 37.0, lon: -120.0})
      socket = join_channel(client, subject)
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

    test "does not send disconnect if relay reconnects with same id", %{
      client: client,
      subject: subject
    } do
      # Connect relay BEFORE client joins so it's included in init
      relay1 = connect_relay(%{lat: 37.0, lon: -120.0})

      socket = join_channel(client, subject)

      assert_push "init", %{relays: [relay_view1, relay_view2]}
      assert relay1.id == relay_view1.id
      assert relay1.id == relay_view2.id

      # Disconnect and immediately reconnect with same relay (same id)
      # The CRDT state will show the relay as online when we check Presence.list()
      while_suspended(socket.channel_pid, fn ->
        Portal.Presence.Relays.disconnect(relay1)
        :ok = Portal.Presence.Relays.connect(relay1)
      end)

      # Should not receive any disconnect since relay is still online with same id
      relay_id = relay1.id

      refute_push "relays_presence",
                  %{
                    disconnected_ids: [^relay_id]
                  },
                  200
    end

    test "sends disconnect when relay reconnects with a different id", %{
      client: client,
      subject: subject
    } do
      # Connect relay BEFORE client joins so it's included in init
      relay1 = connect_relay(%{lat: 37.0, lon: -120.0})

      socket = join_channel(client, subject)

      assert_push "init", %{relays: [relay_view1, relay_view2]}
      assert relay1.id == relay_view1.id
      assert relay1.id == relay_view2.id

      # Disconnect and connect a new relay (different id)
      relay2 =
        while_suspended(socket.channel_pid, fn ->
          Portal.Presence.Relays.disconnect(relay1)
          connect_relay(%{lat: 37.0, lon: -120.0})
        end)

      # Should receive disconnect for old relay and connect for new relay
      assert_push "relays_presence",
                  %{
                    connected: [relay_view1, relay_view2],
                    disconnected_ids: [relay_id]
                  }

      assert relay_view1.id == relay2.id
      assert relay_view2.id == relay2.id
      assert relay_id == relay1.id
    end

    test "sends disconnect when relay goes offline", %{
      client: client,
      subject: subject
    } do
      # Connect relay BEFORE client joins so it's included in init
      relay1 = connect_relay(%{lat: 37.0, lon: -120.0})

      join_channel(client, subject)

      assert_push "init", %{relays: [relay_view1, relay_view2]}
      assert relay1.id == relay_view1.id
      assert relay1.id == relay_view2.id

      Portal.Presence.Relays.disconnect(relay1)

      # Should receive disconnect (no debouncing - but presence_diff takes a moment)
      assert_push "relays_presence",
                  %{
                    connected: [],
                    disconnected_ids: [relay_id]
                  }

      assert relay_id == relay1.id
    end

    test "sends separate presence updates for disconnect and new relay connect", %{
      client: client,
      subject: subject
    } do
      join_channel(client, subject)
      assert_push "init", _init_payload

      # Connect relay1
      relay1 = connect_relay(%{lat: 37.0, lon: -120.0})

      assert_push "relays_presence",
                  %{
                    connected: [relay_view1, relay_view2],
                    disconnected_ids: []
                  }

      assert relay1.id == relay_view1.id
      assert relay1.id == relay_view2.id

      # Disconnect relay1 - with CRDT-based approach, this is detected immediately
      Portal.Presence.Relays.disconnect(relay1)

      # Should receive disconnect notification immediately (no debouncing)
      assert_push "relays_presence",
                  %{
                    connected: [],
                    disconnected_ids: [relay1_id]
                  }

      assert relay1_id == relay1.id

      # Connect relay2 - should receive update with new relay
      relay2 = connect_relay(%{lat: 37.0, lon: -120.0})

      assert_push "relays_presence",
                  %{
                    connected: [relay_view1, relay_view2],
                    disconnected_ids: []
                  }

      assert relay2.id == relay_view1.id
      assert relay2.id == relay_view2.id
    end

    test "disconnected_ids only contains relays that are truly offline", %{
      client: client,
      subject: subject
    } do
      # This test validates that disconnected_ids only contains relays that are
      # no longer in presence (truly offline), not relays that happen to not be
      # selected by load balancing.
      #
      # The fix uses a single presence snapshot for both:
      # 1. Determining which cached relays are now offline (disconnected_ids)
      # 2. Selecting the best relays to send to the client (connected)
      #
      # This ensures a relay can never appear in both lists due to CRDT
      # eventual consistency during rapid disconnect/reconnect cycles.

      relay = connect_relay(%{lat: 37.0, lon: -120.0})

      join_channel(client, subject)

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

    test "selects closest relays by distance when client has location", %{
      account: account,
      actor: actor,
      subject: subject
    } do
      # Set client location in Texas (Houston area) via subject context
      subject = %{
        subject
        | context: %{
            subject.context
            | remote_ip_location_lat: 29.69,
              remote_ip_location_lon: -95.90
          }
      }

      client = client_fixture(account: account, actor: actor)

      # Create relays at different distances from Texas
      # Kansas (~930km from Houston)
      relay_kansas = connect_relay(%{lat: 38.0, lon: -97.0})
      # Mexico (~1100km from Houston)
      relay_mexico = connect_relay(%{lat: 20.59, lon: -100.39})
      # Sydney, Australia (~13700km from Houston)
      relay_sydney = connect_relay(%{lat: -33.87, lon: 151.21})

      join_channel(client, subject)

      # Should receive the 2 closest relays (Kansas and Mexico), not Sydney
      assert_push "init", %{relays: relays}

      relay_ids = Enum.map(relays, & &1.id) |> Enum.uniq()

      assert relay_kansas.id in relay_ids
      assert relay_mexico.id in relay_ids
      refute relay_sydney.id in relay_ids
    end

    test "selects closest relays even when multiple relays share the same location", %{
      account: account,
      actor: actor,
      subject: subject
    } do
      subject = %{
        subject
        | context: %{
            subject.context
            | remote_ip_location_lat: 29.69,
              remote_ip_location_lon: -95.90
          }
      }

      client = client_fixture(account: account, actor: actor)

      # 2 relays in Kansas at the SAME coordinates (~930km from Houston)
      relay_kansas_1 = connect_relay(%{lat: 38.0, lon: -97.0})
      relay_kansas_2 = connect_relay(%{lat: 38.0, lon: -97.0})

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
          connect_relay(%{lat: lat, lon: lon})
        end)

      join_channel(client, subject)

      assert_push "init", %{relays: relays}

      relay_ids = Enum.map(relays, & &1.id) |> Enum.uniq()
      distant_relay_ids = Enum.map(distant_relays, & &1.id)

      assert relay_kansas_1.id in relay_ids and relay_kansas_2.id in relay_ids

      for distant_id <- distant_relay_ids do
        refute distant_id in relay_ids
      end
    end

    test "prefers relays with location over relays without location", %{
      account: account,
      actor: actor,
      subject: subject
    } do
      # Set client location in Texas (Houston area) via subject context
      subject = %{
        subject
        | context: %{
            subject.context
            | remote_ip_location_lat: 29.69,
              remote_ip_location_lon: -95.90
          }
      }

      client = client_fixture(account: account, actor: actor)

      # Create relays with location
      relay_with_location_1 = connect_relay(%{lat: 38.0, lon: -97.0})
      relay_with_location_2 = connect_relay(%{lat: 20.59, lon: -100.39})

      # Create relay without location (nil lat/lon)
      relay_without_location = connect_relay(%{lat: nil, lon: nil})

      join_channel(client, subject)

      assert_push "init", %{relays: relays}

      relay_ids = Enum.map(relays, & &1.id) |> Enum.uniq()

      # Should prefer relays with location over relays without location
      assert relay_with_location_1.id in relay_ids
      assert relay_with_location_2.id in relay_ids
      refute relay_without_location.id in relay_ids
    end

    test "shuffles relays when client has no location", %{
      account: account,
      actor: actor,
      subject: subject
    } do
      # Set no location on subject context
      subject = %{
        subject
        | context: %{
            subject.context
            | remote_ip_location_lat: nil,
              remote_ip_location_lon: nil
          }
      }

      client = client_fixture(account: account, actor: actor)

      _relay1 = connect_relay(%{lat: 37.7749, lon: -122.4194})
      _relay2 = connect_relay(%{lat: 37.7749, lon: -122.4194})

      join_channel(client, subject)

      # Should still receive 2 relays (randomly selected)
      assert_push "init", %{relays: relays}

      relay_ids = Enum.map(relays, & &1.id) |> Enum.uniq()
      assert length(relay_ids) <= 2
    end

    test "debounces multiple rapid presence_diff events", %{
      client: client,
      subject: subject
    } do
      # Set debounce to 10ms so the test is fast but we can still observe coalescing
      Portal.Config.put_env_override(:portal, :relay_presence_debounce_ms, 10)

      socket = join_channel(client, subject)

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

    test "defers relays with lat but nil lon", %{
      account: account,
      actor: actor,
      subject: subject
    } do
      subject = %{
        subject
        | context: %{
            subject.context
            | remote_ip_location_lat: 29.69,
              remote_ip_location_lon: -95.90
          }
      }

      client = client_fixture(account: account, actor: actor)

      # Two relays with full coordinates — these fill the 2 available slots
      relay_near_1 = connect_relay(%{lat: 38.0, lon: -97.0})
      relay_near_2 = connect_relay(%{lat: 20.59, lon: -100.39})

      # Relay with lat but nil lon — exercises {_, nil} -> {nil, relay} branch;
      # treated as having no location and deferred behind relays with full coords
      relay_nil_lon = connect_relay(%{lat: 1.0, lon: nil})

      join_channel(client, subject)

      assert_push "init", %{relays: relays}

      relay_ids = Enum.map(relays, & &1.id) |> Enum.uniq()

      assert relay_near_1.id in relay_ids
      assert relay_near_2.id in relay_ids
      refute relay_nil_lon.id in relay_ids
    end
  end

  describe "handle_in/3 no_relays" do
    test "sends relays_presence with 2 selected relays", %{
      client: client,
      subject: subject
    } do
      relay1 = connect_relay(%{lat: 37.0, lon: -120.0})
      relay2 = connect_relay(%{lat: 38.0, lon: -121.0})

      socket = join_channel(client, subject)
      assert_push "init", %{relays: _}

      push(socket, "no_relays", %{})

      assert_push "relays_presence",
                  %{
                    disconnected_ids: [],
                    connected: [relay_view | _] = relays
                  }

      assert length(relays) == 4

      assert %{
               addr: _,
               expires_at: _,
               id: _,
               password: _,
               type: _,
               username: _
             } = relay_view

      relay_ids = Enum.map(relays, & &1.id) |> Enum.uniq() |> Enum.sort()
      assert relay_ids == [relay1.id, relay2.id] |> Enum.sort()
    end

    test "randomizes relays with the same location", %{client: client, subject: subject} do
      subject = %{
        subject
        | context: %{
            subject.context
            | remote_ip_location_lat: 37.0,
              remote_ip_location_lon: -120.0
          }
      }

      for _ <- 1..4, do: connect_relay(%{lat: 37.0, lon: -120.0})
      socket = join_channel(client, subject)
      assert_push "init", %{relays: _}

      selected_ids =
        Enum.reduce(1..20, MapSet.new(), fn _, selected_ids ->
          push(socket, "no_relays", %{})
          assert_push "relays_presence", %{connected: connected}
          MapSet.union(selected_ids, MapSet.new(connected, & &1.id))
        end)

      assert MapSet.size(selected_ids) > 2
    end

    test "sends relays_presence with empty connected when no relays are online", %{
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{relays: []}

      push(socket, "no_relays", %{})

      assert_push "relays_presence",
                  %{
                    disconnected_ids: [],
                    connected: []
                  }
    end

    test "does not select excluded relays", %{client: client, subject: subject} do
      relay1 = connect_relay(%{lat: 37.0, lon: -120.0})
      relay2 = connect_relay(%{lat: 38.0, lon: -121.0})
      relay3 = connect_relay(%{lat: 39.0, lon: -122.0})

      socket = join_channel(client, subject)
      assert_push "init", %{relays: _}

      push(socket, "no_relays", %{"excluded_relay_ids" => [relay1.id]})

      assert_push "relays_presence", %{disconnected_ids: [], connected: relays}

      relay_ids = Enum.map(relays, & &1.id) |> Enum.uniq() |> Enum.sort()
      assert relay_ids == [relay2.id, relay3.id] |> Enum.sort()
    end

    test "sends empty connected when all relays are excluded", %{
      client: client,
      subject: subject
    } do
      relay1 = connect_relay(%{lat: 37.0, lon: -120.0})
      relay2 = connect_relay(%{lat: 38.0, lon: -121.0})

      socket = join_channel(client, subject)
      assert_push "init", %{relays: _}

      push(socket, "no_relays", %{"excluded_relay_ids" => [relay1.id, relay2.id]})

      assert_push "relays_presence", %{disconnected_ids: [], connected: []}
    end

    test "excludes nothing when excluded_relay_ids is missing, null or empty", %{
      client: client,
      subject: subject
    } do
      relay1 = connect_relay(%{lat: 37.0, lon: -120.0})
      relay2 = connect_relay(%{lat: 38.0, lon: -121.0})

      socket = join_channel(client, subject)
      assert_push "init", %{relays: _}

      for payload <- [%{}, %{"excluded_relay_ids" => nil}, %{"excluded_relay_ids" => []}] do
        push(socket, "no_relays", payload)

        assert_push "relays_presence", %{disconnected_ids: [], connected: relays}

        relay_ids = Enum.map(relays, & &1.id) |> Enum.uniq() |> Enum.sort()
        assert relay_ids == [relay1.id, relay2.id] |> Enum.sort()
      end
    end

    test "ignores invalid excluded_relay_ids", %{client: client, subject: subject} do
      relay1 = connect_relay(%{lat: 37.0, lon: -120.0})
      relay2 = connect_relay(%{lat: 38.0, lon: -121.0})

      socket = join_channel(client, subject)
      assert_push "init", %{relays: _}

      push(socket, "no_relays", %{"excluded_relay_ids" => relay1.id})

      assert_push "relays_presence", %{disconnected_ids: [], connected: relays}
      relay_ids = Enum.map(relays, & &1.id) |> Enum.uniq() |> Enum.sort()
      assert relay_ids == [relay1.id, relay2.id] |> Enum.sort()

      push(socket, "no_relays", %{
        "excluded_relay_ids" => ["not-a-uuid", 42, nil, %{"id" => relay2.id}, relay1.id]
      })

      assert_push "relays_presence", %{disconnected_ids: [], connected: relays}
      assert relays |> Enum.map(& &1.id) |> Enum.uniq() == [relay2.id]
    end
  end
end
