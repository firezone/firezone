defmodule PortalAPI.Client.Channel.DeviceAccessTest do
  use PortalAPI.Client.ChannelCase, async: true

  describe "handle_in/3 request_access for a device" do
    setup %{account: account, actor: actor, group: group, subject: subject} do
      subject = put_user_agent(subject, "Mac OS/14 apple-client/1.5.16")

      target_client =
        client_fixture(account: account, actor: actor, name: "Device 42")
        |> fetch_device!()

      target_subject =
        subject_fixture(
          account: account,
          actor: actor,
          type: :client,
          user_agent: "Mac OS/14 apple-client/1.5.16"
        )

      pool_resource = own_devices_pool_resource_fixture(account: account)

      policy_fixture(account: account, group: group, resource: pool_resource)

      %{
        subject: subject,
        target_client: target_client,
        target_subject: target_subject,
        pool_resource: pool_resource
      }
    end

    test "authorizes when the target IP belongs to one of the actor's own devices",
         %{
           client: client,
           subject: subject,
           target_client: target_client,
           target_subject: target_subject,
           pool_resource: pool_resource
         } do
      initiating_socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      join_channel(target_client, target_subject)
      assert_push "init", _

      target_ip = Portal.Types.INET.to_string(target_client.ipv4)
      target_client_id = target_client.id
      target_client_name = target_client.name
      target_client_slug = target_client.slug
      pool_id = pool_resource.id

      push(initiating_socket, "request_access", %{
        "resource_ids" => [pool_id],
        "ipv4" => target_ip
      })

      assert_push "client_device_access_authorized", %{
        client_id: ^target_client_id,
        client_name: ^target_client_name,
        client_slug: ^target_client_slug,
        resource_id: ^pool_id,
        ice_role: :controlling
      }

      assert_push "client_device_access_authorized", %{
        ice_role: :controlled,
        resource: %{id: ^pool_id, type: :static_device_pool}
      }
    end

    test "an old initiator gets the preshared key a new target derives", %{
      client: client,
      subject: subject,
      target_client: target_client,
      target_subject: target_subject,
      pool_resource: pool_resource
    } do
      initiating_socket = join_channel(client, subject, channel: PortalAPI.Client.V4.Channel)
      assert_push "init", _

      target_socket =
        join_channel(target_client, target_subject, channel: PortalAPI.Client.V4.Channel)

      assert_push "init", _
      derive_psk(target_socket)
      target_public_key = :sys.get_state(target_socket.channel_pid).assigns.client.public_key

      push(initiating_socket, "request_access", %{
        "resource_ids" => [pool_resource.id],
        "ipv4" => Portal.Types.INET.to_string(target_client.ipv4)
      })

      assert_push "client_device_access_authorized",
                  %{ice_role: :controlled, ref: signed_ref} = target_payload

      refute Map.has_key?(target_payload, :preshared_key)
      {target_secret, target_psk_public_key} = psk_key_pair()

      {:ok, target_psk} =
        Portal.Crypto.device_psk(
          target_secret,
          target_public_key,
          target_payload.client_public_key,
          target_payload.client_psk_public_key
        )

      push(target_socket, "client_device_authorization_created", %{
        "ref" => signed_ref,
        "psk_public_key" => target_psk_public_key
      })

      assert_push "client_device_access_authorized", %{
        ice_role: :controlling,
        preshared_key: ^target_psk
      }
    end

    test "a new initiator derives the preshared key an old target gets", %{
      client: client,
      subject: subject,
      target_client: target_client,
      target_subject: target_subject,
      pool_resource: pool_resource
    } do
      initiating_socket = join_channel(client, subject, channel: PortalAPI.Client.V4.Channel)
      assert_push "init", _
      derive_psk(initiating_socket)

      initiator_public_key =
        :sys.get_state(initiating_socket.channel_pid).assigns.client.public_key

      join_channel(target_client, target_subject, channel: PortalAPI.Client.V4.Channel)
      assert_push "init", _
      {initiator_secret, initiator_psk_public_key} = psk_key_pair()

      push(initiating_socket, "request_access", %{
        "resource_ids" => [pool_resource.id],
        "ipv4" => Portal.Types.INET.to_string(target_client.ipv4),
        "psk_public_key" => initiator_psk_public_key
      })

      assert_push "client_device_access_authorized", %{
        ice_role: :controlled,
        preshared_key: target_psk
      }

      assert_push "client_device_access_authorized", %{ice_role: :controlling} = initiator_payload
      refute Map.has_key?(initiator_payload, :preshared_key)

      assert Portal.Crypto.device_psk(
               initiator_secret,
               initiator_public_key,
               initiator_payload.client_public_key,
               initiator_payload.client_psk_public_key
             ) == {:ok, target_psk}
    end

    test "a new initiator is told the public key an old target connected with, not the one presence has",
         %{
           account: account,
           client: client,
           subject: subject,
           target_client: target_client,
           target_subject: target_subject,
           pool_resource: pool_resource
         } do
      initiating_socket = join_channel(client, subject, channel: PortalAPI.Client.V4.Channel)
      assert_push "init", _
      derive_psk(initiating_socket)

      initiator_public_key =
        :sys.get_state(initiating_socket.channel_pid).assigns.client.public_key

      target_socket =
        join_channel(target_client, target_subject, channel: PortalAPI.Client.V4.Channel)

      assert_push "init", _
      target_public_key = :sys.get_state(target_socket.channel_pid).assigns.client.public_key

      # The presence of a target that reconnected with a new key can still hold its old one.
      {:ok, _ref} =
        Presence.update(
          target_socket.channel_pid,
          Presence.Devices.Account.topic(account.id),
          target_client.id,
          &%{&1 | public_key: generate_public_key()}
        )

      {initiator_secret, initiator_psk_public_key} = psk_key_pair()

      push(initiating_socket, "request_access", %{
        "resource_ids" => [pool_resource.id],
        "ipv4" => Portal.Types.INET.to_string(target_client.ipv4),
        "psk_public_key" => initiator_psk_public_key
      })

      assert_push "client_device_access_authorized", %{
        ice_role: :controlled,
        preshared_key: target_psk
      }

      assert_push "client_device_access_authorized", %{ice_role: :controlling} = initiator_payload

      assert initiator_payload.client_public_key == target_public_key

      assert Portal.Crypto.device_psk(
               initiator_secret,
               initiator_public_key,
               initiator_payload.client_public_key,
               initiator_payload.client_psk_public_key
             ) == {:ok, target_psk}
    end

    test "grants the first named pool that holds the device", %{
      account: account,
      group: group,
      client: client,
      subject: subject,
      target_client: target_client,
      target_subject: target_subject,
      pool_resource: own_pool
    } do
      stranger = client_fixture(account: account) |> fetch_device!()
      strangers_pool = device_pool_resource_fixture(account: account, devices: [stranger])
      policy_fixture(account: account, group: group, resource: strangers_pool)
      all_pool = all_devices_pool_resource_fixture(account: account)
      policy_fixture(account: account, group: group, resource: all_pool)

      initiating_socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      join_channel(target_client, target_subject)
      assert_push "init", _

      target_ip = Portal.Types.INET.to_string(target_client.ipv4)
      own_pool_id = own_pool.id
      all_pool_id = all_pool.id

      push(initiating_socket, "request_access", %{
        "resource_ids" => [strangers_pool.id, all_pool.id, own_pool.id],
        "ipv4" => target_ip
      })

      assert_push "client_device_access_authorized", %{
        resource_id: ^all_pool_id,
        ice_role: :controlling
      }

      push(initiating_socket, "request_access", %{
        "resource_ids" => [own_pool.id, all_pool.id],
        "ipv4" => target_ip
      })

      assert_push "client_device_access_authorized", %{
        resource_id: ^own_pool_id,
        ice_role: :controlling
      }
    end

    test "denies with :forbidden when no named pool holds the device", %{
      account: account,
      group: group,
      client: client,
      subject: subject,
      target_client: target_client,
      target_subject: target_subject,
      pool_resource: pool_resource
    } do
      stranger = client_fixture(account: account) |> fetch_device!()
      strangers_pool = device_pool_resource_fixture(account: account, devices: [stranger])
      policy_fixture(account: account, group: group, resource: strangers_pool)
      unauthorized_pool = all_devices_pool_resource_fixture(account: account)

      initiating_socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      join_channel(target_client, target_subject)
      assert_push "init", _

      target_ip = Portal.Types.INET.to_string(target_client.ipv4)

      push(initiating_socket, "request_access", %{
        "resource_ids" => [strangers_pool.id, unauthorized_pool.id, Ecto.UUID.generate()],
        "ipv4" => target_ip
      })

      assert_push "client_device_access_denied", %{ipv4: ^target_ip, reason: :forbidden}
      refute_push "client_device_access_authorized", _

      push(initiating_socket, "request_access", %{
        "resource_ids" => [pool_resource.id],
        "ipv4" => target_ip
      })

      assert_push "client_device_access_authorized", _
    end

    test "authorizes through a group pool from the target's presence", %{
      account: account,
      group: group,
      client: client,
      subject: subject
    } do
      engineering = group_fixture(account: account)
      engineer = actor_fixture(account: account)
      target_client = client_fixture(account: account, actor: engineer) |> fetch_device!()

      target_subject =
        subject_fixture(
          account: account,
          actor: engineer,
          type: :client,
          user_agent: "Mac OS/14 apple-client/1.5.16"
        )

      pool = actor_group_pool_resource_fixture(account: account, group: engineering)
      policy_fixture(account: account, group: group, resource: pool)

      initiating_socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      target_socket = join_channel(target_client, target_subject)
      assert_push "init", _

      target_ip = Portal.Types.INET.to_string(target_client.ipv4)
      pool_id = pool.id

      push(initiating_socket, "request_access", %{
        "resource_ids" => [pool_id],
        "ipv4" => target_ip
      })

      assert_push "client_device_access_denied", %{ipv4: ^target_ip, reason: :forbidden}

      membership = membership_fixture(account: account, actor: engineer, group: engineering)
      send(target_socket.channel_pid, %Changes.Change{lsn: 100, op: :insert, struct: membership})
      :sys.get_state(target_socket.channel_pid)

      push(initiating_socket, "request_access", %{
        "resource_ids" => [pool_id],
        "ipv4" => target_ip
      })

      assert_push "client_device_access_authorized", %{
        resource_id: ^pool_id,
        ice_role: :controlling
      }
    end

    test "denies once the target leaves the group", %{
      account: account,
      group: group,
      client: client,
      subject: subject
    } do
      engineering = group_fixture(account: account)
      engineer = actor_fixture(account: account)
      membership = membership_fixture(account: account, actor: engineer, group: engineering)
      target_client = client_fixture(account: account, actor: engineer) |> fetch_device!()

      target_subject =
        subject_fixture(
          account: account,
          actor: engineer,
          type: :client,
          user_agent: "Mac OS/14 apple-client/1.5.16"
        )

      pool = actor_group_pool_resource_fixture(account: account, group: engineering)
      policy_fixture(account: account, group: group, resource: pool)

      initiating_socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      target_socket = join_channel(target_client, target_subject)
      assert_push "init", _

      target_ip = Portal.Types.INET.to_string(target_client.ipv4)
      pool_id = pool.id

      push(initiating_socket, "request_access", %{
        "resource_ids" => [pool_id],
        "ipv4" => target_ip
      })

      assert_push "client_device_access_authorized", %{
        resource_id: ^pool_id,
        ice_role: :controlling
      }

      send(target_socket.channel_pid, %Changes.Change{
        lsn: 101,
        op: :delete,
        old_struct: membership
      })

      :sys.get_state(target_socket.channel_pid)

      push(initiating_socket, "request_access", %{
        "resource_ids" => [pool_id],
        "ipv4" => target_ip
      })

      assert_push "client_device_access_denied", %{ipv4: ^target_ip, reason: :forbidden}
    end

    test "authorizes a device that joined the account after the pool was created", %{
      account: account,
      group: group,
      client: client,
      subject: subject
    } do
      pool = all_devices_pool_resource_fixture(account: account)
      policy_fixture(account: account, group: group, resource: pool)

      initiating_socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      newcomer = actor_fixture(account: account)
      newcomer_client = client_fixture(account: account, actor: newcomer) |> fetch_device!()

      newcomer_subject =
        subject_fixture(
          account: account,
          actor: newcomer,
          type: :client,
          user_agent: "Mac OS/14 apple-client/1.5.16"
        )

      join_channel(newcomer_client, newcomer_subject)
      assert_push "init", _

      target_ip = Portal.Types.INET.to_string(newcomer_client.ipv4)
      pool_id = pool.id

      push(initiating_socket, "request_access", %{
        "resource_ids" => [pool_id],
        "ipv4" => target_ip
      })

      assert_push "client_device_access_authorized", %{
        resource_id: ^pool_id,
        ice_role: :controlling
      }
    end

    test "denies with :offline when the device is in a named pool but not connected", %{
      client: client,
      subject: subject,
      target_client: target_client,
      pool_resource: pool_resource
    } do
      initiating_socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      target_ip = Portal.Types.INET.to_string(target_client.ipv4)
      target_client_id = target_client.id

      push(initiating_socket, "request_access", %{
        "resource_ids" => [pool_resource.id],
        "ipv4" => target_ip
      })

      assert_push "client_device_access_denied", %{
        client_id: ^target_client_id,
        ipv4: ^target_ip,
        reason: :offline
      }
    end

    test "denies with :forbidden when an offline device is in none of the named pools", %{
      account: account,
      group: group,
      client: client,
      subject: subject
    } do
      stranger = client_fixture(account: account) |> fetch_device!()
      another = client_fixture(account: account) |> fetch_device!()
      pool = device_pool_resource_fixture(account: account, devices: [another])
      policy_fixture(account: account, group: group, resource: pool)

      initiating_socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      stranger_ip = Portal.Types.INET.to_string(stranger.ipv4)

      push(initiating_socket, "request_access", %{
        "resource_ids" => [pool.id],
        "ipv4" => stranger_ip
      })

      assert_push "client_device_access_denied",
                  %{ipv4: ^stranger_ip, reason: :forbidden} = denied

      refute Map.has_key?(denied, :client_id)
    end

    test "denies with :forbidden for the requesting device itself", %{
      client: client,
      subject: subject,
      pool_resource: pool_resource
    } do
      initiating_socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      own_ip = Portal.Types.INET.to_string(client.ipv4)

      push(initiating_socket, "request_access", %{
        "resource_ids" => [pool_resource.id],
        "ipv4" => own_ip
      })

      assert_push "client_device_access_denied", %{ipv4: ^own_ip, reason: :forbidden}
    end

    test "ignores the pools named past the limit", %{
      client: client,
      subject: subject,
      target_client: target_client,
      target_subject: target_subject,
      pool_resource: pool_resource
    } do
      initiating_socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      join_channel(target_client, target_subject)
      assert_push "init", _

      target_ip = Portal.Types.INET.to_string(target_client.ipv4)
      pool_id = pool_resource.id
      unknown_id = Ecto.UUID.generate()

      push(initiating_socket, "request_access", %{
        "resource_ids" => List.duplicate(unknown_id, 1_024) ++ [pool_id],
        "ipv4" => target_ip
      })

      assert_push "client_device_access_denied", %{ipv4: ^target_ip, reason: :forbidden}

      push(initiating_socket, "request_access", %{
        "resource_ids" => List.duplicate(unknown_id, 1_023) ++ [pool_id, pool_id],
        "ipv4" => target_ip
      })

      assert_push "client_device_access_authorized", %{
        resource_id: ^pool_id,
        ice_role: :controlling
      }
    end

    test "denies malformed requests", %{
      client: client,
      subject: subject,
      target_client: target_client
    } do
      initiating_socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      target_ip = Portal.Types.INET.to_string(target_client.ipv4)

      push(initiating_socket, "request_access", %{"ipv4" => target_ip})

      assert_push "client_device_access_denied", %{
        ipv4: ^target_ip,
        reason: :missing_resource_ids
      }

      push(initiating_socket, "request_access", %{"resource_ids" => [], "ipv4" => target_ip})

      assert_push "client_device_access_denied", %{
        ipv4: ^target_ip,
        reason: :missing_resource_ids
      }

      push(initiating_socket, "request_access", %{"resource_ids" => ["nope"], "ipv4" => target_ip})

      assert_push "client_device_access_denied", %{
        ipv4: ^target_ip,
        reason: :invalid_resource_ids
      }

      push(initiating_socket, "request_access", %{
        "resource_ids" => [Ecto.UUID.generate()],
        "ipv4" => "300.1.1.1"
      })

      assert_push "client_device_access_denied", %{ipv4: "300.1.1.1", reason: :invalid_address}
    end

    test "denies when the target IP belongs to another actor's device",
         %{
           account: account,
           client: client,
           subject: subject,
           pool_resource: pool_resource
         } do
      stranger_actor = actor_fixture(account: account)

      stranger =
        client_fixture(account: account, actor: stranger_actor, name: "Stranger 42")
        |> fetch_device!()

      stranger_subject =
        subject_fixture(
          account: account,
          actor: stranger_actor,
          type: :client,
          user_agent: "Mac OS/14 apple-client/1.5.16"
        )

      initiating_socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      join_channel(stranger, stranger_subject)
      assert_push "init", _

      stranger_ip = Portal.Types.INET.to_string(stranger.ipv4)

      push(initiating_socket, "request_access", %{
        "resource_ids" => [pool_resource.id],
        "ipv4" => stranger_ip
      })

      assert_push "client_device_access_denied", %{ipv4: ^stranger_ip, reason: :forbidden}
    end

    test "authorizes when the target IPv6 belongs to one of the actor's own devices",
         %{
           client: client,
           subject: subject,
           target_client: target_client,
           target_subject: target_subject,
           pool_resource: pool_resource
         } do
      initiating_socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      join_channel(target_client, target_subject)
      assert_push "init", _

      target_ipv6 = Portal.Types.INET.to_string(target_client.ipv6)
      target_client_id = target_client.id

      push(initiating_socket, "request_access", %{
        "resource_ids" => [pool_resource.id],
        "ipv6" => target_ipv6
      })

      assert_push "client_device_access_authorized", %{
        client_id: ^target_client_id,
        ice_role: :controlling
      }
    end

    @tag device_lookup_constant_time: 500
    test "refuses at a constant time however much work the answer took", %{
      account: account,
      client: client,
      subject: subject,
      target_client: target_client,
      pool_resource: pool_resource
    } do
      stranger_actor = actor_fixture(account: account)
      stranger = client_fixture(account: account, actor: stranger_actor) |> fetch_device!()

      stranger_subject =
        subject_fixture(
          account: account,
          actor: stranger_actor,
          type: :client,
          user_agent: "Mac OS/14 apple-client/1.5.16"
        )

      initiating_socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      join_channel(stranger, stranger_subject)
      assert_push "init", _

      # The target is the actor's own device and offline, so a pool holds it and the answer
      # needs one read. The stranger is online, so refusing it needs none. The unused address
      # matches nothing and needs one read. Only the refusals are padded.
      {offline, offline_payload} =
        time_access(initiating_socket, pool_resource.id, target_client.ipv4)

      {online_refusal, _} = time_access(initiating_socket, pool_resource.id, stranger.ipv4)
      {unused_refusal, _} = time_access(initiating_socket, pool_resource.id, "100.64.255.99")

      assert offline_payload.reason == :offline
      assert offline < 400
      assert online_refusal >= 450
      assert unused_refusal >= 450
    end

    test "answers an address no device holds the same as one it may not reach", %{
      account: account,
      client: client,
      subject: subject,
      pool_resource: pool_resource
    } do
      stranger =
        client_fixture(account: account, actor: actor_fixture(account: account))
        |> fetch_device!()

      initiating_socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      orphan_ip = "100.64.255.99"
      stranger_ip = Portal.Types.INET.to_string(stranger.ipv4)

      push(initiating_socket, "request_access", %{
        "resource_ids" => [pool_resource.id],
        "ipv4" => orphan_ip
      })

      assert_push "client_device_access_denied",
                  %{ipv4: ^orphan_ip, reason: :forbidden} = orphan_denial

      push(initiating_socket, "request_access", %{
        "resource_ids" => [pool_resource.id],
        "ipv4" => stranger_ip
      })

      assert_push "client_device_access_denied", %{ipv4: ^stranger_ip} = stranger_denial

      assert Map.delete(orphan_denial, :ipv4) == Map.delete(stranger_denial, :ipv4)
      refute Map.has_key?(stranger_denial, :client_id)
    end

    test "persists a policy_authorization on success", %{
      client: client,
      subject: subject,
      target_client: target_client,
      target_subject: target_subject,
      pool_resource: pool_resource
    } do
      initiating_socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      join_channel(target_client, target_subject)
      assert_push "init", _

      target_ip = Portal.Types.INET.to_string(target_client.ipv4)

      push(initiating_socket, "request_access", %{
        "resource_ids" => [pool_resource.id],
        "ipv4" => target_ip
      })

      assert_push "client_device_access_authorized", _

      :sys.get_state(initiating_socket.channel_pid)
      Portal.Queue.flush(Portal.Queue.name(:policy_authorization_queue))

      pa =
        Portal.Repo.one(
          from(p in Portal.PolicyAuthorization,
            where: p.resource_id == ^pool_resource.id,
            where: p.initiating_device_id == ^client.id,
            where: p.receiving_device_id == ^target_client.id
          )
        )

      assert %Portal.PolicyAuthorization{} = pa
    end

    # End-to-end ordering test for the c2c path. Same shape as the
    # `delivers :authorize to the gateway before :reject_access` test for gateway
    # flows. We register the test pid as the c2c receiver in `:pg` (instead
    # of joining a real target channel) so we can directly observe the order
    # of `:authorize` and `:reject_access` at the
    # receiver. The Queue-level test in `Portal.QueueTest` already asserts
    # both sends originate from the same Queue pid.
    test "delivers :authorize to the target before :reject_access on FK violation",
         %{
           client: client,
           subject: subject,
           target_client: target_client,
           target_subject: target_subject,
           pool_resource: pool_resource
         } do
      target_client_id = target_client.id

      # Manually place the target in presence (so the initiator's flow finds
      # it as online) and register the test pid as the `:pg` receiver for
      # target_client_id so we capture both messages at the same process.
      session_meta = %{
        ipv4: target_client.ipv4.address,
        ipv6: target_client.ipv6.address,
        name: target_client.name,
        public_key: Portal.DeviceFixtures.generate_public_key(),
        psk_base: target_client.psk_base,
        remote_ip: %Postgrex.INET{address: {100, 64, 0, 99}},
        version: "1.5.16",
        user_agent: "Mac OS/14 apple-client/1.5.16",
        group_ids: []
      }

      :ok =
        Presence.Devices.connect(
          target_client,
          target_subject.credential.id,
          session_meta
        )

      :ok = PG.register(target_client_id)

      initiating_socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      target_ip = Portal.Types.INET.to_string(target_client.ipv4)

      push(initiating_socket, "request_access", %{
        "resource_ids" => [pool_resource.id],
        "ipv4" => target_ip
      })

      assert_receive {:authorize, {_ack_to, _ref}, _allow_payload}

      # Force the queued insert to fail by deleting the policy that grants this
      # authorization. After flush, on_failed must fire reject_access for the
      # orphaned entry — if the channel ever bypasses Queue.enqueue for this
      # call site, the row would not be buffered and no reject would arrive.
      policy =
        Portal.Repo.one!(from(p in Portal.Policy, where: p.resource_id == ^pool_resource.id))

      Portal.Repo.delete!(policy)
      Portal.Queue.flush(Portal.Queue.name(:policy_authorization_queue))

      client_id = client.id
      pool_resource_id = pool_resource.id
      assert_receive {:reject_access, %Portal.PolicyAuthorization{} = pa}
      assert pa.initiating_device_id == client_id
      assert pa.resource_id == pool_resource_id
    end

    test "does not release the initiator until the target channel acks", %{
      client: client,
      subject: subject,
      target_client: target_client,
      target_subject: target_subject,
      pool_resource: pool_resource
    } do
      target_client_id = target_client.id

      session_meta = %{
        ipv4: target_client.ipv4.address,
        ipv6: target_client.ipv6.address,
        name: target_client.name,
        public_key: Portal.DeviceFixtures.generate_public_key(),
        psk_base: target_client.psk_base,
        remote_ip: %Postgrex.INET{address: {100, 64, 0, 99}},
        version: "1.5.16",
        user_agent: "Mac OS/14 apple-client/1.5.16",
        group_ids: []
      }

      :ok = Presence.Devices.connect(target_client, target_subject.credential.id, session_meta)
      # Test pid stands in for the target's channel so we can capture (and
      # withhold) the ack.
      :ok = PG.register(target_client_id)

      initiating_socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      target_ip = Portal.Types.INET.to_string(target_client.ipv4)

      push(initiating_socket, "request_access", %{
        "resource_ids" => [pool_resource.id],
        "ipv4" => target_ip
      })

      assert_receive {:authorize, {ack_to, ref}, _payload}

      # The initiator must not be released before the target acks.
      refute_push "client_device_access_authorized", _, 200

      target_client_name = target_client.name
      target_client_slug = target_client.slug

      send(
        ack_to,
        {:authorized, ref,
         %{
           use_iceless: false,
           measure_path_mtu: false,
           name: target_client_name,
           slug: target_client_slug,
           public_key: session_meta.public_key
         }}
      )

      assert_push "client_device_access_authorized", %{
        client_id: ^target_client_id,
        client_name: ^target_client_name,
        client_slug: ^target_client_slug,
        ice_role: :controlling
      }
    end

    test "releases the initiator on an :authorized reply from the target", %{
      client: client,
      subject: subject,
      target_client: target_client,
      target_subject: target_subject,
      pool_resource: pool_resource
    } do
      target_client_id = target_client.id

      session_meta = %{
        ipv4: target_client.ipv4.address,
        ipv6: target_client.ipv6.address,
        name: target_client.name,
        public_key: Portal.DeviceFixtures.generate_public_key(),
        psk_base: target_client.psk_base,
        remote_ip: %Postgrex.INET{address: {100, 64, 0, 99}},
        version: "1.5.16",
        user_agent: "Mac OS/14 apple-client/1.5.16",
        group_ids: []
      }

      :ok = Presence.Devices.connect(target_client, target_subject.credential.id, session_meta)
      :ok = PG.register(target_client_id)

      initiating_socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      target_ip = Portal.Types.INET.to_string(target_client.ipv4)

      push(initiating_socket, "request_access", %{
        "resource_ids" => [pool_resource.id],
        "ipv4" => target_ip
      })

      assert_receive {:authorize, {ack_to, ref}, _payload}
      refute_push "client_device_access_authorized", _, 100

      target_client_name = target_client.name
      target_client_slug = target_client.slug

      send(
        ack_to,
        {:authorized, ref,
         %{
           receiver_id: target_client_id,
           resource_id: pool_resource.id,
           site_id: nil,
           name: target_client_name,
           slug: target_client_slug,
           public_key: session_meta.public_key,
           ipv4: target_client.ipv4,
           ipv6: target_client.ipv6,
           preshared_key: "PSK",
           ice_credentials: %{},
           use_iceless: false,
           measure_path_mtu: false
         }}
      )

      assert_push "client_device_access_authorized", %{
        client_id: ^target_client_id,
        client_name: ^target_client_name,
        client_slug: ^target_client_slug,
        ice_role: :controlling,
        use_iceless: false
      }
    end

    test "pushes an :authorize request to the target and replies :authorized at once", %{
      client: client,
      target_client: target_client,
      target_subject: target_subject,
      pool_resource: pool_resource
    } do
      target_socket =
        join_channel(target_client, target_subject, channel: PortalAPI.Client.V3.Channel)

      assert_push "init", _

      ref = make_ref()
      client_id = client.id
      target_client_id = target_client.id
      pool_resource_id = pool_resource.id

      ice_credentials = %{
        initiator: %{username: "A", password: "B"},
        receiver: %{username: "C", password: "D"}
      }

      send(
        target_socket.channel_pid,
        {:authorize, {self(), ref},
         %{
           initiator: %{
             id: client.id,
             name: client.name,
             slug: client.slug,
             public_key: client.public_key,
             ipv4: client.ipv4,
             ipv6: client.ipv6,
             user_agent: "Mac OS/14 apple-client/1.5.16"
           },
           subject: %{},
           resource: Portal.Cache.Cacheable.to_cache(pool_resource),
           policy_authorization_id: Ecto.UUID.generate(),
           expires_at: DateTime.add(DateTime.utc_now(), 30, :second),
           preshared_key: "PSK",
           ice_credentials: ice_credentials,
           responder_token: "TOKEN",
           initiator_iceless_capable: false
         }}
      )

      assert_push "client_device_access_authorized", %{
        client_id: ^client_id,
        preshared_key: "PSK",
        local_ice_credentials: %{username: "C"},
        remote_ice_credentials: %{username: "A"},
        ice_role: :controlled,
        resource: %{id: ^pool_resource_id},
        flow_logs_ingest_token: "TOKEN",
        use_iceless: false
      }

      assert_receive {:authorized, ^ref, reply}
      assert reply.receiver_id == target_client_id
      assert reply.resource_id == pool_resource_id
      assert reply.name == target_client.name
      assert reply.slug == target_client.slug
      refute reply.use_iceless
    end

    test "a target that derives preshared keys gets the initiator's PSK public key and replies on its ack",
         %{
           client: client,
           target_client: target_client,
           target_subject: target_subject,
           pool_resource: pool_resource
         } do
      target_socket =
        join_channel(target_client, target_subject, channel: PortalAPI.Client.V4.Channel)

      assert_push "init", _
      derive_psk(target_socket)
      push(target_socket, "set_snownet_capabilities", %{"path_mtu" => true})

      ref = make_ref()
      client_id = client.id

      send(
        target_socket.channel_pid,
        {:authorize, {self(), ref},
         %{
           initiator: %{
             id: client.id,
             name: client.name,
             slug: client.slug,
             public_key: client.public_key,
             ipv4: client.ipv4,
             ipv6: client.ipv6,
             user_agent: "Mac OS/14 apple-client/1.5.16"
           },
           subject: %{},
           resource: Portal.Cache.Cacheable.to_cache(pool_resource),
           policy_authorization_id: Ecto.UUID.generate(),
           expires_at: DateTime.add(DateTime.utc_now(), 30, :second),
           preshared_key: "PSK",
           psk_public_key: "INITIATOR_PSK_PUBLIC_KEY",
           ice_credentials: %{
             initiator: %{username: "A", password: "B"},
             receiver: %{username: "C", password: "D"}
           },
           responder_token: "TOKEN",
           initiator_iceless_capable: false,
           initiator_path_mtu_capable: true
         }}
      )

      assert_push "client_device_access_authorized", %{ref: signed_ref} = payload
      assert %{client_id: ^client_id, client_psk_public_key: "INITIATOR_PSK_PUBLIC_KEY"} = payload

      assert %{local_ice_credentials: %{username: "C"}, remote_ice_credentials: %{username: "A"}} =
               payload

      refute Map.has_key?(payload, :preshared_key)
      refute_receive {:authorized, ^ref, _reply}

      push(target_socket, "client_device_authorization_created", %{
        "ref" => signed_ref,
        "psk_public_key" => "TARGET_PSK_PUBLIC_KEY"
      })

      assert_receive {:authorized, ^ref, reply}
      assert reply.psk_public_key == "TARGET_PSK_PUBLIC_KEY"
      assert reply.measure_path_mtu
      assert reply.ice_credentials.initiator.username == "A"
    end

    test "an initiator that derives preshared keys gets the target's PSK public key", %{
      client: client,
      subject: subject,
      target_client: target_client,
      target_subject: target_subject,
      pool_resource: pool_resource
    } do
      session_meta = %{
        ipv4: target_client.ipv4.address,
        ipv6: target_client.ipv6.address,
        name: target_client.name,
        public_key: Portal.DeviceFixtures.generate_public_key(),
        psk_base: target_client.psk_base,
        remote_ip: %Postgrex.INET{address: {100, 64, 0, 99}},
        version: "1.5.16",
        user_agent: "Mac OS/14 apple-client/1.5.16",
        group_ids: []
      }

      :ok = Presence.Devices.connect(target_client, target_subject.credential.id, session_meta)
      :ok = PG.register(target_client.id)

      initiating_socket = join_channel(client, subject, channel: PortalAPI.Client.V4.Channel)
      assert_push "init", _
      derive_psk(initiating_socket)

      push(initiating_socket, "request_access", %{
        "resource_ids" => [pool_resource.id],
        "ipv4" => Portal.Types.INET.to_string(target_client.ipv4),
        "psk_public_key" => "INITIATOR_PSK_PUBLIC_KEY"
      })

      assert_receive {:authorize, {ack_to, ref}, request}
      assert request.psk_public_key == "INITIATOR_PSK_PUBLIC_KEY"

      send(
        ack_to,
        {:authorized, ref,
         %{
           use_iceless: false,
           name: target_client.name,
           slug: target_client.slug,
           public_key: session_meta.public_key,
           psk_public_key: "TARGET_PSK_PUBLIC_KEY"
         }}
      )

      assert_push "client_device_access_authorized", payload
      assert payload.client_psk_public_key == "TARGET_PSK_PUBLIC_KEY"
      refute Map.has_key?(payload, :preshared_key)
    end

    test "forwards the initiator's ICE candidates to the target only after the ack", %{
      client: client,
      subject: subject,
      target_client: target_client,
      target_subject: target_subject,
      pool_resource: pool_resource
    } do
      target_client_id = target_client.id

      session_meta = %{
        ipv4: target_client.ipv4.address,
        ipv6: target_client.ipv6.address,
        name: target_client.name,
        public_key: Portal.DeviceFixtures.generate_public_key(),
        psk_base: target_client.psk_base,
        remote_ip: %Postgrex.INET{address: {100, 64, 0, 99}},
        version: "1.5.16",
        user_agent: "Mac OS/14 apple-client/1.5.16",
        group_ids: []
      }

      :ok = Presence.Devices.connect(target_client, target_subject.credential.id, session_meta)
      :ok = PG.register(target_client_id)

      initiating_socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      target_ip = Portal.Types.INET.to_string(target_client.ipv4)

      push(initiating_socket, "request_access", %{
        "resource_ids" => [pool_resource.id],
        "ipv4" => target_ip
      })

      assert_receive {:authorize, {ack_to, ref}, _payload}

      push(initiating_socket, "new_client_ice_candidates", %{
        "candidates" => ["before-ack"],
        "client_id" => target_client_id
      })

      refute_receive {:ice_candidates, %{type: :client, id: _}, _}, 200

      send(
        ack_to,
        {:authorized, ref,
         %{
           use_iceless: false,
           measure_path_mtu: false,
           name: target_client.name,
           slug: target_client.slug,
           public_key: session_meta.public_key
         }}
      )

      assert_push "client_device_access_authorized", %{client_id: ^target_client_id}

      push(initiating_socket, "new_client_ice_candidates", %{
        "candidates" => ["after-ack"],
        "client_id" => target_client_id
      })

      client_id = client.id
      assert_receive {:ice_candidates, %{type: :client, id: ^client_id}, ["after-ack"]}
    end

    test "stops forwarding the initiator's ICE candidates when the authorization fails to persist",
         %{
           client: client,
           subject: subject,
           target_client: target_client,
           target_subject: target_subject,
           pool_resource: pool_resource
         } do
      target_client_id = target_client.id

      session_meta = %{
        ipv4: target_client.ipv4.address,
        ipv6: target_client.ipv6.address,
        name: target_client.name,
        public_key: Portal.DeviceFixtures.generate_public_key(),
        psk_base: target_client.psk_base,
        remote_ip: %Postgrex.INET{address: {100, 64, 0, 99}},
        version: "1.5.16",
        user_agent: "Mac OS/14 apple-client/1.5.16",
        group_ids: []
      }

      :ok = Presence.Devices.connect(target_client, target_subject.credential.id, session_meta)
      :ok = PG.register(target_client_id)

      initiating_socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      target_ip = Portal.Types.INET.to_string(target_client.ipv4)

      push(initiating_socket, "request_access", %{
        "resource_ids" => [pool_resource.id],
        "ipv4" => target_ip
      })

      assert_receive {:authorize, {ack_to, ref}, _payload}

      send(
        ack_to,
        {:authorized, ref,
         %{
           use_iceless: false,
           measure_path_mtu: false,
           name: target_client.name,
           slug: target_client.slug,
           public_key: session_meta.public_key
         }}
      )

      assert_push "client_device_access_authorized", %{client_id: ^target_client_id}

      push(initiating_socket, "new_client_ice_candidates", %{
        "candidates" => ["before-failure"],
        "client_id" => target_client_id
      })

      client_id = client.id
      assert_receive {:ice_candidates, %{type: :client, id: ^client_id}, ["before-failure"]}

      policy =
        Portal.Repo.one!(from(p in Portal.Policy, where: p.resource_id == ^pool_resource.id))

      Portal.Repo.delete!(policy)
      Portal.Queue.flush(Portal.Queue.name(:policy_authorization_queue))

      assert_receive {:reject_access,
                      %Portal.PolicyAuthorization{initiating_device_id: ^client_id}}

      push(initiating_socket, "new_client_ice_candidates", %{
        "candidates" => ["after-failure"],
        "client_id" => target_client_id
      })

      refute_receive {:ice_candidates, %{type: :client, id: _}, _}
    end

    test "denies the initiator with :offline when the target never acks", %{
      client: client,
      subject: subject,
      target_client: target_client,
      target_subject: target_subject,
      pool_resource: pool_resource
    } do
      target_client_id = target_client.id

      session_meta = %{
        ipv4: target_client.ipv4.address,
        ipv6: target_client.ipv6.address,
        name: target_client.name,
        public_key: Portal.DeviceFixtures.generate_public_key(),
        psk_base: target_client.psk_base,
        remote_ip: %Postgrex.INET{address: {100, 64, 0, 99}},
        version: "1.5.16",
        user_agent: "Mac OS/14 apple-client/1.5.16",
        group_ids: []
      }

      :ok = Presence.Devices.connect(target_client, target_subject.credential.id, session_meta)
      :ok = PG.register(target_client_id)

      initiating_socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      target_ip = Portal.Types.INET.to_string(target_client.ipv4)

      push(initiating_socket, "request_access", %{
        "resource_ids" => [pool_resource.id],
        "ipv4" => target_ip
      })

      assert_receive {:authorize, {_ack_to, ref}, _payload}

      # Simulate the ack-wait timeout firing before any ack arrives.
      send(initiating_socket.channel_pid, {:authorization_creation_timeout, ref})

      assert_push "client_device_access_denied", %{
        client_id: ^target_client_id,
        reason: :offline
      }

      refute_push "client_device_access_authorized", _, 100
    end
  end

  describe "device pools by control protocol" do
    setup %{account: account, group: group, subject: subject} do
      pool_resource = own_devices_pool_resource_fixture(account: account)
      policy_fixture(account: account, group: group, resource: pool_resource)

      %{
        subject: put_user_agent(subject, "Mac OS/14 apple-client/1.5.16"),
        pool_resource: pool_resource
      }
    end

    test "reach clients on the v3 channel without their members", %{
      account: account,
      group: group,
      client: client,
      subject: subject,
      pool_resource: pool_resource
    } do
      member = client_fixture(account: account) |> fetch_device!()
      listed_pool = device_pool_resource_fixture(account: account, devices: [member])
      policy_fixture(account: account, group: group, resource: listed_pool)

      join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)

      assert_push "init", %{resources: resources}
      pool_id = pool_resource.id
      listed_pool_id = listed_pool.id

      assert [%{id: ^pool_id, type: :device_pool, name: _, filters: []} = pool] =
               Enum.filter(resources, &(&1.id == pool_id))

      refute Map.has_key?(pool, :address)

      assert [%{id: ^listed_pool_id, type: :device_pool} = listed] =
               Enum.filter(resources, &(&1.id == listed_pool_id))

      refute Map.has_key?(listed, :devices)
    end

    test "reach clients on the v2 channel in the old wire format", %{
      account: account,
      group: group,
      client: client,
      subject: subject,
      pool_resource: pool_resource
    } do
      member = client_fixture(account: account) |> fetch_device!()
      listed_pool = device_pool_resource_fixture(account: account, devices: [member])
      policy_fixture(account: account, group: group, resource: listed_pool)

      join_channel(client, subject, channel: PortalAPI.Client.V2.Channel)

      assert_push "init", %{resources: resources}
      pool_id = pool_resource.id
      listed_pool_id = listed_pool.id
      member_id = member.id

      assert [] = Enum.filter(resources, &(&1.id == pool_id))

      assert [
               %{
                 id: ^listed_pool_id,
                 type: :static_device_pool,
                 devices: [%{client_id: ^member_id}]
               }
             ] =
               Enum.filter(resources, &(&1.id == listed_pool_id))
    end

    test "never reach clients on the legacy channel when they pick their devices by a rule", %{
      client: client,
      subject: subject,
      pool_resource: pool_resource
    } do
      join_channel(client, subject)

      assert_push "init", %{resources: resources}
      pool_id = pool_resource.id

      assert [] = Enum.filter(resources, &(&1.id == pool_id))
    end
  end

  describe "handle_in/3 request_authorization for a listed pool" do
    setup %{account: account, actor: actor, group: group, subject: subject} do
      subject = put_user_agent(subject, "Mac OS/14 apple-client/1.5.16")

      target_client =
        client_fixture(account: account, actor: actor, name: "Device 42")
        |> fetch_device!()

      target_subject =
        subject_fixture(
          account: account,
          actor: actor,
          type: :client,
          user_agent: "Mac OS/14 apple-client/1.5.16"
        )

      pool_resource = device_pool_resource_fixture(account: account, devices: [target_client])
      policy_fixture(account: account, group: group, resource: pool_resource)

      %{
        subject: subject,
        target_client: target_client,
        target_subject: target_subject,
        pool_resource: pool_resource
      }
    end

    test "authorizes a member device on the v2 protocol", %{
      client: client,
      subject: subject,
      target_client: target_client,
      target_subject: target_subject,
      pool_resource: pool_resource
    } do
      initiating_socket = join_channel(client, subject, channel: PortalAPI.Client.V2.Channel)
      assert_push "init", _

      join_channel(target_client, target_subject)
      assert_push "init", _

      target_ip = Portal.Types.INET.to_string(target_client.ipv4)
      target_client_id = target_client.id
      pool_id = pool_resource.id

      push(initiating_socket, "request_authorization", %{
        "resource_id" => pool_id,
        "ipv4" => target_ip
      })

      assert_push "client_device_access_authorized", %{
        client_id: ^target_client_id,
        resource_id: ^pool_id,
        ice_role: :controlling
      }
    end

    test "denies a device the pool does not list with :forbidden", %{
      account: account,
      client: client,
      subject: subject,
      pool_resource: pool_resource
    } do
      stranger_actor = actor_fixture(account: account)
      stranger = client_fixture(account: account, actor: stranger_actor) |> fetch_device!()

      stranger_subject =
        subject_fixture(
          account: account,
          actor: stranger_actor,
          type: :client,
          user_agent: "Mac OS/14 apple-client/1.5.16"
        )

      initiating_socket = join_channel(client, subject, channel: PortalAPI.Client.V2.Channel)
      assert_push "init", _

      join_channel(stranger, stranger_subject)
      assert_push "init", _

      stranger_ip = Portal.Types.INET.to_string(stranger.ipv4)

      push(initiating_socket, "request_authorization", %{
        "resource_id" => pool_resource.id,
        "ipv4" => stranger_ip
      })

      assert_push "client_device_access_denied", %{ipv4: ^stranger_ip, reason: :forbidden}
    end

    test "denies a pool that picks its devices by a rule with :not_found", %{
      account: account,
      group: group,
      client: client,
      subject: subject,
      target_client: target_client
    } do
      own_pool = own_devices_pool_resource_fixture(account: account)
      policy_fixture(account: account, group: group, resource: own_pool)

      initiating_socket = join_channel(client, subject, channel: PortalAPI.Client.V2.Channel)
      assert_push "init", _

      target_ip = Portal.Types.INET.to_string(target_client.ipv4)

      push(initiating_socket, "request_authorization", %{
        "resource_id" => own_pool.id,
        "ipv4" => target_ip
      })

      assert_push "authorization_creation_failed", %{reason: :not_found}
    end
  end
end
