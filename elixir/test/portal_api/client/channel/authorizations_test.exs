defmodule PortalAPI.Client.Channel.AuthorizationsTest do
  use PortalAPI.Client.ChannelCase, async: true

  describe "handle_in/3 request_access for a resource" do
    setup %{gateway: gateway, gateway_token: gateway_token, global_relay: global_relay} do
      :ok = Portal.Presence.Relays.connect(global_relay)
      :ok = PG.register(gateway.id)
      PubSub.subscribe(Portal.Sockets.socket_id(gateway_token.id))
      :ok
    end

    test "authorizes the named resource", %{
      client: client,
      subject: subject,
      cidr_resource: cidr_resource,
      gateway: gateway,
      gateway_token: gateway_token
    } do
      socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      push(socket, "request_access", %{"resource_ids" => [cidr_resource.id]})

      assert_receive {:authorize, {channel_pid, ref}, payload}
      resource_id = Ecto.UUID.load!(payload.resource.id)
      assert resource_id == cidr_resource.id

      send(channel_pid, {:authorized, ref, authorized_by(gateway, payload)})

      gateway_id = gateway.id

      assert_push "authorization_created",
                  %{resource_id: ^resource_id, gateway_id: ^gateway_id} = created

      refute Map.has_key?(created, :ipv4)
    end

    test "an old client gets the preshared key a new gateway derives", %{
      client: client,
      subject: subject,
      cidr_resource: cidr_resource,
      gateway: gateway,
      gateway_token: gateway_token
    } do
      socket = join_channel(client, subject, channel: PortalAPI.Client.V4.Channel)
      assert_push "init", _
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      push(socket, "request_access", %{"resource_ids" => [cidr_resource.id]})

      assert_receive {:authorize, {channel_pid, ref}, request}
      {gateway_secret, gateway_psk_public_key} = psk_key_pair()

      {:ok, gateway_psk} =
        Portal.Crypto.device_psk(
          gateway_secret,
          gateway.public_key,
          request.initiator.public_key,
          request.psk_public_key
        )

      reply =
        gateway
        |> authorized_by(request)
        |> Map.delete(:preshared_key)
        |> Map.put(:psk_public_key, gateway_psk_public_key)

      send(channel_pid, {:authorized, ref, reply})

      assert_push "authorization_created", %{preshared_key: ^gateway_psk}
    end

    test "a new client gets the PSK public key the gateway's connection replies with", %{
      client: client,
      subject: subject,
      cidr_resource: cidr_resource,
      gateway: gateway,
      gateway_token: gateway_token
    } do
      socket = join_channel(client, subject, channel: PortalAPI.Client.V4.Channel)
      assert_push "init", _
      derive_psk(socket)
      :ok = connect_gateway_presence(gateway, gateway_token.id)
      {_client_secret, client_psk_public_key} = psk_key_pair()

      push(socket, "request_access", %{
        "resource_ids" => [cidr_resource.id],
        "psk_public_key" => client_psk_public_key
      })

      assert_receive {:authorize, {channel_pid, ref}, request}

      assert %{
               initiator_derives_psk: true,
               psk_public_key: ^client_psk_public_key,
               preshared_key: nil
             } = request

      reply =
        gateway |> authorized_by(request) |> Map.put(:psk_public_key, "GATEWAY_PSK_PUBLIC_KEY")

      send(channel_pid, {:authorized, ref, reply})

      assert_push "authorization_created",
                  %{gateway_psk_public_key: "GATEWAY_PSK_PUBLIC_KEY"} = created

      refute Map.has_key?(created, :preshared_key)
    end

    test "authorizes only the first named resource", %{
      account: account,
      group: group,
      site: site,
      client: client,
      subject: subject,
      cidr_resource: cidr_resource,
      gateway: gateway,
      gateway_token: gateway_token
    } do
      wide =
        cidr_resource_fixture(
          account: account,
          site: site,
          address: "192.168.0.0/16",
          filters: []
        )

      policy_fixture(account: account, group: group, resource: wide)

      socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      push(socket, "request_access", %{"resource_ids" => [wide.id, cidr_resource.id]})
      assert_receive {:authorize, {_channel_pid, _ref}, %{resource: %{id: wide_id}}}
      assert Ecto.UUID.load!(wide_id) == wide.id
    end

    test "fails with :not_found for a resource the client may not reach", %{
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      resource_id = Ecto.UUID.generate()
      push(socket, "request_access", %{"resource_ids" => [resource_id]})

      assert_push "authorization_creation_failed", %{
        reason: :not_found,
        resource_id: ^resource_id
      }
    end

    test "fails with :offline when no gateway serves the resource", %{
      client: client,
      subject: subject,
      cidr_resource: cidr_resource
    } do
      socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      push(socket, "request_access", %{"resource_ids" => [cidr_resource.id]})

      resource_id = cidr_resource.id

      assert_push "authorization_creation_failed", %{reason: :offline, resource_id: ^resource_id}
    end

    test "fails with :missing_address when a pool is named without an address", %{
      account: account,
      group: group,
      client: client,
      subject: subject
    } do
      subject = put_user_agent(subject, "Mac OS/14 apple-client/1.5.16")
      pool = own_devices_pool_resource_fixture(account: account)
      policy_fixture(account: account, group: group, resource: pool)

      socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      pool_id = pool.id
      push(socket, "request_access", %{"resource_ids" => [pool_id]})

      assert_push "authorization_creation_failed", %{
        reason: :missing_address,
        resource_id: ^pool_id
      }
    end

    test "is ignored on the v2 channel", %{
      client: client,
      subject: subject,
      cidr_resource: cidr_resource
    } do
      socket = join_channel(client, subject, channel: PortalAPI.Client.V2.Channel)
      assert_push "init", _

      push(socket, "request_access", %{"resource_ids" => [cidr_resource.id]})
      :sys.get_state(socket.channel_pid)

      refute_push "authorization_creation_failed", _
      refute_push "authorization_created", _
      refute_receive {:authorize, _, _}
    end
  end

  describe "handle_info/2 for PolicyAuthorization deletes on the initiating side" do
    setup %{account: account, actor: actor, group: group, subject: subject} do
      subject = put_user_agent(subject, "Mac OS/14 apple-client/1.5.16")

      target_client =
        client_fixture(account: account, actor: actor, name: "Device 42")
        |> fetch_device!()

      pool_resource = own_devices_pool_resource_fixture(account: account)
      policy_fixture(account: account, group: group, resource: pool_resource)

      %{subject: subject, target_client: target_client, pool_resource: pool_resource}
    end

    test "tells the initiator to drop its grant when the authorization goes away", %{
      account: account,
      actor: actor,
      group: group,
      client: client,
      subject: subject,
      target_client: target_client,
      pool_resource: pool_resource
    } do
      pa =
        Portal.PolicyAuthorizationFixtures.policy_authorization_fixture(
          account: account,
          client: client,
          gateway: target_client,
          resource: pool_resource,
          group: group,
          token: Portal.TokenFixtures.client_token_fixture(account: account, actor: actor)
        )

      socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      send(socket.channel_pid, %Changes.Change{lsn: 100, op: :delete, old_struct: pa})

      target_client_id = target_client.id
      pool_resource_id = pool_resource.id

      assert_push "reject_access", %{client_id: ^target_client_id, resource_id: ^pool_resource_id}

      expired = %{pa | expires_at: DateTime.add(DateTime.utc_now(), -60, :second)}
      send(socket.channel_pid, %Changes.Change{lsn: 101, op: :delete, old_struct: expired})
      :sys.get_state(socket.channel_pid)

      refute_push "reject_access", _
    end

    test "keeps the v2 initiator's grant handling unchanged when the authorization goes away", %{
      account: account,
      actor: actor,
      group: group,
      client: client,
      subject: subject,
      target_client: target_client,
      pool_resource: pool_resource
    } do
      pa =
        Portal.PolicyAuthorizationFixtures.policy_authorization_fixture(
          account: account,
          client: client,
          gateway: target_client,
          resource: pool_resource,
          group: group,
          token: Portal.TokenFixtures.client_token_fixture(account: account, actor: actor)
        )

      socket = join_channel(client, subject, channel: PortalAPI.Client.V2.Channel)
      assert_push "init", _

      send(socket.channel_pid, %Changes.Change{lsn: 100, op: :delete, old_struct: pa})
      :sys.get_state(socket.channel_pid)

      refute_push "reject_access", _
    end
  end

  describe "handle_info/2 :reject_access" do
    # Same eviction semantics as the gateway channel's :reject_access handler —
    # see `PortalAPI.Gateway.ChannelTest` for branch-by-branch coverage of
    # `reauthorize_deleted_policy_authorization`. Here we just verify the
    # client channel routes the new struct-shaped message correctly.

    test "with no other cached authz, pushes reject_access and clears the cache",
         %{
           client: client,
           subject: subject,
           account: account
         } do
      socket = join_channel(client, subject)
      assert_push "init", _

      initiating_client_id = Ecto.UUID.generate()
      resource_id = Ecto.UUID.generate()
      ghost_pa_id = Ecto.UUID.generate()
      expires_at = DateTime.utc_now() |> DateTime.add(3600, :second)

      :sys.replace_state(socket.channel_pid, fn state ->
        cache =
          Portal.Cache.Authorizations.put(
            state.assigns.authorizations_cache,
            ghost_pa_id,
            initiating_client_id,
            resource_id,
            expires_at
          )

        put_in(state.assigns.authorizations_cache, cache)
      end)

      policy_authorization = %Portal.PolicyAuthorization{
        id: ghost_pa_id,
        account_id: account.id,
        initiating_device_id: initiating_client_id,
        receiving_device_id: client.id,
        resource_id: resource_id,
        expires_at: expires_at
      }

      send(socket.channel_pid, {:reject_access, policy_authorization})
      :sys.get_state(socket.channel_pid)

      assert_push "reject_access", %{client_id: ^initiating_client_id, resource_id: ^resource_id}

      refute Map.has_key?(
               :sys.get_state(socket.channel_pid).assigns.authorizations_cache,
               Ecto.UUID.dump!(ghost_pa_id)
             )
    end
  end

  describe "authz durability timer (c2c)" do
    # See `PortalAPI.Gateway.ChannelTest` "authz durability timer" describe for
    # the full motivation. The c2c receiver runs the same protocol.

    test "on :confirm_authz_durability, cancels the timer", %{
      account: account,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _

      pa = %Portal.PolicyAuthorization{
        id: Ecto.UUID.generate(),
        account_id: account.id,
        initiating_device_id: Ecto.UUID.generate(),
        receiving_device_id: client.id,
        resource_id: Ecto.UUID.generate(),
        expires_at: DateTime.utc_now() |> DateTime.add(3600, :second)
      }

      generation = make_ref()

      ref =
        Process.send_after(
          socket.channel_pid,
          {:authz_durability_timeout, pa, generation},
          :timer.seconds(15)
        )

      :sys.replace_state(socket.channel_pid, fn state ->
        put_in(state.assigns[:authz_durability], %{pa.id => {generation, ref}})
      end)

      send(socket.channel_pid, {:confirm_authz_durability, pa.id})
      :sys.get_state(socket.channel_pid)

      state = :sys.get_state(socket.channel_pid)
      refute Map.has_key?(state.assigns.authz_durability, pa.id)
      refute_push "reject_access", _
    end

    test "timer expiry fires :authz_durability_timeout and runs the eviction", %{
      account: account,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _

      initiating_client_id = Ecto.UUID.generate()
      resource_id = Ecto.UUID.generate()

      pa = %Portal.PolicyAuthorization{
        id: Ecto.UUID.generate(),
        account_id: account.id,
        initiating_device_id: initiating_client_id,
        receiving_device_id: client.id,
        resource_id: resource_id,
        expires_at: DateTime.utc_now() |> DateTime.add(3600, :second)
      }

      generation = make_ref()

      :sys.replace_state(socket.channel_pid, fn state ->
        cache =
          Portal.Cache.Authorizations.put(
            state.assigns.authorizations_cache,
            pa.id,
            initiating_client_id,
            resource_id,
            pa.expires_at
          )

        ref =
          Process.send_after(
            socket.channel_pid,
            {:authz_durability_timeout, pa, generation},
            :timer.hours(1)
          )

        state
        |> put_in([Access.key!(:assigns), :authorizations_cache], cache)
        |> put_in([Access.key!(:assigns), :authz_durability], %{pa.id => {generation, ref}})
      end)

      send(socket.channel_pid, {:authz_durability_timeout, pa, generation})
      :sys.get_state(socket.channel_pid)

      assert_push "reject_access", %{client_id: ^initiating_client_id, resource_id: ^resource_id}

      refute Map.has_key?(
               :sys.get_state(socket.channel_pid).assigns.authorizations_cache,
               Ecto.UUID.dump!(pa.id)
             )
    end
  end

  describe "authorizations cache (inbound client-to-client)" do
    setup %{account: account, group: group, subject: subject} do
      subject = put_user_agent(subject, "Mac OS/14 apple-client/1.5.16")

      target_actor = actor_fixture(account: account)
      target_client = client_fixture(account: account, actor: target_actor) |> fetch_device!()

      target_subject =
        subject_fixture(
          account: account,
          actor: target_actor,
          type: :client,
          user_agent: "Mac OS/14 apple-client/1.5.16"
        )

      pool_resource =
        Portal.ResourceFixtures.device_pool_resource_fixture(
          account: account,
          devices: [target_client]
        )

      policy_fixture(account: account, group: group, resource: pool_resource)

      %{
        subject: subject,
        target_actor: target_actor,
        target_client: target_client,
        target_subject: target_subject,
        pool_resource: pool_resource
      }
    end

    test "an :authorize request puts the entry in the cache and pushes the resource view",
         %{
           target_client: target_client,
           target_subject: target_subject,
           client: initiating_client,
           pool_resource: pool_resource
         } do
      socket = join_channel(target_client, target_subject)
      assert_push "init", _

      policy_authorization_id = Ecto.UUID.generate()
      expires_at = DateTime.utc_now() |> DateTime.add(3600, :second)

      cacheable_resource = Portal.Cache.Cacheable.to_cache(pool_resource)
      ref = make_ref()

      rendered_subject = %{
        auth_provider_id: Ecto.UUID.generate(),
        actor_id: Ecto.UUID.generate(),
        actor_email: "alice@example.com",
        actor_name: "Alice"
      }

      send(socket.channel_pid, {
        :authorize,
        {self(), ref},
        %{
          initiator: %{
            id: initiating_client.id,
            name: initiating_client.name,
            slug: initiating_client.slug,
            public_key: "pk",
            ipv4: initiating_client.ipv4,
            ipv6: initiating_client.ipv6
          },
          preshared_key: "psk",
          ice_credentials: %{
            initiator: %{username: "u", password: "p"},
            receiver: %{username: "u", password: "p"}
          },
          resource: cacheable_resource,
          subject: rendered_subject,
          policy_authorization_id: policy_authorization_id,
          expires_at: expires_at,
          initiator_iceless_capable: false,
          responder_token: nil
        }
      })

      assert_push "client_device_access_authorized", payload
      assert payload.resource.id == pool_resource.id
      assert_receive {:authorized, ^ref, %{receiver_id: receiver_id}}
      assert receiver_id == target_client.id
      refute Map.has_key?(payload, :subject)
      assert payload.expires_at == DateTime.to_unix(expires_at, :second)
      refute Map.has_key?(payload, :policy_authorization_id)
      refute Map.has_key?(payload, :authorization_expires_at)

      state = :sys.get_state(socket.channel_pid)

      assert Portal.Cache.Authorizations.has_resource?(
               state.assigns.authorizations_cache,
               pool_resource.id
             )
    end

    test "hydrates authorizations cache on join from DB", %{
      target_client: target_client,
      target_subject: target_subject,
      client: initiating_client,
      pool_resource: pool_resource,
      account: account,
      target_actor: target_actor
    } do
      target_actor_token =
        Portal.TokenFixtures.client_token_fixture(account: account, actor: target_actor)

      Portal.PolicyAuthorizationFixtures.policy_authorization_fixture(
        account: account,
        client: initiating_client,
        gateway: target_client,
        resource: pool_resource,
        token: target_actor_token
      )

      socket = join_channel(target_client, target_subject)
      assert_push "init", _

      state = :sys.get_state(socket.channel_pid)
      cache = state.assigns.authorizations_cache

      assert Portal.Cache.Authorizations.has_resource?(cache, pool_resource.id)

      initiating_client_id = initiating_client.id
      pool_resource_id = pool_resource.id

      assert [{^initiating_client_id, ^pool_resource_id}] =
               Portal.Cache.Authorizations.all_pairs_for_resource(cache, pool_resource.id)
    end

    test "init payload includes inbound authorizations so reconnects rehydrate connlib", %{
      target_client: target_client,
      target_subject: target_subject,
      client: initiating_client,
      pool_resource: pool_resource,
      account: account,
      target_actor: target_actor
    } do
      target_actor_token =
        Portal.TokenFixtures.client_token_fixture(account: account, actor: target_actor)

      pa =
        Portal.PolicyAuthorizationFixtures.policy_authorization_fixture(
          account: account,
          client: initiating_client,
          gateway: target_client,
          resource: pool_resource,
          token: target_actor_token
        )

      join_channel(target_client, target_subject)

      initiating_client_id = initiating_client.id
      pool_resource_id = pool_resource.id
      expected_expires_at = DateTime.to_unix(pa.expires_at, :second)

      assert_push "init", %{authorizations: [authorization]}

      assert authorization == %{
               client_id: initiating_client_id,
               resource_id: pool_resource_id,
               expires_at: expected_expires_at
             }
    end

    test "prune_authorizations_cache drops expired entries", %{
      target_client: target_client,
      target_subject: target_subject,
      client: initiating_client,
      pool_resource: pool_resource
    } do
      socket = join_channel(target_client, target_subject)
      assert_push "init", _

      expired_at = DateTime.utc_now() |> DateTime.add(-3600, :second)
      pa_id = Ecto.UUID.generate()

      # Seed an entry that is already expired into the in-memory cache
      send(socket.channel_pid, {
        :authorize,
        {self(), make_ref()},
        %{
          initiator: %{
            id: initiating_client.id,
            name: initiating_client.name,
            slug: initiating_client.slug,
            public_key: "pk",
            ipv4: initiating_client.ipv4,
            ipv6: initiating_client.ipv6
          },
          preshared_key: "psk",
          ice_credentials: %{
            initiator: %{username: "u", password: "p"},
            receiver: %{username: "u", password: "p"}
          },
          resource: Portal.Cache.Cacheable.to_cache(pool_resource),
          subject: nil,
          policy_authorization_id: pa_id,
          expires_at: expired_at,
          initiator_iceless_capable: false,
          responder_token: nil
        }
      })

      assert_push "client_device_access_authorized", _

      state = :sys.get_state(socket.channel_pid)

      assert Portal.Cache.Authorizations.has_resource?(
               state.assigns.authorizations_cache,
               pool_resource.id
             )

      send(socket.channel_pid, :prune_authorizations_cache)

      state = :sys.get_state(socket.channel_pid)

      refute Portal.Cache.Authorizations.has_resource?(
               state.assigns.authorizations_cache,
               pool_resource.id
             )
    end

    test "policy_authorization delete with no replacement policy pushes reject_access",
         %{
           target_client: target_client,
           target_subject: target_subject,
           client: initiating_client,
           pool_resource: pool_resource,
           account: account,
           target_actor: target_actor,
           group: group
         } do
      target_actor_token =
        Portal.TokenFixtures.client_token_fixture(account: account, actor: target_actor)

      pa =
        Portal.PolicyAuthorizationFixtures.policy_authorization_fixture(
          account: account,
          client: initiating_client,
          gateway: target_client,
          resource: pool_resource,
          group: group,
          token: target_actor_token
        )

      socket = join_channel(target_client, target_subject)
      assert_push "init", _

      # Wipe the policy so the reauth attempt has nothing to fall back to.
      Portal.Repo.delete_all(from(p in Portal.Policy, where: p.resource_id == ^pool_resource.id))

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :delete,
        old_struct: pa
      })

      initiating_client_id = initiating_client.id
      pool_resource_id = pool_resource.id

      assert_push "reject_access",
                  %{
                    client_id: ^initiating_client_id,
                    resource_id: ^pool_resource_id
                  } = revoke_payload

      # Receiver-side revocation doesn't carry a reason — it just identifies the
      # connection to drop, mirroring the gateway's reject_access shape.
      refute Map.has_key?(revoke_payload, :reason)
      refute Map.has_key?(revoke_payload, :ipv4)
      refute Map.has_key?(revoke_payload, :ipv6)

      state = :sys.get_state(socket.channel_pid)

      refute Portal.Cache.Authorizations.has_resource?(
               state.assigns.authorizations_cache,
               pool_resource.id
             )
    end

    test "ignores a superseded authorization delete and rejects when the current one is deleted",
         %{
           target_client: target_client,
           target_subject: target_subject,
           client: initiating_client,
           pool_resource: pool_resource,
           account: account,
           target_actor: target_actor
         } do
      target_actor_token =
        Portal.TokenFixtures.client_token_fixture(account: account, actor: target_actor)

      current =
        Portal.PolicyAuthorizationFixtures.policy_authorization_fixture(
          account: account,
          client: initiating_client,
          gateway: target_client,
          resource: pool_resource,
          token: target_actor_token
        )

      socket = join_channel(target_client, target_subject)
      assert_push "init", _

      initiating_client_id = initiating_client.id
      pool_resource_id = pool_resource.id

      # A superseded authorization for the same pair (different id) — last-one-wins
      # means the cache holds `current`, so deleting the superseded one is a no-op.
      superseded = %Portal.PolicyAuthorization{
        id: Ecto.UUID.generate(),
        initiating_device_id: initiating_client.id,
        receiving_device_id: target_client.id,
        resource_id: pool_resource.id,
        expires_at: DateTime.utc_now() |> DateTime.add(3600, :second)
      }

      send(socket.channel_pid, %Changes.Change{lsn: 100, op: :delete, old_struct: superseded})
      :sys.get_state(socket.channel_pid)

      refute_push "reject_access", _

      assert Portal.Cache.Authorizations.has_resource?(
               :sys.get_state(socket.channel_pid).assigns.authorizations_cache,
               pool_resource.id
             )

      # Deleting the current authorization rejects the pair.
      send(socket.channel_pid, %Changes.Change{lsn: 101, op: :delete, old_struct: current})
      :sys.get_state(socket.channel_pid)

      assert_push "reject_access", %{
        client_id: ^initiating_client_id,
        resource_id: ^pool_resource_id
      }

      refute Portal.Cache.Authorizations.has_resource?(
               :sys.get_state(socket.channel_pid).assigns.authorizations_cache,
               pool_resource.id
             )
    end

    test "policy_authorization delete for an unknown entry is a no-op", %{
      target_client: target_client,
      target_subject: target_subject,
      client: initiating_client,
      pool_resource: pool_resource
    } do
      socket = join_channel(target_client, target_subject)
      assert_push "init", _

      stub_pa = %Portal.PolicyAuthorization{
        id: Ecto.UUID.generate(),
        initiating_device_id: initiating_client.id,
        receiving_device_id: target_client.id,
        resource_id: pool_resource.id
      }

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :delete,
        old_struct: stub_pa
      })

      refute_push "reject_access", _
      refute_push "access_authorization_expiry_updated", _

      state = :sys.get_state(socket.channel_pid)
      assert state.assigns.authorizations_cache == %{}
    end

    test "ignores DOWN messages from unrelated processes", %{
      target_client: target_client,
      target_subject: target_subject
    } do
      socket = join_channel(target_client, target_subject)
      assert_push "init", _

      stranger = spawn(fn -> :ok end)

      send(socket.channel_pid, {:DOWN, make_ref(), :process, stranger, :normal})

      assert :sys.get_state(socket.channel_pid)
    end

    test "resource filter change pushes resource_filters_updated when resource is in cache", %{
      target_client: target_client,
      target_subject: target_subject,
      client: initiating_client,
      pool_resource: pool_resource,
      account: account,
      target_actor: target_actor
    } do
      target_actor_token =
        Portal.TokenFixtures.client_token_fixture(account: account, actor: target_actor)

      Portal.PolicyAuthorizationFixtures.policy_authorization_fixture(
        account: account,
        client: initiating_client,
        gateway: target_client,
        resource: pool_resource,
        token: target_actor_token
      )

      socket = join_channel(target_client, target_subject)
      assert_push "init", _

      new_filters = [
        %Portal.Resource.Filter{protocol: :tcp, ports: ["443"]}
      ]

      updated_resource = %{pool_resource | filters: new_filters}

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :update,
        old_struct: pool_resource,
        struct: updated_resource
      })

      pool_resource_id = pool_resource.id

      assert_push "resource_filters_updated", %{
        id: ^pool_resource_id,
        filters: [%{protocol: :tcp, port_range_start: 443, port_range_end: 443}]
      }
    end

    test "resource filter change does not push when resource is not in authorizations cache", %{
      target_client: target_client,
      target_subject: target_subject,
      pool_resource: pool_resource
    } do
      socket = join_channel(target_client, target_subject)
      assert_push "init", _

      new_filters = [%Portal.Resource.Filter{protocol: :tcp, ports: ["8080"]}]

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :update,
        old_struct: pool_resource,
        struct: %{pool_resource | filters: new_filters}
      })

      refute_push "resource_filters_updated", _
    end

    test "resource update with unchanged filters does not push resource_filters_updated", %{
      target_client: target_client,
      target_subject: target_subject,
      client: initiating_client,
      pool_resource: pool_resource,
      account: account,
      target_actor: target_actor
    } do
      target_actor_token =
        Portal.TokenFixtures.client_token_fixture(account: account, actor: target_actor)

      Portal.PolicyAuthorizationFixtures.policy_authorization_fixture(
        account: account,
        client: initiating_client,
        gateway: target_client,
        resource: pool_resource,
        token: target_actor_token
      )

      socket = join_channel(target_client, target_subject)
      assert_push "init", _

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :update,
        old_struct: pool_resource,
        struct: %{pool_resource | name: "Renamed pool"}
      })

      refute_push "resource_filters_updated", _
    end
  end
end
