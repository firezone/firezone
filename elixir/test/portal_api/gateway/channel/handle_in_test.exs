defmodule PortalAPI.Gateway.Channel.HandleInTest do
  use PortalAPI.Gateway.ChannelCase, async: true

  describe "handle_in/3" do
    test "for unknown messages it doesn't crash", %{gateway: gateway, site: site, token: token} do
      socket = join_channel(gateway, site, token)
      assert_push "init", %{relays: _}

      ref = push(socket, "unknown_message", %{})
      assert_reply ref, :error, %{reason: :unknown_message}
    end

    test "no_relays sends relays_presence with 2 selected relays", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      relay1 = relay_fixture(%{lat: 37.0, lon: -120.0})
      :ok = Portal.Presence.Relays.connect(relay1)

      relay2 = relay_fixture(%{lat: 38.0, lon: -121.0})
      :ok = Portal.Presence.Relays.connect(relay2)

      socket = join_channel(gateway, site, token)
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

    test "no_relays randomizes relays with the same location", %{
      account: account,
      site: site,
      token: token
    } do
      gateway =
        gateway_fixture(
          account: account,
          site: site,
          last_seen_remote_ip_location_lat: 37.0,
          last_seen_remote_ip_location_lon: -120.0
        )

      relays =
        for _ <- 1..4 do
          relay = relay_fixture(%{lat: 37.0, lon: -120.0})
          :ok = Portal.Presence.Relays.connect(relay)
          relay
        end

      socket = join_channel(gateway, site, token)
      assert_push "init", %{relays: _}

      selected_ids =
        Enum.reduce(1..20, MapSet.new(), fn _, selected_ids ->
          push(socket, "no_relays", %{})
          assert_push "relays_presence", %{connected: connected}
          MapSet.union(selected_ids, MapSet.new(connected, & &1.id))
        end)

      assert MapSet.size(selected_ids) > 2
      assert Enum.any?(relays, &MapSet.member?(selected_ids, &1.id))
    end

    test "no_relays sends relays_presence with empty connected when no relays are online", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", %{relays: []}

      push(socket, "no_relays", %{})

      assert_push "relays_presence",
                  %{
                    disconnected_ids: [],
                    connected: []
                  }
    end

    test "no_relays does not select excluded relays", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      relay1 = connect_relay(%{lat: 37.0, lon: -120.0})
      relay2 = connect_relay(%{lat: 38.0, lon: -121.0})
      relay3 = connect_relay(%{lat: 39.0, lon: -122.0})

      socket = join_channel(gateway, site, token)
      assert_push "init", %{relays: _}

      push(socket, "no_relays", %{"excluded_relay_ids" => [relay1.id]})

      assert_push "relays_presence", %{disconnected_ids: [], connected: relays}

      relay_ids = Enum.map(relays, & &1.id) |> Enum.uniq() |> Enum.sort()
      assert relay_ids == [relay2.id, relay3.id] |> Enum.sort()
    end

    test "no_relays sends empty connected when all relays are excluded", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      relay1 = connect_relay(%{lat: 37.0, lon: -120.0})
      relay2 = connect_relay(%{lat: 38.0, lon: -121.0})

      socket = join_channel(gateway, site, token)
      assert_push "init", %{relays: _}

      push(socket, "no_relays", %{"excluded_relay_ids" => [relay1.id, relay2.id]})

      assert_push "relays_presence", %{disconnected_ids: [], connected: []}
    end

    test "no_relays excludes nothing when excluded_relay_ids is missing, null or empty", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      relay1 = connect_relay(%{lat: 37.0, lon: -120.0})
      relay2 = connect_relay(%{lat: 38.0, lon: -121.0})

      socket = join_channel(gateway, site, token)
      assert_push "init", %{relays: _}

      for payload <- [%{}, %{"excluded_relay_ids" => nil}, %{"excluded_relay_ids" => []}] do
        push(socket, "no_relays", payload)

        assert_push "relays_presence", %{disconnected_ids: [], connected: relays}

        relay_ids = Enum.map(relays, & &1.id) |> Enum.uniq() |> Enum.sort()
        assert relay_ids == [relay1.id, relay2.id] |> Enum.sort()
      end
    end

    test "no_relays ignores invalid excluded_relay_ids", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      relay1 = connect_relay(%{lat: 37.0, lon: -120.0})
      relay2 = connect_relay(%{lat: 38.0, lon: -121.0})

      socket = join_channel(gateway, site, token)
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

    test "flow_authorized forwards reply to the client channel", %{
      client: client,
      account: account,
      actor: actor,
      resource: resource,
      gateway: gateway,
      site: site,
      token: token,
      subject: subject,
      group: group
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", %{relays: _}

      policy_authorization =
        policy_authorization_fixture(
          account: account,
          actor: actor,
          client: client,
          resource: resource,
          group: group
        )

      channel_pid = self()
      socket_ref = make_ref()
      expires_at = DateTime.utc_now() |> DateTime.add(30, :second)
      preshared_key = "PSK"
      public_key = Portal.DeviceFixtures.generate_public_key()
      site_id = gateway.site.id
      gateway_id = gateway.id
      gateway_public_key = gateway.public_key
      gateway_ipv4 = gateway.ipv4
      gateway_ipv6 = gateway.ipv6
      resource_id = resource.id

      ice_credentials = %{
        initiator: %{username: "A", password: "B"},
        receiver: %{username: "C", password: "D"}
      }

      send(
        socket.channel_pid,
        {:authorize, {channel_pid, socket_ref},
         %{
           initiator: initiator(client, public_key, @test_user_agent),
           subject: PortalAPI.Gateway.Views.Subject.render(subject),
           resource: to_cache(resource),
           policy_authorization_id: policy_authorization.id,
           expires_at: expires_at,
           ice_credentials: ice_credentials,
           preshared_key: preshared_key,
           initiator_iceless_capable: false,
           responder_token: nil
         }}
      )

      assert_push "authorize_flow", %{ref: ref}
      push_ref = push(socket, "flow_authorized", %{"ref" => ref})

      assert_reply push_ref, :ok

      assert_receive {:authorized, ^socket_ref,
                      %{
                        receiver_id: ^gateway_id,
                        resource_id: ^resource_id,
                        site_id: ^site_id,
                        public_key: ^gateway_public_key,
                        ipv4: ^gateway_ipv4,
                        ipv6: ^gateway_ipv6,
                        preshared_key: ^preshared_key,
                        ice_credentials: ^ice_credentials
                      }}
    end

    test "create_authorization intersects gateway and client snownet capabilities", %{
      client: client,
      account: account,
      actor: actor,
      resource: resource,
      gateway: gateway,
      site: site,
      token: token,
      subject: subject,
      group: group
    } do
      update_account(account, %{features: %{iceless: true}})

      socket = join_channel(gateway, site, token)
      assert_push "init", %{relays: _}

      # Gateway advertises iceless capability via the dedicated channel message.
      push(socket, "set_snownet_capabilities", %{"iceless" => true})

      policy_authorization =
        policy_authorization_fixture(
          account: account,
          actor: actor,
          client: client,
          resource: resource,
          group: group
        )

      channel_pid = self()
      socket_ref = make_ref()
      expires_at = DateTime.utc_now() |> DateTime.add(30, :second)
      preshared_key = "PSK"
      public_key = Portal.DeviceFixtures.generate_public_key()

      ice_credentials = %{
        initiator: %{username: "A", password: "B"},
        receiver: %{username: "C", password: "D"}
      }

      # Both sides advertise iceless → negotiated set is iceless: true.
      send(
        socket.channel_pid,
        {:authorize, {channel_pid, socket_ref},
         %{
           initiator: initiator(client, public_key, @test_user_agent),
           subject: PortalAPI.Gateway.Views.Subject.render(subject),
           resource: to_cache(resource),
           policy_authorization_id: policy_authorization.id,
           expires_at: expires_at,
           ice_credentials: ice_credentials,
           preshared_key: preshared_key,
           initiator_iceless_capable: true,
           responder_token: nil
         }}
      )

      assert_push "authorize_flow", %{
        ref: ref,
        use_iceless: true
      }

      push_ref = push(socket, "flow_authorized", %{"ref" => ref})
      assert_reply push_ref, :ok

      assert_receive {:authorized, ^socket_ref, %{use_iceless: use_iceless}}
      assert use_iceless == true
    end

    test "create_authorization with mismatched iceless flag intersects to false", %{
      client: client,
      account: account,
      actor: actor,
      resource: resource,
      gateway: gateway,
      site: site,
      token: token,
      subject: subject,
      group: group
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", %{relays: _}

      # Gateway is iceless-capable; client isn't.
      push(socket, "set_snownet_capabilities", %{"iceless" => true})

      policy_authorization =
        policy_authorization_fixture(
          account: account,
          actor: actor,
          client: client,
          resource: resource,
          group: group
        )

      channel_pid = self()
      socket_ref = make_ref()
      expires_at = DateTime.utc_now() |> DateTime.add(30, :second)
      preshared_key = "PSK"
      public_key = Portal.DeviceFixtures.generate_public_key()

      ice_credentials = %{
        initiator: %{username: "A", password: "B"},
        receiver: %{username: "C", password: "D"}
      }

      send(
        socket.channel_pid,
        {:authorize, {channel_pid, socket_ref},
         %{
           initiator: initiator(client, public_key, @test_user_agent),
           subject: PortalAPI.Gateway.Views.Subject.render(subject),
           resource: to_cache(resource),
           policy_authorization_id: policy_authorization.id,
           expires_at: expires_at,
           ice_credentials: ice_credentials,
           preshared_key: preshared_key,
           initiator_iceless_capable: false,
           responder_token: nil
         }}
      )

      assert_push "authorize_flow", %{
        ref: _,
        use_iceless: false
      }
    end

    test "create_authorization does not use iceless when account feature flag is disabled", %{
      client: client,
      account: account,
      actor: actor,
      resource: resource,
      gateway: gateway,
      site: site,
      token: token,
      subject: subject,
      group: group
    } do
      update_account(account, %{features: %{iceless: false}})

      socket = join_channel(gateway, site, token)
      assert_push "init", %{relays: _}

      # Both peers are iceless-capable, but the account flag is off → no iceless.
      push(socket, "set_snownet_capabilities", %{"iceless" => true})

      policy_authorization =
        policy_authorization_fixture(
          account: account,
          actor: actor,
          client: client,
          resource: resource,
          group: group
        )

      channel_pid = self()
      socket_ref = make_ref()
      expires_at = DateTime.utc_now() |> DateTime.add(30, :second)
      preshared_key = "PSK"
      public_key = Portal.DeviceFixtures.generate_public_key()

      ice_credentials = %{
        initiator: %{username: "A", password: "B"},
        receiver: %{username: "C", password: "D"}
      }

      send(
        socket.channel_pid,
        {:authorize, {channel_pid, socket_ref},
         %{
           initiator: initiator(client, public_key, @test_user_agent),
           subject: PortalAPI.Gateway.Views.Subject.render(subject),
           resource: to_cache(resource),
           policy_authorization_id: policy_authorization.id,
           expires_at: expires_at,
           ice_credentials: ice_credentials,
           preshared_key: preshared_key,
           initiator_iceless_capable: true,
           responder_token: nil
         }}
      )

      assert_push "authorize_flow", %{
        ref: _,
        use_iceless: false
      }
    end

    test "create_authorization intersects path_mtu capability without an account flag", %{
      client: client,
      account: account,
      actor: actor,
      resource: resource,
      gateway: gateway,
      site: site,
      token: token,
      subject: subject,
      group: group
    } do
      update_account(account, %{features: %{iceless: false}})

      socket = join_channel(gateway, site, token)
      assert_push "init", %{relays: _}

      push(socket, "set_snownet_capabilities", %{"path_mtu" => true})

      for initiator_capable <- [true, false] do
        policy_authorization =
          policy_authorization_fixture(
            account: account,
            actor: actor,
            client: client,
            resource: resource,
            group: group
          )

        socket_ref = make_ref()

        send(
          socket.channel_pid,
          {:authorize, {self(), socket_ref},
           %{
             initiator:
               initiator(client, Portal.DeviceFixtures.generate_public_key(), @test_user_agent),
             subject: PortalAPI.Gateway.Views.Subject.render(subject),
             resource: to_cache(resource),
             policy_authorization_id: policy_authorization.id,
             expires_at: DateTime.utc_now() |> DateTime.add(30, :second),
             ice_credentials: %{
               initiator: %{username: "A", password: "B"},
               receiver: %{username: "C", password: "D"}
             },
             preshared_key: "PSK",
             initiator_iceless_capable: false,
             initiator_path_mtu_capable: initiator_capable,
             responder_token: nil
           }}
        )

        assert_push "authorize_flow", %{
          ref: ref,
          use_iceless: false,
          measure_path_mtu: measure_path_mtu
        }

        assert measure_path_mtu == initiator_capable

        push_ref = push(socket, "flow_authorized", %{"ref" => ref})
        assert_reply push_ref, :ok

        assert_receive {:authorized, ^socket_ref, %{measure_path_mtu: ^initiator_capable}}
      end
    end

    test "create_authorization reports iceless inputs separately via telemetry", %{
      client: client,
      account: account,
      actor: actor,
      resource: resource,
      gateway: gateway,
      site: site,
      token: token,
      subject: subject,
      group: group
    } do
      update_account(account, %{features: %{iceless: false}})

      test_pid = self()
      handler_id = "test-authorization-granted-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:portal, :authorization, :granted],
        fn _event, _measurements, metadata, _config ->
          send(test_pid, {:authorization_granted, self(), metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      socket = join_channel(gateway, site, token)
      assert_push "init", %{relays: _}

      # Both peers are iceless-capable, only the account flag holds them back.
      push(socket, "set_snownet_capabilities", %{"iceless" => true})

      policy_authorization =
        policy_authorization_fixture(
          account: account,
          actor: actor,
          client: client,
          resource: resource,
          group: group
        )

      expires_at = DateTime.utc_now() |> DateTime.add(30, :second)
      preshared_key = "PSK"
      public_key = Portal.DeviceFixtures.generate_public_key()

      ice_credentials = %{
        initiator: %{username: "A", password: "B"},
        receiver: %{username: "C", password: "D"}
      }

      send(
        socket.channel_pid,
        {:authorize, {self(), make_ref()},
         %{
           initiator: initiator(client, public_key, @test_user_agent),
           subject: PortalAPI.Gateway.Views.Subject.render(subject),
           resource: to_cache(resource),
           policy_authorization_id: policy_authorization.id,
           expires_at: expires_at,
           ice_credentials: ice_credentials,
           preshared_key: preshared_key,
           initiator_iceless_capable: true,
           responder_token: nil
         }}
      )

      assert_push "authorize_flow", %{use_iceless: false}

      # The handler runs in the emitting channel, so match on its pid to ignore
      # events from other tests sharing the globally attached handler.
      gateway_channel_pid = socket.channel_pid
      assert_receive {:authorization_granted, ^gateway_channel_pid, metadata}

      assert metadata == %{
               receiver: :gateway,
               iceless_feature_enabled: false,
               initiator_iceless_capable: true,
               receiver_iceless_capable: true
             }
    end

    test "use_iceless picks up an account flag toggled on after join", %{
      client: client,
      account: account,
      actor: actor,
      resource: resource,
      gateway: gateway,
      site: site,
      token: token,
      subject: subject,
      group: group
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", %{relays: _}

      push(socket, "set_snownet_capabilities", %{"iceless" => true})

      updated_account = %{account | features: %{account.features | iceless: true}}

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :update,
        old_struct: account,
        struct: updated_account
      })

      :sys.get_state(socket.channel_pid)

      policy_authorization =
        policy_authorization_fixture(
          account: account,
          actor: actor,
          client: client,
          resource: resource,
          group: group
        )

      channel_pid = self()
      socket_ref = make_ref()
      expires_at = DateTime.utc_now() |> DateTime.add(30, :second)
      preshared_key = "PSK"
      public_key = Portal.DeviceFixtures.generate_public_key()

      ice_credentials = %{
        initiator: %{username: "A", password: "B"},
        receiver: %{username: "C", password: "D"}
      }

      send(
        socket.channel_pid,
        {:authorize, {channel_pid, socket_ref},
         %{
           initiator: initiator(client, public_key, @test_user_agent),
           subject: PortalAPI.Gateway.Views.Subject.render(subject),
           resource: to_cache(resource),
           policy_authorization_id: policy_authorization.id,
           expires_at: expires_at,
           ice_credentials: ice_credentials,
           preshared_key: preshared_key,
           initiator_iceless_capable: true,
           responder_token: nil
         }}
      )

      assert_push "authorize_flow", %{
        ref: _,
        use_iceless: true
      }
    end

    test "flow_authorized pushes an error when ref is invalid", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", %{relays: _}

      push_ref =
        push(socket, "flow_authorized", %{
          "ref" => "foo"
        })

      assert_reply push_ref, :error, %{reason: :invalid_ref}
    end

    test "flow_authorized accepts a ref only from the gateway it was issued to", %{
      account: account,
      client: client,
      subject: subject,
      resource: resource,
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", %{relays: _}

      send_authorize(socket, client, subject, resource, Ecto.UUID.generate())
      assert_push "authorize_flow", %{ref: ref}

      other_gateway = fetch_device!(gateway_fixture(account: account, site: site))
      other_token = gateway_token_fixture(site: site, account: account)
      other_socket = join_channel(other_gateway, site, other_token)
      assert_push "init", %{relays: _}

      push_ref = push(other_socket, "flow_authorized", %{"ref" => ref})
      assert_reply push_ref, :error, %{reason: :invalid_ref}
      refute_received {:authorized, _, _}

      push_ref = push(socket, "flow_authorized", %{"ref" => ref})
      assert_reply push_ref, :ok
      assert_receive {:authorized, _, %{receiver_id: gateway_id}}
      assert gateway_id == gateway.id
    end

    test "flow_authorized does not accept an old ref", %{
      client: client,
      subject: subject,
      resource: resource,
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", %{relays: _}

      send_authorize(socket, client, subject, resource, Ecto.UUID.generate())
      assert_push "authorize_flow", %{ref: ref}

      key_base = PortalAPI.Endpoint.config(:secret_key_base)
      salt = "gateway_authorization_ref"
      {:ok, data} = Plug.Crypto.verify(key_base, salt, ref, max_age: :infinity)
      signed_at = System.system_time(:second) - 120
      old_ref = Plug.Crypto.sign(key_base, salt, data, signed_at: signed_at)

      push_ref = push(socket, "flow_authorized", %{"ref" => old_ref})
      assert_reply push_ref, :error, %{reason: :invalid_ref}
      refute_received {:authorized, _, _}
    end

    test "authorization_created accepts the renamed acknowledgement", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token, channel: PortalAPI.Gateway.V2.Channel)
      assert_push "init", _init_payload

      push_ref = push(socket, "authorization_created", %{"ref" => "invalid"})

      assert_reply push_ref, :error, %{reason: :invalid_ref}
    end

    test "connection ready forwards RFC session description to the client channel", %{
      client: client,
      account: account,
      actor: actor,
      resource: resource,
      relay: relay,
      gateway: gateway,
      site: site,
      token: token,
      group: group
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", %{relays: _}

      policy_authorization =
        policy_authorization_fixture(
          account: account,
          actor: actor,
          client: client,
          resource: resource,
          group: group
        )

      channel_pid = self()
      socket_ref = make_ref()
      expires_at = DateTime.utc_now() |> DateTime.add(30, :second)
      preshared_key = "PSK"
      public_key = Portal.DeviceFixtures.generate_public_key()
      gateway_public_key = gateway.public_key
      payload = "RTC_SD"

      :ok = Portal.Presence.Relays.connect(relay)

      send(
        socket.channel_pid,
        {:request_connection, {channel_pid, socket_ref},
         %{
           client:
             PortalAPI.Gateway.Views.Client.render_legacy(
               client,
               public_key,
               payload,
               preshared_key
             ),
           resource: to_cache(resource),
           policy_authorization_id: policy_authorization.id,
           authorization_expires_at: expires_at
         }}
      )

      assert_push "request_connection", %{
        ref: ref,
        client: %{
          peer: peer,
          id: client_id
        },
        resource: re,
        expires_at: ex
      }

      assert is_binary(ref)
      assert client_id == client.id
      assert peer.ipv4 == client.ipv4
      assert peer.ipv6 == client.ipv6
      assert peer.public_key == public_key
      assert peer.persistent_keepalive == 25
      assert peer.preshared_key == preshared_key
      assert re.id == resource.id
      assert DateTime.from_unix!(ex) == DateTime.truncate(expires_at, :second)

      push_ref =
        push(socket, "connection_ready", %{
          "ref" => ref,
          "gateway_payload" => payload
        })

      assert_reply push_ref, :ok
      assert_receive {:connect, ^socket_ref, rid_bytes, ^gateway_public_key, ^payload}
      assert Ecto.UUID.load!(rid_bytes) == resource.id
    end

    test "connection_ready pushes an error when ref is invalid", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", %{relays: _}

      push_ref =
        push(socket, "connection_ready", %{
          "ref" => "foo",
          "gateway_payload" => "bar"
        })

      assert_reply push_ref, :error, %{reason: :invalid_ref}
    end

    test "broadcast ice candidates does nothing when gateways list is empty", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", %{relays: _}

      candidates = ["foo", "bar"]

      attrs = %{
        "candidates" => candidates,
        "client_ids" => []
      }

      push(socket, "broadcast_ice_candidates", attrs)
      refute_receive {:ice_candidates, %{type: :gateway, id: _client_id}, _candidates}
    end

    test "broadcasts :ice_candidates message to the target gateway", %{
      client: client,
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", %{relays: _}

      candidates = ["foo", "bar"]

      attrs = %{
        "candidates" => candidates,
        "client_ids" => [client.id]
      }

      :ok = PG.register(client.id)
      put_authorized_client(socket, client.id)

      push(socket, "broadcast_ice_candidates", attrs)

      assert_receive {:ice_candidates, %{type: :gateway, id: gateway_id}, ^candidates}

      assert gateway.id == gateway_id
    end

    test "broadcast_ice_candidates skips clients without an authorization", %{
      client: client,
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", %{relays: _}

      other_client = client_fixture() |> fetch_device!()
      :ok = PG.register(client.id)
      :ok = PG.register(other_client.id)

      push(socket, "broadcast_ice_candidates", %{
        "candidates" => ["foo"],
        "client_ids" => [client.id, other_client.id]
      })

      refute_receive {:ice_candidates, %{type: :gateway, id: _gateway_id}, _candidates}
    end

    test "broadcast_invalidated_ice_candidates does nothing when gateways list is empty", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", %{relays: _}

      candidates = ["foo", "bar"]

      attrs = %{
        "candidates" => candidates,
        "client_ids" => []
      }

      push(socket, "broadcast_invalidated_ice_candidates", attrs)
      refute_receive {:invalidate_ice_candidates, %{type: :gateway, id: _gateway_id}, _candidates}
    end

    test "broadcasts :invalidate_ice_candidates message to all gateways", %{
      client: client,
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", %{relays: _}

      candidates = ["foo", "bar"]

      attrs = %{
        "candidates" => candidates,
        "client_ids" => [client.id]
      }

      :ok = PG.register(client.id)
      put_authorized_client(socket, client.id)

      push(socket, "broadcast_invalidated_ice_candidates", attrs)

      assert_receive {:invalidate_ice_candidates, %{type: :gateway, id: gateway_id}, ^candidates}

      assert gateway.id == gateway_id
    end

    test "broadcast_invalidated_ice_candidates skips clients without an authorization", %{
      client: client,
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", %{relays: _}

      other_client = client_fixture() |> fetch_device!()
      :ok = PG.register(client.id)
      :ok = PG.register(other_client.id)

      push(socket, "broadcast_invalidated_ice_candidates", %{
        "candidates" => ["foo"],
        "client_ids" => [client.id, other_client.id]
      })

      refute_receive {:invalidate_ice_candidates, %{type: :gateway, id: _gateway_id}, _candidates}
    end
  end
end
