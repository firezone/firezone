defmodule PortalAPI.Client.Channel.ICECandidatesTest do
  use PortalAPI.Client.ChannelCase, async: true

  describe "handle_info/2 ice candidates" do
    test "pushes candidates from a gateway", %{client: client, gateway: gateway, subject: subject} do
      socket = join_channel(client, subject)
      assert_push "init", _

      for tag <- [:ice_candidates, :invalidate_ice_candidates] do
        send(socket.channel_pid, {tag, %{id: gateway.id, type: :gateway}, ["cand1"]})

        event = Atom.to_string(tag)
        assert_push ^event, payload
        assert payload == %{gateway_id: gateway.id, candidates: ["cand1"]}
      end
    end

    test "names candidates from a gateway after the gateway from version 4", %{
      client: client,
      gateway: gateway,
      subject: subject
    } do
      socket = join_channel(client, subject, channel: PortalAPI.Client.V4.Channel)
      assert_push "init", _

      send(socket.channel_pid, {:ice_candidates, %{id: gateway.id, type: :gateway}, ["cand1"]})
      assert_push "gateway_ice_candidates", %{gateway_id: _, candidates: ["cand1"]}

      send(
        socket.channel_pid,
        {:invalidate_ice_candidates, %{id: gateway.id, type: :gateway}, ["cand1"]}
      )

      assert_push "invalidate_gateway_ice_candidates", %{gateway_id: _, candidates: ["cand1"]}
    end

    test "pushes candidates from a client", %{client: client, subject: subject} do
      socket = join_channel(client, subject)
      assert_push "init", _
      source_client_id = Ecto.UUID.generate()

      send(
        socket.channel_pid,
        {:ice_candidates, %{id: source_client_id, type: :client}, ["cand1"]}
      )

      assert_push "client_ice_candidates", payload
      assert payload == %{client_id: source_client_id, candidates: ["cand1"]}

      send(
        socket.channel_pid,
        {:invalidate_ice_candidates, %{id: source_client_id, type: :client}, ["cand1"]}
      )

      assert_push "invalidate_client_ice_candidates", payload
      assert payload == %{client_id: source_client_id, candidates: ["cand1"]}
    end
  end

  describe "handle_in/3 new_gateway_ice_candidates" do
    test "forwards ice candidates to the gateway via PG", %{
      account: account,
      client: client,
      gateway: gateway,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _
      candidates = ["cand1", "cand2"]

      gateway = Repo.preload(gateway, :site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)
      :ok = PG.register(gateway.id)

      push(socket, "new_gateway_ice_candidates", %{
        "candidates" => candidates,
        "gateway_id" => gateway.id
      })

      assert_receive {:ice_candidates, %{type: :client, id: client_id}, ^candidates}
      assert client_id == client.id
    end
  end

  describe "handle_in/3 invalidate_gateway_ice_candidates" do
    test "forwards ice candidate invalidations to the gateway via PG", %{
      account: account,
      client: client,
      gateway: gateway,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _
      candidates = ["cand1", "cand2"]

      gateway = Repo.preload(gateway, :site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)
      :ok = PG.register(gateway.id)

      push(socket, "invalidate_gateway_ice_candidates", %{
        "candidates" => candidates,
        "gateway_id" => gateway.id
      })

      assert_receive {:invalidate_ice_candidates, %{type: :client, id: client_id}, ^candidates}

      assert client_id == client.id
    end
  end

  describe "handle_in/3 new_client_ice_candidates" do
    test "forwards ice candidates to target client", %{
      account: account,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _
      candidates = ["cand1", "cand2"]

      target_actor = actor_fixture(account: account)
      target_client = client_fixture(account: account, actor: target_actor) |> fetch_device!()

      :ok = PG.register(target_client.id)
      put_inbound_authorization(socket, target_client.id)

      push(socket, "new_client_ice_candidates", %{
        "candidates" => candidates,
        "client_id" => target_client.id
      })

      assert_receive {:ice_candidates, %{type: :client, id: sending_client_id}, ^candidates}
      assert sending_client_id == client.id
    end

    test "does nothing when target client is offline", %{
      account: account,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _

      target_actor = actor_fixture(account: account)
      target_client = client_fixture(account: account, actor: target_actor) |> fetch_device!()
      # Do NOT PG.register target_client.id

      push(socket, "new_client_ice_candidates", %{
        "candidates" => ["cand1"],
        "client_id" => target_client.id
      })

      refute_receive {:ice_candidates, %{type: :client, id: _}, _}
    end

    test "does not forward to an online client without an authorization", %{
      account: account,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _

      target_client = client_fixture(account: account) |> fetch_device!()
      :ok = PG.register(target_client.id)

      push(socket, "new_client_ice_candidates", %{
        "candidates" => ["cand1"],
        "client_id" => target_client.id
      })

      refute_receive {:ice_candidates, %{type: :client, id: _}, _}
    end

    test "does not forward to a client in another account", %{
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _

      other_client = client_fixture() |> fetch_device!()
      :ok = PG.register(other_client.id)

      push(socket, "new_client_ice_candidates", %{
        "candidates" => ["cand1"],
        "client_id" => other_client.id
      })

      refute_receive {:ice_candidates, %{type: :client, id: _}, _}
    end

    test "drops oversized candidates and caps the count", %{
      account: account,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _

      target_client = client_fixture(account: account) |> fetch_device!()
      :ok = PG.register(target_client.id)
      put_inbound_authorization(socket, target_client.id)

      valid = for i <- 1..70, do: "cand#{i}"
      oversized = String.duplicate("a", 513)
      test_pid = self()
      handler_id = "test-ice-candidates-dropped-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:portal, :ice_candidates, :dropped],
        fn _event, measurements, metadata, _config ->
          send(test_pid, {:ice_candidates_dropped, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      push(socket, "new_client_ice_candidates", %{
        "candidates" => [oversized, 1 | valid],
        "client_id" => target_client.id
      })

      assert_receive {:ice_candidates, %{type: :client, id: _sending_client_id}, candidates}
      assert candidates == Enum.take(valid, 64)

      assert_receive {:ice_candidates_dropped, %{count: 1},
                      %{sender: :client, reason: :oversized}}

      assert_receive {:ice_candidates_dropped, %{count: 1}, %{sender: :client, reason: :invalid}}

      assert_receive {:ice_candidates_dropped, %{count: 6},
                      %{sender: :client, reason: :over_limit}}
    end
  end

  describe "handle_in/3 invalidate_client_ice_candidates" do
    test "forwards invalidations to target client when c2c is enabled", %{
      account: account,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _
      candidates = ["cand1", "cand2"]

      target_actor = actor_fixture(account: account)
      target_client = client_fixture(account: account, actor: target_actor) |> fetch_device!()
      :ok = PG.register(target_client.id)

      put_outbound_authorization(
        socket,
        outbound_policy_authorization(account, client, target_client.id)
      )

      push(socket, "invalidate_client_ice_candidates", %{
        "candidates" => candidates,
        "client_id" => target_client.id
      })

      assert_receive {:invalidate_ice_candidates, %{type: :client, id: sending_client_id},
                      ^candidates}

      assert sending_client_id == client.id
    end

    test "pushes client_ice_candidate_error :offline when target client is not in PG", %{
      account: account,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _

      target_actor = actor_fixture(account: account)
      target_client = client_fixture(account: account, actor: target_actor) |> fetch_device!()
      # Do NOT PG.register target_client.id
      target_client_id = target_client.id
      put_inbound_authorization(socket, target_client_id)

      push(socket, "invalidate_client_ice_candidates", %{
        "candidates" => ["cand1"],
        "client_id" => target_client_id
      })

      assert_push "client_ice_candidate_error", %{
        client_id: ^target_client_id,
        reason: :offline
      }
    end

    test "reports an online client in another account as offline", %{
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _

      other_client = client_fixture() |> fetch_device!()
      other_client_id = other_client.id
      :ok = PG.register(other_client_id)

      push(socket, "invalidate_client_ice_candidates", %{
        "candidates" => ["cand1"],
        "client_id" => other_client_id
      })

      assert_push "client_ice_candidate_error", %{
        client_id: ^other_client_id,
        reason: :offline
      }

      refute_receive {:invalidate_ice_candidates, %{type: :client, id: _}, _}
    end

    test "stops forwarding after the outbound authorization is deleted", %{
      account: account,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _

      target_client = client_fixture(account: account) |> fetch_device!()
      :ok = PG.register(target_client.id)
      pa = outbound_policy_authorization(account, client, target_client.id)
      put_outbound_authorization(socket, pa)

      send(socket.channel_pid, %Changes.Change{lsn: 100, op: :delete, old_struct: pa})

      push(socket, "new_client_ice_candidates", %{
        "candidates" => ["cand1"],
        "client_id" => target_client.id
      })

      refute_receive {:ice_candidates, %{type: :client, id: _}, _}
    end

    test "keeps forwarding when a superseded outbound authorization is deleted", %{
      account: account,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _

      target_client = client_fixture(account: account) |> fetch_device!()
      :ok = PG.register(target_client.id)
      old_pa = outbound_policy_authorization(account, client, target_client.id)
      put_outbound_authorization(socket, old_pa)
      put_outbound_authorization(socket, %{old_pa | id: Ecto.UUID.generate()})

      send(socket.channel_pid, %Changes.Change{lsn: 100, op: :delete, old_struct: old_pa})

      push(socket, "new_client_ice_candidates", %{
        "candidates" => ["cand1"],
        "client_id" => target_client.id
      })

      client_id = client.id
      assert_receive {:ice_candidates, %{type: :client, id: ^client_id}, ["cand1"]}
    end

    test "stops forwarding after the outbound authorization fails to persist", %{
      account: account,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _

      target_client = client_fixture(account: account) |> fetch_device!()
      :ok = PG.register(target_client.id)
      pa = outbound_policy_authorization(account, client, target_client.id)
      put_outbound_authorization(socket, pa)

      send(socket.channel_pid, {:outbound_authorization_failed, pa})

      push(socket, "new_client_ice_candidates", %{
        "candidates" => ["cand1"],
        "client_id" => target_client.id
      })

      refute_receive {:ice_candidates, %{type: :client, id: _}, _}
    end

    test "forwards to a client with an outbound authorization hydrated on join", %{
      account: account,
      client: client,
      subject: subject
    } do
      target_client = client_fixture(account: account) |> fetch_device!()

      Portal.PolicyAuthorizationFixtures.policy_authorization_fixture(
        account: account,
        actor: subject.actor,
        client: client,
        gateway: target_client
      )

      :ok = PG.register(target_client.id)

      socket = join_channel(client, subject)
      assert_push "init", _

      push(socket, "new_client_ice_candidates", %{
        "candidates" => ["cand1"],
        "client_id" => target_client.id
      })

      client_id = client.id
      assert_receive {:ice_candidates, %{type: :client, id: ^client_id}, ["cand1"]}
    end

    test "stops forwarding after the outbound authorization expires and is pruned", %{
      account: account,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _

      target_client = client_fixture(account: account) |> fetch_device!()
      :ok = PG.register(target_client.id)
      pa = outbound_policy_authorization(account, client, target_client.id)

      put_outbound_authorization(socket, %{
        pa
        | expires_at: DateTime.add(DateTime.utc_now(), -1, :second)
      })

      send(socket.channel_pid, :prune_authorizations_cache)

      push(socket, "new_client_ice_candidates", %{
        "candidates" => ["cand1"],
        "client_id" => target_client.id
      })

      refute_receive {:ice_candidates, %{type: :client, id: _}, _}
    end

    test "stops forwarding to the initiator after the inbound authorization is deleted", %{
      account: account,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _

      initiating_client = client_fixture(account: account) |> fetch_device!()
      initiating_client_id = initiating_client.id
      :ok = PG.register(initiating_client_id)

      pa = %Portal.PolicyAuthorization{
        id: Ecto.UUID.generate(),
        account_id: account.id,
        initiating_device_id: initiating_client_id,
        receiving_device_id: client.id,
        resource_id: Ecto.UUID.generate(),
        expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
      }

      put_inbound_authorization(socket, pa)

      push(socket, "new_client_ice_candidates", %{
        "candidates" => ["before-delete"],
        "client_id" => initiating_client_id
      })

      client_id = client.id
      assert_receive {:ice_candidates, %{type: :client, id: ^client_id}, ["before-delete"]}

      send(socket.channel_pid, %Changes.Change{lsn: 100, op: :delete, old_struct: pa})
      assert_push "reject_access", %{client_id: ^initiating_client_id}

      push(socket, "new_client_ice_candidates", %{
        "candidates" => ["after-delete"],
        "client_id" => initiating_client_id
      })

      refute_receive {:ice_candidates, %{type: :client, id: _}, _}
    end
  end

  describe "handle_in/3 broadcast_ice_candidates" do
    test "does nothing when gateways list is empty", %{
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      candidates = ["foo", "bar"]

      attrs = %{
        "candidates" => candidates,
        "gateway_ids" => []
      }

      push(socket, "broadcast_ice_candidates", attrs)
      refute_receive {:ice_candidates, %{type: :client, id: _client_id}, _candidates}
    end

    test "broadcasts :ice_candidates message to all gateways", %{
      account: account,
      client: client,
      gateway: gateway,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      candidates = ["foo", "bar"]

      attrs = %{
        "candidates" => candidates,
        "gateway_ids" => [gateway.id]
      }

      gateway = Repo.preload(gateway, :site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)
      PubSub.subscribe(Portal.Sockets.socket_id(gateway_token.id))

      :ok = PG.register(gateway.id)

      push(socket, "broadcast_ice_candidates", attrs)

      assert_receive {:ice_candidates, %{type: :client, id: client_id}, ^candidates}
      assert client.id == client_id
    end

    test "delivers to at most 64 gateways", %{client: client, subject: subject} do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}

      other_ids = for _ <- 1..63, do: Ecto.UUID.generate()
      last_id = Ecto.UUID.generate()
      dropped_id = Ecto.UUID.generate()
      :ok = PG.register(last_id)
      :ok = PG.register(dropped_id)

      push(socket, "broadcast_ice_candidates", %{
        "candidates" => ["foo"],
        "gateway_ids" => other_ids ++ [last_id, dropped_id]
      })

      assert_receive {:ice_candidates, %{type: :client, id: client_id}, ["foo"]}
      assert client_id == client.id
      refute_receive {:ice_candidates, _, _}
    end
  end

  describe "handle_in/3 broadcast_invalidated_ice_candidates" do
    test "does nothing when gateways list is empty", %{
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      candidates = ["foo", "bar"]

      attrs = %{
        "candidates" => candidates,
        "gateway_ids" => []
      }

      push(socket, "broadcast_invalidated_ice_candidates", attrs)
      refute_receive {:invalidate_ice_candidates, %{type: :client, id: _client_id}, _candidates}
    end

    test "broadcasts :invalidate_ice_candidates message to all gateways", %{
      account: account,
      client: client,
      gateway: gateway,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      candidates = ["foo", "bar"]

      attrs = %{
        "candidates" => candidates,
        "gateway_ids" => [gateway.id]
      }

      gateway = Repo.preload(gateway, :site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)
      :ok = PubSub.subscribe(Portal.Sockets.socket_id(gateway_token.id))
      :ok = PG.register(gateway.id)

      push(socket, "broadcast_invalidated_ice_candidates", attrs)

      assert_receive {:invalidate_ice_candidates, %{type: :client, id: client_id}, ^candidates}

      assert client.id == client_id
    end
  end

  describe "handle_info/2 candidate IP reports" do
    test "reports a gateway's candidate IPs to the client's relays", %{
      account: account,
      client: client,
      gateway: gateway,
      global_relay: global_relay,
      subject: subject
    } do
      :ok = Portal.Presence.Relays.connect(global_relay)
      socket = join_channel(client, subject)
      assert_push "init", _
      :ok = PG.register(global_relay.id)
      account_id = account.id

      send(
        socket.channel_pid,
        {:ice_candidates, %{type: :gateway, id: gateway.id},
         ["candidate:1 1 udp 1694498815 203.0.113.5 51000 typ srflx raddr 10.0.0.2 rport 51000"]}
      )

      assert_receive {:candidate_ips, ^account_id, ["203.0.113.5"]}, 200
      assert_push "ice_candidates", _
    end

    test "reports a gateway's candidate IPs from version 4", %{
      account: account,
      client: client,
      gateway: gateway,
      global_relay: global_relay,
      subject: subject
    } do
      :ok = Portal.Presence.Relays.connect(global_relay)
      socket = join_channel(client, subject, channel: PortalAPI.Client.V4.Channel)
      assert_push "init", _
      :ok = PG.register(global_relay.id)
      account_id = account.id

      send(
        socket.channel_pid,
        {:ice_candidates, %{type: :gateway, id: gateway.id},
         ["candidate:1 1 udp 1694498815 203.0.113.5 51000 typ srflx raddr 10.0.0.2 rport 51000"]}
      )

      assert_receive {:candidate_ips, ^account_id, ["203.0.113.5"]}, 200
      assert_push "gateway_ice_candidates", _
    end

    test "reports another client's candidate IPs to the client's relays", %{
      account: account,
      client: client,
      global_relay: global_relay,
      subject: subject
    } do
      :ok = Portal.Presence.Relays.connect(global_relay)
      socket = join_channel(client, subject)
      assert_push "init", _
      :ok = PG.register(global_relay.id)
      account_id = account.id

      send(
        socket.channel_pid,
        {:ice_candidates, %{type: :client, id: Ecto.UUID.generate()},
         ["candidate:1 1 udp 2130706431 203.0.113.5 51000 typ host"]}
      )

      assert_receive {:candidate_ips, ^account_id, ["203.0.113.5"]}, 200
      assert_push "client_ice_candidates", _
    end

    test "reports to every relay the client was given", %{
      account: account,
      client: client,
      gateway: gateway,
      global_relay: first_relay,
      subject: subject
    } do
      :ok = Portal.Presence.Relays.connect(first_relay)
      socket = join_channel(client, subject)
      assert_push "init", _

      second_relay = relay_fixture()
      :ok = Portal.Presence.Relays.connect(second_relay)
      push(socket, "no_relays", %{"excluded_relay_ids" => [first_relay.id]})
      assert_push "relays_presence", _

      :ok = PG.register(first_relay.id)
      :ok = PG.register(second_relay.id)
      account_id = account.id

      send(
        socket.channel_pid,
        {:ice_candidates, %{type: :gateway, id: gateway.id},
         ["candidate:1 1 udp 2130706431 203.0.113.5 51000 typ host"]}
      )

      assert_receive {:candidate_ips, ^account_id, ["203.0.113.5"]}, 200
      assert_receive {:candidate_ips, ^account_id, ["203.0.113.5"]}, 200
    end

    test "does not report IPs of unparsable or invalidated candidates", %{
      account: account,
      client: client,
      gateway: gateway,
      global_relay: global_relay,
      subject: subject
    } do
      :ok = Portal.Presence.Relays.connect(global_relay)
      socket = join_channel(client, subject)
      assert_push "init", _
      :ok = PG.register(global_relay.id)
      account_id = account.id
      candidate = "candidate:1 1 udp 2130706431 203.0.113.5 51000 typ host"

      send(socket.channel_pid, {:ice_candidates, %{type: :gateway, id: gateway.id}, ["foo"]})

      send(
        socket.channel_pid,
        {:invalidate_ice_candidates, %{type: :gateway, id: gateway.id}, [candidate]}
      )

      assert_push "ice_candidates", _
      assert_push "invalidate_ice_candidates", _
      refute_receive {:candidate_ips, ^account_id, _ips}
    end
  end
end
