defmodule PortalAPI.Gateway.Channel.HandleInfoTest do
  use PortalAPI.Gateway.ChannelCase, async: true

  describe "handle_info/2" do
    test "ignores out of order %Change{}", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      send(socket.channel_pid, %Changes.Change{lsn: 100})

      assert %{assigns: %{last_lsn: 100}} = :sys.get_state(socket.channel_pid)

      send(socket.channel_pid, %Changes.Change{lsn: 50})

      assert %{assigns: %{last_lsn: 100}} = :sys.get_state(socket.channel_pid)
    end

    test "applies a transaction that committed after a later-written one", %{
      account: account,
      gateway: gateway,
      site: site,
      token: token,
      client: client,
      resource: resource
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      pa_id = Ecto.UUID.generate()
      expires_at = DateTime.utc_now() |> DateTime.add(3600, :second)

      :sys.replace_state(socket.channel_pid, fn state ->
        cache =
          Cache.Authorizations.put(
            state.assigns.authorizations_cache,
            pa_id,
            client.id,
            resource.id,
            expires_at
          )

        put_in(state.assigns.authorizations_cache, cache)
      end)

      other_group = group_fixture(account: account)

      state =
        %{}
        |> Changes.Consumer.init_state()
        |> Changes.Consumer.on_begin(%Begin{final_lsn: {1, 300}})
        |> Changes.Consumer.on_write(200, :insert, "groups", nil, %{
          "id" => other_group.id,
          "account_id" => account.id,
          "name" => other_group.name
        })

      state
      |> Changes.Consumer.on_begin(%Begin{final_lsn: {1, 400}})
      |> Changes.Consumer.on_write(
        100,
        :delete,
        "policy_authorizations",
        %{
          "id" => pa_id,
          "account_id" => account.id,
          "initiating_device_id" => client.id,
          "receiving_device_id" => gateway.id,
          "resource_id" => resource.id
        },
        nil
      )

      assert_push "reject_access", %{client_id: client_id, resource_id: resource_id}
      assert client_id == client.id
      assert resource_id == resource.id
    end

    test ":prune_cache removes key completely when all policy authorizations are expired", %{
      account: account,
      actor: actor,
      client: client,
      resource: resource,
      gateway: gateway,
      site: site,
      token: token,
      subject: subject,
      group: group
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      expired_policy_authorization =
        policy_authorization_fixture(
          account: account,
          actor: actor,
          client: client,
          resource: resource,
          gateway: gateway,
          group: group
        )

      expired_expiration = DateTime.utc_now() |> DateTime.add(-30, :second)
      channel_pid = self()
      socket_ref = make_ref()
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
           policy_authorization_id: expired_policy_authorization.id,
           expires_at: expired_expiration,
           ice_credentials: ice_credentials,
           preshared_key: preshared_key,
           initiator_iceless_capable: false,
           responder_token: nil
         }}
      )

      assert_push "authorize_flow", _payload

      key = {Ecto.UUID.dump!(client.id), Ecto.UUID.dump!(resource.id)}

      assert %{
               assigns: %{
                 authorizations_cache: %{
                   ^key => _entry
                 }
               }
             } = :sys.get_state(socket.channel_pid)

      send(socket.channel_pid, :prune_cache)

      assert %{
               assigns: %{
                 authorizations_cache: %{}
               }
             } = :sys.get_state(socket.channel_pid)
    end

    test ":prune_cache prunes only expired policy authorizations from the cache", %{
      account: account,
      actor: actor,
      client: client,
      resource: resource,
      gateway: gateway,
      site: site,
      token: token,
      subject: subject,
      group: group
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      # Two distinct pairs (different resources) so both have their own cache
      # entry — only the expired one should be pruned.
      other_resource = resource_fixture(account: account, site: site)

      expired_policy_authorization =
        policy_authorization_fixture(
          account: account,
          actor: actor,
          client: client,
          resource: resource,
          gateway: gateway,
          group: group
        )

      unexpired_policy_authorization =
        policy_authorization_fixture(
          account: account,
          actor: actor,
          client: client,
          resource: other_resource,
          gateway: gateway,
          group: group
        )

      expired_expiration = DateTime.utc_now() |> DateTime.add(-30, :second)
      unexpired_expiration = DateTime.utc_now() |> DateTime.add(30, :second)

      channel_pid = self()
      socket_ref = make_ref()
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
           policy_authorization_id: expired_policy_authorization.id,
           expires_at: expired_expiration,
           ice_credentials: ice_credentials,
           preshared_key: preshared_key,
           initiator_iceless_capable: false,
           responder_token: nil
         }}
      )

      assert_push "authorize_flow", _payload

      send(
        socket.channel_pid,
        {:authorize, {channel_pid, socket_ref},
         %{
           initiator: initiator(client, public_key, @test_user_agent),
           subject: PortalAPI.Gateway.Views.Subject.render(subject),
           resource: to_cache(other_resource),
           policy_authorization_id: unexpired_policy_authorization.id,
           expires_at: unexpired_expiration,
           ice_credentials: ice_credentials,
           preshared_key: preshared_key,
           initiator_iceless_capable: false,
           responder_token: nil
         }}
      )

      assert_push "authorize_flow", _payload

      cid_bytes = Ecto.UUID.dump!(client.id)
      expired_key = {cid_bytes, Ecto.UUID.dump!(resource.id)}
      unexpired_key = {cid_bytes, Ecto.UUID.dump!(other_resource.id)}

      expired_entry =
        {Ecto.UUID.dump!(expired_policy_authorization.id),
         DateTime.to_unix(expired_expiration, :second)}

      unexpired_entry =
        {Ecto.UUID.dump!(unexpired_policy_authorization.id),
         DateTime.to_unix(unexpired_expiration, :second)}

      assert :sys.get_state(socket.channel_pid).assigns.authorizations_cache == %{
               expired_key => expired_entry,
               unexpired_key => unexpired_entry
             }

      send(socket.channel_pid, :prune_cache)

      assert :sys.get_state(socket.channel_pid).assigns.authorizations_cache == %{
               unexpired_key => unexpired_entry
             }
    end

    test "resends init when account slug changes", %{
      account: account,
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      lsn = System.unique_integer([:positive, :monotonic])

      send(socket.channel_pid, %Changes.Change{
        lsn: lsn,
        op: :update,
        old_struct: account,
        struct: %{account | slug: "new-slug"}
      })

      :sys.get_state(socket.channel_pid)

      assert_push "init", payload

      assert payload.account_slug == "new-slug"
    end

    test "disconnects when the account is disabled", %{
      account: account,
      gateway: gateway,
      site: site,
      token: token
    } do
      Process.flag(:trap_exit, true)
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :delete,
        old_struct: account
      })

      assert_push "disconnect", %{reason: "token_expired"}
      assert_receive {:EXIT, _pid, :shutdown}
    end

    test "disconnects on an update that disables the account", %{
      account: account,
      gateway: gateway,
      site: site,
      token: token
    } do
      Process.flag(:trap_exit, true)
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :update,
        old_struct: account,
        struct: %{account | is_disabled: true}
      })

      assert_push "disconnect", %{reason: "token_expired"}
      assert_receive {:EXIT, _pid, :shutdown}
    end

    test "disconnects before init when the account was disabled after connect", %{
      account: account,
      gateway: gateway,
      site: site,
      token: token
    } do
      Process.flag(:trap_exit, true)
      update_account(account, is_disabled: true)

      assert {:shutdown, _} = catch_exit(join_channel(gateway, site, token))
      assert_push "disconnect", %{reason: "token_expired"}
      refute_push "init", _
    end

    test "resends init when gateway tunnel IPs change", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      new_ipv4 = valid_ipv4_address_attrs().address
      new_ipv6 = valid_ipv6_address_attrs().address
      updated_gateway = %{gateway | ipv4: new_ipv4, ipv6: new_ipv6}

      lsn = System.unique_integer([:positive, :monotonic])

      send(socket.channel_pid, %Changes.Change{
        lsn: lsn,
        op: :update,
        old_struct: gateway,
        struct: updated_gateway
      })

      assert_push "init", %{interface: %{ipv4: ^new_ipv4, ipv6: ^new_ipv6}}

      assert %{
               assigns: %{
                 gateway: %{ipv4: ^new_ipv4, ipv6: ^new_ipv6}
               }
             } = :sys.get_state(socket.channel_pid)
    end

    test "updates gateway state without resending init when tunnel IPs are unchanged", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      lsn = System.unique_integer([:positive, :monotonic])
      updated_gateway = %{gateway | name: "Renamed gateway"}

      send(socket.channel_pid, %Changes.Change{
        lsn: lsn,
        op: :update,
        old_struct: gateway,
        struct: updated_gateway
      })

      :sys.get_state(socket.channel_pid)

      refute_push "init", _

      assert %{assigns: %{gateway: %{name: "Renamed gateway"}}} =
               :sys.get_state(socket.channel_pid)
    end

    test "keeps this connection's session state when a device update is broadcast", %{
      account: account,
      actor: actor,
      group: group,
      client: client,
      subject: subject,
      resource: resource,
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      %{assigns: %{gateway: connected}} = :sys.get_state(socket.channel_pid)

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :update,
        old_struct: broadcast_struct(gateway),
        struct: broadcast_struct(%{gateway | name: "Renamed gateway"})
      })

      assert %{assigns: %{gateway: updated}} = :sys.get_state(socket.channel_pid)

      assert updated.name == "Renamed gateway"
      assert updated.public_key == connected.public_key
      assert updated.token_id == connected.token_id
      assert updated.last_seen_version == connected.last_seen_version
      assert updated.last_seen_user_agent == connected.last_seen_user_agent
      assert updated.last_seen_at == connected.last_seen_at
      assert updated.site == connected.site

      channel_pid = self()
      socket_ref = make_ref()

      policy_authorization =
        policy_authorization_fixture(
          account: account,
          actor: actor,
          client: client,
          resource: resource,
          gateway: gateway,
          group: group
        )

      send(
        socket.channel_pid,
        {:authorize, {channel_pid, socket_ref},
         %{
           initiator:
             initiator(client, Portal.DeviceFixtures.generate_public_key(), @test_user_agent),
           subject: PortalAPI.Gateway.Views.Subject.render(subject),
           resource: to_cache(resource),
           policy_authorization_id: policy_authorization.id,
           initiator_iceless_capable: false,
           responder_token: nil,
           expires_at: DateTime.add(DateTime.utc_now(), 30, :second),
           ice_credentials: %{
             initiator: %{username: "A", password: "B"},
             receiver: %{username: "C", password: "D"}
           },
           preshared_key: "PSK"
         }}
      )

      assert_push "authorize_flow", %{ref: ref}
      push_ref = push(socket, "flow_authorized", %{"ref" => ref})
      assert_reply push_ref, :ok

      assert_receive {:authorized, ^socket_ref, %{public_key: gateway_public_key}}
      assert gateway_public_key == connected.public_key
    end

    test "installs an :authorize request and replies :authorized once the gateway confirms", %{
      account: account,
      actor: actor,
      group: group,
      client: client,
      subject: subject,
      resource: resource,
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      %{assigns: %{gateway: connected}} = :sys.get_state(socket.channel_pid)

      policy_authorization =
        policy_authorization_fixture(
          account: account,
          actor: actor,
          client: client,
          resource: resource,
          gateway: gateway,
          group: group
        )

      ref = make_ref()

      ice_credentials = %{
        initiator: %{username: "A", password: "B"},
        receiver: %{username: "C", password: "D"}
      }

      send(
        socket.channel_pid,
        {:authorize, {self(), ref},
         %{
           initiator: %{
             id: client.id,
             name: client.name,
             slug: client.slug,
             public_key: client.public_key,
             ipv4: client.ipv4,
             ipv6: client.ipv6,
             user_agent: @test_user_agent
           },
           subject: PortalAPI.Gateway.Views.Subject.render(subject),
           resource: to_cache(resource),
           policy_authorization_id: policy_authorization.id,
           expires_at: DateTime.add(DateTime.utc_now(), 30, :second),
           preshared_key: "PSK",
           ice_credentials: ice_credentials,
           responder_token: "TOKEN",
           initiator_iceless_capable: false
         }}
      )

      assert_push "authorize_flow", %{
        ref: signed_ref,
        client: %{id: client_id, preshared_key: "PSK"},
        gateway_ice_credentials: %{username: "C", password: "D"},
        client_ice_credentials: %{username: "A", password: "B"},
        flow_logs_ingest_token: "TOKEN"
      }

      assert client_id == client.id

      push_ref = push(socket, "flow_authorized", %{"ref" => signed_ref})
      assert_reply push_ref, :ok

      assert_receive {:authorized, ^ref, reply}
      assert reply.receiver_id == gateway.id
      assert reply.resource_id == resource.id
      assert reply.site_id == site.id
      assert reply.public_key == connected.public_key
      assert reply.preshared_key == "PSK"
      assert reply.ice_credentials == ice_credentials
      refute reply.use_iceless
    end

    test "derives the preshared key with its stand-in for a client that derives, and replies with the stand-in's key",
         %{
           account: account,
           actor: actor,
           group: group,
           client: client,
           subject: subject,
           resource: resource,
           gateway: gateway,
           site: site,
           token: token
         } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      %{assigns: %{gateway: connected}} = :sys.get_state(socket.channel_pid)
      {client_psk_public_key, client_secret} = :crypto.generate_key(:ecdh, :x25519)
      client_psk_public_key = Base.encode64(client_psk_public_key)

      request =
        derived_psk_request(
          account,
          actor,
          group,
          client,
          subject,
          resource,
          gateway,
          client_psk_public_key
        )

      ref = make_ref()
      send(socket.channel_pid, {:authorize, {self(), ref}, request})

      assert_push "authorize_flow", %{
        ref: signed_ref,
        client: %{preshared_key: preshared_key} = pushed_client
      }

      refute Map.has_key?(pushed_client, :psk_public_key)

      push_ref = push(socket, "flow_authorized", %{"ref" => signed_ref})
      assert_reply push_ref, :ok

      assert_receive {:authorized, ^ref, reply}
      assert reply.public_key == connected.public_key
      refute reply.preshared_key

      assert Portal.Crypto.device_psk(
               client_secret,
               request.initiator.public_key,
               reply.public_key,
               reply.psk_public_key
             ) == {:ok, preshared_key}
    end

    test "gives the gateway a preshared key nobody else has if the client's PSK public key is invalid",
         %{
           account: account,
           actor: actor,
           group: group,
           client: client,
           subject: subject,
           resource: resource,
           gateway: gateway,
           site: site,
           token: token
         } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      request =
        derived_psk_request(account, actor, group, client, subject, resource, gateway, "invalid")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          send(socket.channel_pid, {:authorize, {self(), make_ref()}, request})
          assert_push "authorize_flow", %{client: %{preshared_key: first}}

          send(socket.channel_pid, {:authorize, {self(), make_ref()}, request})
          assert_push "authorize_flow", %{client: %{preshared_key: second}}

          assert {:ok, <<_key::binary-size(32)>>} = Base.decode64(first)
          assert first != second
        end)

      assert log =~ "Failed to derive a preshared key"
    end

    test "drops an :authorize request for a device pool", %{
      account: account,
      client: client,
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      pool = all_devices_pool_resource_fixture(account: account)

      send(
        socket.channel_pid,
        {:authorize, {self(), make_ref()},
         %{
           initiator: Map.take(client, [:id, :name, :slug, :public_key, :ipv4, :ipv6]),
           subject: %{},
           resource: to_cache(pool),
           policy_authorization_id: Ecto.UUID.generate(),
           expires_at: DateTime.add(DateTime.utc_now(), 30, :second),
           preshared_key: "PSK",
           ice_credentials: %{
             initiator: %{username: "A", password: "B"},
             receiver: %{username: "C", password: "D"}
           },
           responder_token: "TOKEN",
           initiator_iceless_capable: false
         }}
      )

      state = :sys.get_state(socket.channel_pid)
      assert state.assigns.authorizations_cache == %{}
      refute_push "authorize_flow", _
      refute_receive {:authorized, _ref, _reply}
    end

    test "ignores DOWN messages from unrelated processes", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      stranger = spawn(fn -> :ok end)

      send(socket.channel_pid, {:DOWN, make_ref(), :process, stranger, :normal})

      # Channel should keep running and remain joined.
      assert :sys.get_state(socket.channel_pid)
    end

    test "load-balances relays with mixed nil and non-nil locations", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      # Mix of relays with and without lat/lon to exercise the ordering of unknown locations
      # in both pairwise orders during sort.
      relay_with_loc = relay_fixture(%{lat: 37.0, lon: -120.0})
      :ok = Portal.Presence.Relays.connect(relay_with_loc)

      relay_no_lat = relay_fixture(%{lat: nil, lon: -121.0})
      :ok = Portal.Presence.Relays.connect(relay_no_lat)

      relay_no_lon = relay_fixture(%{lat: 37.5, lon: nil})
      :ok = Portal.Presence.Relays.connect(relay_no_lon)

      _socket = join_channel(gateway, site, token)
      assert_push "init", %{relays: relays}

      assert is_list(relays)
    end

    test "pushes disconnect event and closes when the token is deleted", %{
      account: account,
      gateway: gateway,
      site: site,
      token: token
    } do
      Process.flag(:trap_exit, true)
      join_channel(gateway, site, token)

      assert_push "init", _init_payload

      data = %{
        "id" => token.id,
        "account_id" => account.id,
        "type" => "site"
      }

      lsn = System.unique_integer([:positive, :monotonic])
      Changes.Hooks.DeviceTokens.on_delete(lsn, data)

      assert_push "disconnect", %{reason: "token_expired"}
      assert_receive :socket_drain
      assert_receive {:EXIT, _pid, :shutdown}
    end

    test "pushes disconnect event and closes when the token is deleted before the join", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      Process.flag(:trap_exit, true)
      Repo.delete!(token)

      assert {:shutdown, _} = catch_exit(join_channel(gateway, site, token))
      assert_push "disconnect", %{reason: "token_expired"}
      assert_receive :socket_drain
      refute_push "init", _
    end

    test "disconnect socket when gateway is deleted", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      Process.flag(:trap_exit, true)

      lsn = System.unique_integer([:positive, :monotonic])

      send(socket.channel_pid, %Changes.Change{
        lsn: lsn,
        op: :delete,
        old_struct: gateway
      })

      assert_receive :socket_drain
      assert_receive {:EXIT, _pid, :shutdown}
    end

    test "pushes allow_access message", %{
      client: client,
      account: account,
      actor: actor,
      gateway: gateway,
      resource: resource,
      relay: relay,
      site: site,
      token: token,
      group: group
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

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
      client_payload = "RTC_SD_or_DNS_Q"

      :ok = Portal.Presence.Relays.connect(relay)

      send(
        socket.channel_pid,
        {:allow_access, {channel_pid, socket_ref},
         %{
           client_id: client.id,
           client_ipv4: client.ipv4,
           client_ipv6: client.ipv6,
           resource: to_cache(resource),
           policy_authorization_id: policy_authorization.id,
           authorization_expires_at: expires_at,
           client_payload: client_payload
         }}
      )

      assert_push "allow_access", payload

      assert payload.resource == %{
               address: resource.address,
               id: resource.id,
               name: resource.name,
               type: :dns,
               filters: []
             }

      assert payload.ref
      assert payload.client_id == client.id
      assert payload.client_ipv4 == client.ipv4
      assert payload.client_ipv6 == client.ipv6
      assert DateTime.from_unix!(payload.expires_at) == DateTime.truncate(expires_at, :second)
    end

    test "pushes allow_access message for internet resource", %{
      account: account,
      actor: actor,
      client: client,
      gateway: gateway,
      relay: relay,
      site: site,
      token: token,
      group: group
    } do
      socket = join_channel(gateway, site, token)

      # Consume the init message from join
      assert_push "init", _init_payload

      internet_site = internet_site_fixture(account: account)

      resource =
        internet_resource_fixture(
          account: account,
          site: internet_site
        )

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
      client_payload = "RTC_SD_or_DNS_Q"

      :ok = Portal.Presence.Relays.connect(relay)

      # Consume the relays_presence message from relay connection
      assert_push "relays_presence", _relays_presence

      send(
        socket.channel_pid,
        {:allow_access, {channel_pid, socket_ref},
         %{
           client_id: client.id,
           client_ipv4: client.ipv4,
           client_ipv6: client.ipv6,
           resource: to_cache(resource),
           policy_authorization_id: policy_authorization.id,
           authorization_expires_at: expires_at,
           client_payload: client_payload
         }}
      )

      assert_push "allow_access", payload

      assert payload.resource == %{
               id: resource.id,
               type: :internet
             }

      assert payload.ref
      assert payload.client_id == client.id
      assert payload.client_ipv4 == client.ipv4
      assert payload.client_ipv6 == client.ipv6
      assert DateTime.from_unix!(payload.expires_at) == DateTime.truncate(expires_at, :second)
    end

    test "does nothing when resource is incompatible with gateway version", %{
      account: account,
      actor: actor,
      client: client,
      site: site,
      token: token,
      group: group
    } do
      # Gateway with version 1.2.0 cannot handle internet resources (requires >= 1.3.0)
      gateway =
        gateway_fixture(
          account: account,
          site: site,
          last_seen_version: "1.2.0"
        )

      internet_site = internet_site_fixture(account: account)

      resource =
        internet_resource_fixture(
          account: account,
          site: internet_site
        )

      policy_authorization =
        policy_authorization_fixture(
          account: account,
          actor: actor,
          client: client,
          resource: resource,
          group: group
        )

      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      channel_pid = self()
      socket_ref = make_ref()
      expires_at = DateTime.utc_now() |> DateTime.add(30, :second)

      send(
        socket.channel_pid,
        {:allow_access, {channel_pid, socket_ref},
         %{
           client_id: client.id,
           client_ipv4: client.ipv4,
           client_ipv6: client.ipv6,
           resource: to_cache(resource),
           policy_authorization_id: policy_authorization.id,
           authorization_expires_at: expires_at,
           client_payload: "DNS_Q"
         }}
      )

      :sys.get_state(socket.channel_pid)
      refute_push "allow_access", _
    end

    test "ignores a superseded authorization delete and rejects when the current one is deleted",
         %{
           account: account,
           actor: actor,
           client: client,
           resource: resource,
           gateway: gateway,
           site: site,
           token: token,
           subject: subject,
           group: group
         } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      channel_pid = self()
      socket_ref = make_ref()
      client_payload = "RTC_SD_or_DNS_Q"

      in_one_hour = DateTime.utc_now() |> DateTime.add(1, :hour)
      in_one_day = DateTime.utc_now() |> DateTime.add(1, :day)

      policy_authorization1 =
        policy_authorization_fixture(
          account: account,
          actor: actor,
          subject: subject,
          client: client,
          gateway: gateway,
          resource: resource,
          expires_at: in_one_hour,
          group: group
        )

      policy_authorization2 =
        policy_authorization_fixture(
          account: account,
          actor: actor,
          subject: subject,
          client: client,
          gateway: gateway,
          resource: resource,
          expires_at: in_one_day,
          group: group
        )

      send(
        socket.channel_pid,
        {:allow_access, {channel_pid, socket_ref},
         %{
           client_id: client.id,
           client_ipv4: client.ipv4,
           client_ipv6: client.ipv6,
           resource: to_cache(resource),
           policy_authorization_id: policy_authorization1.id,
           authorization_expires_at: policy_authorization1.expires_at,
           client_payload: client_payload
         }}
      )

      assert_push "allow_access", %{}

      send(
        socket.channel_pid,
        {:allow_access, {channel_pid, socket_ref},
         %{
           client_id: client.id,
           client_ipv4: client.ipv4,
           client_ipv6: client.ipv6,
           resource: to_cache(resource),
           policy_authorization_id: policy_authorization2.id,
           authorization_expires_at: policy_authorization2.expires_at,
           client_payload: client_payload
         }}
      )

      assert_push "allow_access", %{}

      # PA2 superseded PA1 for the same pair (last-one-wins). Deleting the
      # superseded PA1 must NOT reject — the data plane is authorized under PA2.
      lsn = System.unique_integer([:positive, :monotonic])

      send(socket.channel_pid, %Changes.Change{
        lsn: lsn,
        op: :delete,
        old_struct: policy_authorization1
      })

      :sys.get_state(socket.channel_pid)

      refute_push "allow_access", _payload
      refute_push "reject_access", _

      key = {Ecto.UUID.dump!(client.id), Ecto.UUID.dump!(resource.id)}

      assert {pa_id_bytes, _exp} =
               :sys.get_state(socket.channel_pid).assigns.authorizations_cache[key]

      assert pa_id_bytes == Ecto.UUID.dump!(policy_authorization2.id)

      # Deleting the current authorization (PA2) rejects the pair.
      lsn = System.unique_integer([:positive, :monotonic])

      send(socket.channel_pid, %Changes.Change{
        lsn: lsn,
        op: :delete,
        old_struct: policy_authorization2
      })

      :sys.get_state(socket.channel_pid)

      assert_push "reject_access", %{client_id: client_id, resource_id: resource_id}
      assert client_id == client.id
      assert resource_id == resource.id

      refute Map.has_key?(:sys.get_state(socket.channel_pid).assigns.authorizations_cache, key)
    end

    test "handles policy authorization deletion event when access is removed", %{
      account: account,
      actor: actor,
      client: client,
      resource: resource,
      gateway: gateway,
      site: site,
      token: token,
      subject: subject,
      group: group
    } do
      socket = join_channel(gateway, site, token)

      # Consume init message from join
      assert_push "init", _init_payload

      channel_pid = self()
      socket_ref = make_ref()
      expires_at = DateTime.utc_now() |> DateTime.add(30, :second)
      client_payload = "RTC_SD_or_DNS_Q"

      policy_authorization =
        policy_authorization_fixture(
          account: account,
          actor: actor,
          subject: subject,
          client: client,
          resource: resource,
          gateway: gateway,
          group: group
        )

      send(
        socket.channel_pid,
        {:allow_access, {channel_pid, socket_ref},
         %{
           client_id: client.id,
           client_ipv4: client.ipv4,
           client_ipv6: client.ipv6,
           resource: to_cache(resource),
           policy_authorization_id: policy_authorization.id,
           authorization_expires_at: expires_at,
           client_payload: client_payload
         }}
      )

      assert_push "allow_access", %{}

      lsn = System.unique_integer([:positive, :monotonic])

      send(socket.channel_pid, %Changes.Change{
        lsn: lsn,
        op: :delete,
        old_struct: policy_authorization
      })

      :sys.get_state(socket.channel_pid)

      assert_push "reject_access", %{
        client_id: client_id,
        resource_id: resource_id
      }

      assert client_id == client.id
      assert resource_id == resource.id
    end

    test "does nothing when deleted policy authorization is not in the cache",
         %{
           account: account,
           actor: actor,
           client: client,
           resource: resource,
           gateway: gateway,
           site: site,
           token: token,
           group: group
         } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      # Create a policy_authorization but do NOT send :allow_access, so the
      # gateway cache never learns about it.
      policy_authorization =
        policy_authorization_fixture(
          account: account,
          actor: actor,
          client: client,
          resource: resource,
          gateway: gateway,
          group: group
        )

      lsn = System.unique_integer([:positive, :monotonic])

      send(socket.channel_pid, %Changes.Change{
        lsn: lsn,
        op: :delete,
        old_struct: policy_authorization
      })

      :sys.get_state(socket.channel_pid)

      refute_push "reject_access", _
      refute_push "allow_access", _
    end

    test "ignores policy authorization deletion for other policy authorizations",
         %{
           account: account,
           actor: actor,
           client: client,
           resource: resource,
           gateway: gateway,
           site: site,
           token: token,
           subject: subject,
           group: group
         } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      channel_pid = self()
      socket_ref = make_ref()
      expires_at = DateTime.utc_now() |> DateTime.add(30, :second)
      client_payload = "RTC_SD_or_DNS_Q"

      policy_authorization =
        policy_authorization_fixture(
          account: account,
          actor: actor,
          subject: subject,
          client: client,
          resource: resource,
          gateway: gateway,
          group: group
        )

      other_client = client_fixture(account: account, actor: actor) |> then(&fetch_device!/1)

      other_resource =
        resource_fixture(
          account: account,
          site: site
        )

      other_policy_authorization1 =
        policy_authorization_fixture(
          account: account,
          actor: actor,
          subject: subject,
          client: other_client,
          resource: resource,
          gateway: gateway,
          group: group
        )

      other_policy_authorization2 =
        policy_authorization_fixture(
          account: account,
          actor: actor,
          subject: subject,
          client: client,
          resource: other_resource,
          gateway: gateway,
          group: group
        )

      # Build up policy authorization cache
      send(
        socket.channel_pid,
        {:allow_access, {channel_pid, socket_ref},
         %{
           client_id: client.id,
           client_ipv4: client.ipv4,
           client_ipv6: client.ipv6,
           resource: to_cache(resource),
           policy_authorization_id: policy_authorization.id,
           authorization_expires_at: expires_at,
           client_payload: client_payload
         }}
      )

      assert_push "allow_access", %{}

      send(
        socket.channel_pid,
        {:allow_access, {channel_pid, socket_ref},
         %{
           client_id: other_client.id,
           client_ipv4: other_client.ipv4,
           client_ipv6: other_client.ipv6,
           resource: to_cache(resource),
           policy_authorization_id: other_policy_authorization1.id,
           authorization_expires_at: expires_at,
           client_payload: client_payload
         }}
      )

      assert_push "allow_access", %{}

      send(
        socket.channel_pid,
        {:allow_access, {channel_pid, socket_ref},
         %{
           client_id: client.id,
           client_ipv4: client.ipv4,
           client_ipv6: client.ipv6,
           resource: to_cache(other_resource),
           policy_authorization_id: other_policy_authorization2.id,
           authorization_expires_at: expires_at,
           client_payload: client_payload
         }}
      )

      assert_push "allow_access", %{}

      assert %{assigns: %{authorizations_cache: cache}} =
               :sys.get_state(socket.channel_pid)

      expires_at_unix = DateTime.to_unix(expires_at, :second)

      assert cache == %{
               {Ecto.UUID.dump!(client.id), Ecto.UUID.dump!(resource.id)} =>
                 {Ecto.UUID.dump!(policy_authorization.id), expires_at_unix},
               {Ecto.UUID.dump!(other_client.id), Ecto.UUID.dump!(resource.id)} =>
                 {Ecto.UUID.dump!(other_policy_authorization1.id), expires_at_unix},
               {Ecto.UUID.dump!(client.id), Ecto.UUID.dump!(other_resource.id)} =>
                 {Ecto.UUID.dump!(other_policy_authorization2.id), expires_at_unix}
             }

      lsn = System.unique_integer([:positive, :monotonic])

      send(socket.channel_pid, %Changes.Change{
        lsn: lsn,
        op: :delete,
        old_struct: other_policy_authorization1
      })

      :sys.get_state(socket.channel_pid)

      assert_push "reject_access", %{
        client_id: client_id,
        resource_id: resource_id
      }

      assert client_id == other_client.id
      assert resource_id == resource.id

      lsn = System.unique_integer([:positive, :monotonic])

      send(socket.channel_pid, %Changes.Change{
        lsn: lsn,
        op: :delete,
        old_struct: other_policy_authorization2
      })

      :sys.get_state(socket.channel_pid)

      assert_push "reject_access", %{
        client_id: client_id,
        resource_id: resource_id
      }

      assert client_id == client.id
      assert resource_id == other_resource.id

      refute_push "reject_access", _payload
    end

    test "ignores other resource updates", %{
      client: client,
      account: account,
      actor: actor,
      gateway: gateway,
      resource: resource,
      relay: relay,
      site: site,
      token: token,
      group: group
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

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
      client_payload = "RTC_SD_or_DNS_Q"
      :ok = Portal.Presence.Relays.connect(relay)

      send(
        socket.channel_pid,
        {:allow_access, {channel_pid, socket_ref},
         %{
           client_id: client.id,
           client_ipv4: client.ipv4,
           client_ipv6: client.ipv6,
           resource: to_cache(resource),
           policy_authorization_id: policy_authorization.id,
           authorization_expires_at: expires_at,
           client_payload: client_payload
         }}
      )

      assert_push "allow_access", %{}

      lsn = System.unique_integer([:positive, :monotonic])

      send(socket.channel_pid, %Changes.Change{
        lsn: lsn,
        op: :update,
        old_struct: resource,
        struct: %{resource | name: "New Resource Name"}
      })

      cid_bytes = Ecto.UUID.dump!(client.id)
      rid_bytes = Ecto.UUID.dump!(resource.id)
      pa_id_bytes = Ecto.UUID.dump!(policy_authorization.id)
      expires_at_unix = DateTime.to_unix(expires_at, :second)

      assert %{
               assigns: %{
                 authorizations_cache: %{
                   {^cid_bytes, ^rid_bytes} => {^pa_id_bytes, ^expires_at_unix}
                 }
               }
             } = :sys.get_state(socket.channel_pid)

      refute_push "resource_updated", _payload
    end

    test "sends reject_access when resource addressability changes", %{
      client: client,
      gateway: gateway,
      account: account,
      actor: actor,
      resource: resource,
      site: site,
      token: token,
      group: group
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      channel_pid = self()
      socket_ref = make_ref()
      expires_at = DateTime.utc_now() |> DateTime.add(30, :second)
      client_payload = "RTC_SD_or_DNS_Q"

      policy_authorization =
        policy_authorization_fixture(
          account: account,
          actor: actor,
          client: client,
          resource: resource,
          gateway: gateway,
          group: group
        )

      send(
        socket.channel_pid,
        {:allow_access, {channel_pid, socket_ref},
         %{
           client_id: client.id,
           client_ipv4: client.ipv4,
           client_ipv6: client.ipv6,
           resource: to_cache(resource),
           policy_authorization_id: policy_authorization.id,
           authorization_expires_at: expires_at,
           client_payload: client_payload
         }}
      )

      assert_push "allow_access", %{}

      lsn = System.unique_integer([:positive, :monotonic])

      send(socket.channel_pid, %Changes.Change{
        lsn: lsn,
        op: :update,
        old_struct: resource,
        struct: %{resource | address: "new-address"}
      })

      :sys.get_state(socket.channel_pid)

      assert_push "reject_access", payload

      assert payload == %{
               client_id: client.id,
               resource_id: resource.id
             }
    end

    test "sends resource_updated when filters change", %{
      client: client,
      gateway: gateway,
      account: account,
      actor: actor,
      resource: resource,
      site: site,
      token: token,
      group: group
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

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
      client_payload = "RTC_SD_or_DNS_Q"

      send(
        socket.channel_pid,
        {:allow_access, {channel_pid, socket_ref},
         %{
           client_id: client.id,
           client_ipv4: client.ipv4,
           client_ipv6: client.ipv6,
           resource: to_cache(resource),
           policy_authorization_id: policy_authorization.id,
           authorization_expires_at: expires_at,
           client_payload: client_payload
         }}
      )

      assert_push "allow_access", %{}

      old_data = %{
        "id" => resource.id,
        "account_id" => resource.account_id,
        "address" => resource.address,
        "name" => resource.name,
        "type" => "dns",
        "filters" => [],
        "ip_stack" => "dual"
      }

      filters = [
        %{"protocol" => "tcp", "ports" => ["80", "433"]},
        %{"protocol" => "udp", "ports" => ["100-200"]},
        %{"protocol" => "icmp"}
      ]

      data = Map.put(old_data, "filters", filters)

      lsn = System.unique_integer([:positive, :monotonic])

      send(socket.channel_pid, %Changes.Change{
        lsn: lsn,
        op: :update,
        old_struct: struct_from_params(Portal.Resource, old_data),
        struct: struct_from_params(Portal.Resource, data)
      })

      :sys.get_state(socket.channel_pid)

      assert_push "resource_updated", payload

      assert payload == %{
               address: resource.address,
               id: resource.id,
               name: resource.name,
               type: :dns,
               filters: [
                 %{protocol: :tcp, port_range_end: 80, port_range_start: 80},
                 %{protocol: :tcp, port_range_end: 433, port_range_start: 433},
                 %{protocol: :udp, port_range_start: 100, port_range_end: 200},
                 %{protocol: :icmp}
               ]
             }
    end

    test "sends resource_updated when filters change even without resource in cache", %{
      resource: resource,
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      # The resource is already connected to the gateway via the setup
      # No policy authorizations exist yet, so the resource isn't in the cache

      old_data = %{
        "id" => resource.id,
        "account_id" => resource.account_id,
        "address" => resource.address,
        "name" => resource.name,
        "type" => "dns",
        "filters" => [],
        "ip_stack" => "dual"
      }

      filters = [
        %{"protocol" => "tcp", "ports" => ["443"]},
        %{"protocol" => "udp", "ports" => ["53"]}
      ]

      data = Map.put(old_data, "filters", filters)

      lsn = System.unique_integer([:positive, :monotonic])

      send(socket.channel_pid, %Changes.Change{
        lsn: lsn,
        op: :update,
        old_struct: struct_from_params(Portal.Resource, old_data),
        struct: struct_from_params(Portal.Resource, data)
      })

      :sys.get_state(socket.channel_pid)

      # Should still receive the update even though resource isn't in cache
      assert_push "resource_updated", payload

      assert payload == %{
               address: resource.address,
               id: resource.id,
               name: resource.name,
               type: :dns,
               filters: [
                 %{protocol: :tcp, port_range_start: 443, port_range_end: 443},
                 %{protocol: :udp, port_range_start: 53, port_range_end: 53}
               ]
             }
    end

    test "handles resource_updated with version adaptation for old gateways", %{
      gateway: gateway,
      resource: resource,
      site: site,
      token: token
    } do
      # Create a new socket with the session set to an old version (< 1.2.0)
      gateway = with_session(gateway, token, version: "1.1.0")

      {:ok, _, socket} =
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

      assert_push "init", _init_payload

      old_data = %{
        "id" => resource.id,
        "account_id" => resource.account_id,
        "address" => resource.address,
        "name" => resource.name,
        "type" => "dns",
        "filters" => [],
        "ip_stack" => "dual"
      }

      filters = [
        %{"protocol" => "tcp", "ports" => ["443"]},
        %{"protocol" => "udp", "ports" => ["53"]}
      ]

      data = Map.put(old_data, "filters", filters)

      lsn = System.unique_integer([:positive, :monotonic])

      send(socket.channel_pid, %Changes.Change{
        lsn: lsn,
        op: :update,
        old_struct: struct_from_params(Portal.Resource, old_data),
        struct: struct_from_params(Portal.Resource, data)
      })

      :sys.get_state(socket.channel_pid)

      # Gateway with version 1.1.0 should receive the adapted resource
      assert_push "resource_updated", payload

      assert payload == %{
               address: resource.address,
               id: resource.id,
               name: resource.name,
               type: :dns,
               filters: [
                 %{protocol: :tcp, port_range_start: 443, port_range_end: 443},
                 %{protocol: :udp, port_range_start: 53, port_range_end: 53}
               ]
             }
    end

    test "does not send resource_updated when DNS adaptation fails", %{
      gateway: gateway,
      site: site,
      token: token,
      account: account
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      # Update the channel process state to use an old gateway version (< 1.2.0)
      :sys.replace_state(socket.channel_pid, fn state ->
        put_in(state.assigns.gateway.last_seen_version, "1.1.0")
      end)

      # Create a DNS resource with an address that can't be adapted
      # For pre-1.2.0, addresses with wildcards not at the beginning get dropped
      resource =
        dns_resource_fixture(
          account: account,
          site: site,
          address: "example.*.com"
        )

      old_data = %{
        "id" => resource.id,
        "account_id" => resource.account_id,
        "address" => "example.*.com",
        "name" => resource.name,
        "type" => "dns",
        "filters" => [],
        "ip_stack" => "dual"
      }

      # Only change filters to trigger the filter-change handler
      data = Map.put(old_data, "filters", [%{"protocol" => "tcp", "ports" => ["443"]}])

      lsn = System.unique_integer([:positive, :monotonic])

      send(socket.channel_pid, %Changes.Change{
        lsn: lsn,
        op: :update,
        old_struct: struct_from_params(Portal.Resource, old_data),
        struct: struct_from_params(Portal.Resource, data)
      })

      :sys.get_state(socket.channel_pid)

      # Should not receive any update since the address can't be adapted for version < 1.2.0
      refute_push "resource_updated", _payload
    end

    test "adapts DNS resource address for old gateway versions", %{
      gateway: gateway,
      site: site,
      token: token,
      account: account
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      # Update the channel process state to use an old gateway version (< 1.2.0)
      :sys.replace_state(socket.channel_pid, fn state ->
        put_in(state.assigns.gateway.last_seen_version, "1.1.0")
      end)

      # Create a DNS resource with an address that needs adaptation for old versions
      # Use the existing account from setup so the channel receives the update
      resource =
        dns_resource_fixture(
          account: account,
          site: site,
          address: "**.example.com"
        )

      old_data = %{
        "id" => resource.id,
        "account_id" => resource.account_id,
        "address" => "**.example.com",
        "name" => resource.name,
        "type" => "dns",
        "filters" => [],
        "ip_stack" => "dual"
      }

      # Only change filters, not address, to trigger the filter-change handler
      data = Map.put(old_data, "filters", [%{"protocol" => "tcp", "ports" => ["443"]}])

      lsn = System.unique_integer([:positive, :monotonic])

      send(socket.channel_pid, %Changes.Change{
        lsn: lsn,
        op: :update,
        old_struct: struct_from_params(Portal.Resource, old_data),
        struct: struct_from_params(Portal.Resource, data)
      })

      :sys.get_state(socket.channel_pid)

      # Should receive the update with the adapted address (** becomes * for pre-1.2.0)
      assert_push "resource_updated", payload

      assert payload == %{
               # ** was converted to *
               address: "*.example.com",
               id: resource.id,
               name: resource.name,
               type: :dns,
               filters: [
                 %{protocol: :tcp, port_range_start: 443, port_range_end: 443}
               ]
             }
    end

    test "does not send resource_updated for device_pool filter changes", %{
      gateway: gateway,
      site: site,
      token: token,
      account: account
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      resource = device_pool_resource_fixture(account: account)

      old_data = %{
        "id" => resource.id,
        "account_id" => resource.account_id,
        "name" => resource.name,
        "type" => "device_pool",
        "filters" => [],
        "ip_stack" => nil
      }

      filters = [%{"protocol" => "tcp", "ports" => ["80"]}]
      data = Map.put(old_data, "filters", filters)

      lsn = System.unique_integer([:positive, :monotonic])

      send(socket.channel_pid, %Changes.Change{
        lsn: lsn,
        op: :update,
        old_struct: struct_from_params(Portal.Resource, old_data),
        struct: struct_from_params(Portal.Resource, data)
      })

      :sys.get_state(socket.channel_pid)

      refute_push "resource_updated", _
    end

    test "subscribes for relays presence", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      # Use a small non-zero debounce to avoid timing races in presence_diff handling.
      Portal.Config.put_env_override(:portal, :relay_presence_debounce_ms, 50)

      relay1 = relay_fixture(%{lat: 37.0, lon: -120.0})
      :ok = Portal.Presence.Relays.connect(relay1)

      relay2 = relay_fixture(%{lat: 38.0, lon: -121.0})
      :ok = Portal.Presence.Relays.connect(relay2)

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

      assert_push "init", %{relays: [relay_view | _] = relays}
      relay_view_ids = Enum.map(relays, & &1.id) |> Enum.uniq() |> Enum.sort()
      relay_ids = [relay1.id, relay2.id] |> Enum.sort()
      assert relay_view_ids == relay_ids

      assert %{
               addr: _,
               expires_at: _,
               id: _,
               password: _,
               type: _,
               username: _
             } = relay_view

      # Untrack from global topic to trigger presence change notification
      Portal.Presence.Relays.disconnect(relay1)

      assert_push "relays_presence",
                  %{
                    disconnected_ids: [relay1_id],
                    connected: [relay_view1, relay_view2]
                  }

      assert relay_view1.id == relay2.id
      assert relay_view2.id == relay2.id
      assert relay1_id == relay1.id
    end

    test "subscribes for account relays presence if there were no relays online", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      # Use a small non-zero debounce to make presence updates deterministic.
      Portal.Config.put_env_override(:portal, :relay_presence_debounce_ms, 50)

      relay = relay_fixture(%{lat: 37.0, lon: -120.0})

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

      assert_push "init", %{relays: []}

      :ok = Portal.Presence.Relays.connect(relay)

      assert_push "relays_presence",
                  %{
                    disconnected_ids: [],
                    connected: [relay_view, _relay_view]
                  }

      assert %{
               addr: _,
               expires_at: _,
               id: _,
               password: _,
               type: _,
               username: _
             } = relay_view

      # Connect a second relay - should receive relays_presence since we have < 2 relays
      other_relay = relay_fixture(%{lat: 37.0, lon: -120.0})

      :ok = Portal.Presence.Relays.connect(other_relay)

      # Should receive update for second relay since we only had 1 relay cached
      assert_push "relays_presence",
                  %{
                    disconnected_ids: [],
                    connected: _connected
                  }

      # Now connect a third relay - should NOT receive relays_presence since we have >= 2 relays
      third_relay = relay_fixture(%{lat: 37.0, lon: -120.0})

      :ok = Portal.Presence.Relays.connect(third_relay)
      third_relay_id = third_relay.id

      refute_push "relays_presence",
                  %{
                    disconnected_ids: [],
                    connected: [%{id: ^third_relay_id} | _]
                  },
                  200
    end

    test "relay credentials are stable across reconnects", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      relay = relay_fixture(%{lat: 37.0, lon: -120.0})
      :ok = Portal.Presence.Relays.connect(relay)

      Process.flag(:trap_exit, true)

      socket1 = join_channel(gateway, site, token)
      assert_push "init", %{relays: relays1}

      Process.exit(socket1.channel_pid, :shutdown)
      assert_receive {:EXIT, _, :shutdown}

      socket2 = join_channel(gateway, site, token)
      assert_push "init", %{relays: relays2}

      Process.exit(socket2.channel_pid, :shutdown)
      assert_receive {:EXIT, _, :shutdown}

      assert relays1 == relays2
    end

    test "rotates relay credentials at the first weekly boundary", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      relay = relay_fixture(%{lat: 37.0, lon: -120.0})
      :ok = Portal.Presence.Relays.connect(relay)

      socket = join_channel(gateway, site, token)
      assert_push "init", %{relays: init_relays}

      send(socket.channel_pid, {:rotate_relay_credentials, ~U[2026-11-29 04:00:00Z]})

      assert_push "relays_presence", %{disconnected_ids: [], connected: connected}

      expected_expires_at = DateTime.to_unix(~U[2026-12-06 05:00:00Z])

      assert Enum.map(connected, & &1.id) == Enum.map(init_relays, & &1.id)
      assert Enum.all?(connected, &(&1.expires_at == expected_expires_at))
      assert Enum.all?(connected, &String.starts_with?(&1.username, "#{expected_expires_at}:"))
    end

    test "relay credentials rotated in the same week are identical", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      relay = relay_fixture(%{lat: 37.0, lon: -120.0})
      :ok = Portal.Presence.Relays.connect(relay)

      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      send(socket.channel_pid, {:rotate_relay_credentials, ~U[2026-12-06 04:00:00Z]})
      assert_push "relays_presence", %{connected: connected1}

      send(socket.channel_pid, {:rotate_relay_credentials, ~U[2026-12-12 23:59:59Z]})
      assert_push "relays_presence", %{connected: connected2}

      send(socket.channel_pid, {:rotate_relay_credentials, ~U[2026-12-13 04:00:00Z]})
      assert_push "relays_presence", %{connected: connected3}

      assert connected1 == connected2
      assert Enum.all?(connected1, &(&1.expires_at == DateTime.to_unix(~U[2026-12-13 05:00:00Z])))
      assert Enum.all?(connected3, &(&1.expires_at == DateTime.to_unix(~U[2026-12-20 05:00:00Z])))
    end

    test "pushes ice candidates from an authorized client", %{
      client: client,
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload
      put_authorized_client(socket, client.id)

      for tag <- [:ice_candidates, :invalidate_ice_candidates] do
        send(socket.channel_pid, {tag, %{id: client.id, type: :client}, ["foo"]})

        event = Atom.to_string(tag)
        assert_push ^event, payload
        assert payload == %{candidates: ["foo"], client_id: client.id}
      end
    end

    test "reports the candidate IPs to the gateway's relays", %{
      account: account,
      client: client,
      gateway: gateway,
      global_relay: global_relay,
      site: site,
      token: token
    } do
      :ok = Portal.Presence.Relays.connect(global_relay)
      socket = join_channel(gateway, site, token)
      assert_push "init", _
      put_authorized_client(socket, client.id)
      :ok = PG.register(global_relay.id)
      account_id = account.id

      send(
        socket.channel_pid,
        {:ice_candidates, %{type: :client, id: client.id},
         ["candidate:1 1 udp 1694498815 203.0.113.5 51000 typ srflx raddr 10.0.0.2 rport 51000"]}
      )

      assert_receive {:candidate_ips, ^account_id, ["203.0.113.5"]}, 200
      assert_push "ice_candidates", _
    end

    test "reports the candidate IPs to every relay the gateway was given", %{
      account: account,
      client: client,
      gateway: gateway,
      global_relay: first_relay,
      site: site,
      token: token
    } do
      :ok = Portal.Presence.Relays.connect(first_relay)
      socket = join_channel(gateway, site, token)
      assert_push "init", _
      put_authorized_client(socket, client.id)

      second_relay = relay_fixture()
      :ok = Portal.Presence.Relays.connect(second_relay)
      push(socket, "no_relays", %{"excluded_relay_ids" => [first_relay.id]})
      assert_push "relays_presence", _

      :ok = PG.register(first_relay.id)
      :ok = PG.register(second_relay.id)
      account_id = account.id

      send(
        socket.channel_pid,
        {:ice_candidates, %{type: :client, id: client.id},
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
      site: site,
      token: token
    } do
      :ok = Portal.Presence.Relays.connect(global_relay)
      socket = join_channel(gateway, site, token)
      assert_push "init", _
      put_authorized_client(socket, client.id)
      :ok = PG.register(global_relay.id)
      account_id = account.id
      candidate = "candidate:1 1 udp 2130706431 203.0.113.5 51000 typ host"

      send(socket.channel_pid, {:ice_candidates, %{type: :client, id: client.id}, ["foo"]})

      send(
        socket.channel_pid,
        {:invalidate_ice_candidates, %{type: :client, id: client.id}, [candidate]}
      )

      assert_push "ice_candidates", _
      assert_push "invalidate_ice_candidates", _
      refute_receive {:candidate_ips, ^account_id, _ips}
    end

    test "does not push ice candidates from a client without an authorization",
         %{client: client, gateway: gateway, site: site, token: token} do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      for tag <- [:ice_candidates, :invalidate_ice_candidates] do
        send(socket.channel_pid, {tag, %{id: client.id, type: :client}, ["foo"]})
      end

      refute_push "ice_candidates", _payload
      refute_push "invalidate_ice_candidates", _payload
    end

    test "pushes request_connection message", %{
      client: client,
      account: account,
      actor: actor,
      resource: resource,
      gateway: gateway,
      global_relay: relay,
      site: site,
      token: token,
      group: group
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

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
      client_payload = "RTC_SD"
      public_key = Portal.DeviceFixtures.generate_public_key()

      :ok = Portal.Presence.Relays.connect(relay)

      send(
        socket.channel_pid,
        {:request_connection, {channel_pid, socket_ref},
         %{
           client:
             PortalAPI.Gateway.Views.Client.render_legacy(
               client,
               public_key,
               client_payload,
               preshared_key
             ),
           resource: to_cache(resource),
           policy_authorization_id: policy_authorization.id,
           authorization_expires_at: expires_at
         }}
      )

      assert_push "request_connection", payload

      assert is_binary(payload.ref)

      assert payload.resource == %{
               address: resource.address,
               id: resource.id,
               name: resource.name,
               type: :dns,
               filters: []
             }

      assert payload.client == %{
               id: client.id,
               peer: %{
                 ipv4: client.ipv4,
                 ipv6: client.ipv6,
                 persistent_keepalive: 25,
                 preshared_key: preshared_key,
                 public_key: public_key
               },
               payload: client_payload
             }

      assert DateTime.from_unix!(payload.expires_at) ==
               DateTime.truncate(expires_at, :second)
    end

    test "does nothing when resource is incompatible with gateway version (request_connection)",
         %{
           account: account,
           actor: actor,
           client: client,
           site: site,
           token: token,
           group: group
         } do
      # Gateway with version 1.2.0 cannot handle internet resources (requires >= 1.3.0)
      gateway =
        gateway_fixture(
          account: account,
          site: site,
          last_seen_version: "1.2.0"
        )

      internet_site = internet_site_fixture(account: account)

      resource =
        internet_resource_fixture(
          account: account,
          site: internet_site
        )

      policy_authorization =
        policy_authorization_fixture(
          account: account,
          actor: actor,
          client: client,
          resource: resource,
          group: group
        )

      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      channel_pid = self()
      socket_ref = make_ref()
      expires_at = DateTime.utc_now() |> DateTime.add(30, :second)
      preshared_key = "PSK"
      public_key = Portal.DeviceFixtures.generate_public_key()

      send(
        socket.channel_pid,
        {:request_connection, {channel_pid, socket_ref},
         %{
           client:
             PortalAPI.Gateway.Views.Client.render_legacy(
               client,
               public_key,
               "RTC_SD",
               preshared_key
             ),
           resource: to_cache(resource),
           policy_authorization_id: policy_authorization.id,
           authorization_expires_at: expires_at
         }}
      )

      :sys.get_state(socket.channel_pid)
      refute_push "request_connection", _
    end

    test "request_connection tracks policy authorization and sends reject_access when policy authorization is deleted",
         %{
           account: account,
           actor: actor,
           client: client,
           gateway: gateway,
           resource: resource,
           site: site,
           token: token,
           subject: subject,
           group: group
         } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      channel_pid = self()
      socket_ref = make_ref()
      expires_at = DateTime.utc_now() |> DateTime.add(30, :second)
      client_payload = "RTC_SD_or_DNS_Q"
      preshared_key = "PSK"
      public_key = Portal.DeviceFixtures.generate_public_key()

      policy_authorization =
        policy_authorization_fixture(
          account: account,
          actor: actor,
          subject: subject,
          client: client,
          resource: resource,
          gateway: gateway,
          group: group
        )

      send(
        socket.channel_pid,
        {:request_connection, {channel_pid, socket_ref},
         %{
           client:
             PortalAPI.Gateway.Views.Client.render_legacy(
               client,
               public_key,
               client_payload,
               preshared_key
             ),
           resource: to_cache(resource),
           policy_authorization_id: policy_authorization.id,
           authorization_expires_at: expires_at
         }}
      )

      assert_push "request_connection", %{}

      lsn = System.unique_integer([:positive, :monotonic])

      send(socket.channel_pid, %Changes.Change{
        lsn: lsn,
        op: :delete,
        old_struct: policy_authorization
      })

      :sys.get_state(socket.channel_pid)

      assert_push "reject_access", %{
        client_id: client_id,
        resource_id: resource_id
      }

      assert client_id == client.id
      assert resource_id == resource.id
    end

    test "pushes authorize_flow to a legacy gateway", %{
      client: client,
      account: account,
      actor: actor,
      gateway: gateway,
      resource: resource,
      site: site,
      token: token,
      subject: subject,
      group: group
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      policy_authorization =
        policy_authorization_fixture(
          account: account,
          actor: actor,
          client: client,
          resource: resource,
          group: group
        )

      %{
        expires_at: expires_at,
        preshared_key: preshared_key,
        public_key: public_key,
        ice_credentials: ice_credentials
      } = send_authorize(socket, client, subject, resource, policy_authorization.id)

      assert_push "authorize_flow", payload

      assert is_binary(payload.ref)

      assert payload.resource == %{
               address: resource.address,
               id: resource.id,
               name: resource.name,
               type: :dns,
               filters: []
             }

      assert payload.client == %{
               id: client.id,
               ipv4: client.ipv4,
               ipv6: client.ipv6,
               preshared_key: preshared_key,
               public_key: public_key,
               version: "1.3.0",
               device_serial: client.device_serial,
               device_uuid: client.device_uuid,
               identifier_for_vendor: client.identifier_for_vendor,
               firebase_installation_id: client.firebase_installation_id,
               # These are parsed from the user agent
               device_os_name: "macOS",
               device_os_version: "14.0"
             }

      assert payload.subject == PortalAPI.Gateway.Views.Subject.render(subject)

      assert payload.client_ice_credentials == ice_credentials.initiator
      assert payload.gateway_ice_credentials == ice_credentials.receiver

      assert DateTime.from_unix!(payload.expires_at) ==
               DateTime.truncate(expires_at, :second)
    end

    test "pushes create_authorization on the v2 channel", %{
      client: client,
      account: account,
      actor: actor,
      gateway: gateway,
      resource: resource,
      site: site,
      token: token,
      subject: subject,
      group: group
    } do
      socket = join_channel(gateway, site, token, channel: PortalAPI.Gateway.V2.Channel)
      assert_push "init", _init_payload

      policy_authorization =
        policy_authorization_fixture(
          account: account,
          actor: actor,
          client: client,
          resource: resource,
          group: group
        )

      send_authorize(socket, client, subject, resource, policy_authorization.id)

      assert_push "create_authorization", %{ref: ref}
      assert is_binary(ref)
    end

    test "authorize_flow tracks policy authorization and sends reject_access when policy authorization is deleted",
         %{
           account: account,
           actor: actor,
           client: client,
           gateway: gateway,
           resource: resource,
           site: site,
           token: token,
           subject: subject,
           group: group
         } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      channel_pid = self()
      socket_ref = make_ref()
      expires_at = DateTime.utc_now() |> DateTime.add(30, :second)
      preshared_key = "PSK"
      public_key = Portal.DeviceFixtures.generate_public_key()

      ice_credentials = %{
        initiator: %{username: "A", password: "B"},
        receiver: %{username: "C", password: "D"}
      }

      policy_authorization =
        policy_authorization_fixture(
          account: account,
          actor: actor,
          subject: subject,
          client: client,
          resource: resource,
          gateway: gateway,
          group: group
        )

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

      assert_push "authorize_flow", %{}

      lsn = System.unique_integer([:positive, :monotonic])

      send(socket.channel_pid, %Changes.Change{
        lsn: lsn,
        op: :delete,
        old_struct: policy_authorization
      })

      :sys.get_state(socket.channel_pid)

      assert_push "reject_access", %{
        client_id: client_id,
        resource_id: resource_id
      }

      assert client_id == client.id
      assert resource_id == resource.id
    end
  end
end
