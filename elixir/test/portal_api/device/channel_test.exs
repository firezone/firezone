defmodule PortalAPI.Device.ChannelTest do
  use PortalAPI.ChannelCase, async: true
  alias Portal.{Cache, PG, Presence}

  import Portal.AccountFixtures
  import Portal.ActorFixtures
  import Portal.DeviceFixtures
  import Portal.GroupFixtures
  import Portal.MembershipFixtures
  import Portal.PolicyFixtures
  import Portal.RelayFixtures
  import Portal.ResourceFixtures
  import Portal.SiteFixtures
  import Portal.SubjectFixtures

  @wire_fixtures Path.expand("../../support/fixtures/device_v1", __DIR__)

  setup do
    for queue <- [:client_session_queue, :policy_authorization_queue] do
      Portal.Config.put_env_override(queue,
        name: {:via, Registry, {Portal.Test.QueueRegistry, {self(), queue}}}
      )
    end

    start_supervised!(
      {Portal.Queue,
       Keyword.merge(PortalAPI.Client.Protocol.policy_authorization_queue_opts(),
         callers: [self()],
         flush_on_terminate: false
       )}
    )

    start_supervised!(
      {Portal.Queue,
       Keyword.merge(PortalAPI.Client.Socket.client_session_queue_opts(),
         callers: [self()],
         flush_on_terminate: false
       )}
    )

    account = account_fixture(features: %{internet_resource: true})
    actor = actor_fixture(type: :account_admin_user, account: account)

    subject =
      subject_fixture(
        account: account,
        actor: actor,
        type: :client,
        user_agent: "Mac OS/14 apple-client/1.5.16"
      )

    device = client_fixture(account: account, actor: actor) |> fetch_device!()
    site = site_fixture(account: account)
    resource = cidr_resource_fixture(account: account, site: site)

    %{account: account, actor: actor, subject: subject, device: device, site: site, resource: resource}
  end

  describe "join/3" do
    test "pushes init with the sites the device serves and their resources", %{
      device: device,
      subject: subject,
      site: site,
      resource: resource
    } do
      put_in_site(device, site)

      join_channel(device, subject)

      assert_push "init", payload
      assert payload.served_sites == [%{id: site.id, name: site.name}]
      assert [%{id: resource_id, type: :cidr}] = payload.served_resources
      assert resource_id == resource.id
      assert Map.has_key?(payload, :resources)
      assert Map.has_key?(payload, :interface)
    end

    test "pushes init with nothing served when the device is in no site", %{
      device: device,
      subject: subject
    } do
      join_channel(device, subject)

      assert_push "init", payload
      assert payload.served_sites == []
      assert payload.served_resources == []
    end

    test "puts the served sites in presence", %{
      account: account,
      device: device,
      subject: subject,
      site: site
    } do
      put_in_site(device, site)

      join_channel(device, subject)
      assert_push "init", _

      assert %{metas: [meta | _]} = Presence.Devices.Account.get(account.id, device.id)
      assert meta.site_ids == [site.id]
      assert meta.device_v1
    end
  end

  describe "handle_info/2 :authorize" do
    test "pushes authorize_peer for a resource and replies once the device confirms it",
         %{account: account, device: device, subject: subject, site: site, resource: resource} do
      put_in_site(device, site)
      socket = join_channel(device, subject)
      assert_push "init", _

      initiator = client_fixture(account: account) |> fetch_device!()
      request = authorize_request(initiator, Cache.Cacheable.to_cache(Portal.Repo.preload(resource, :site)))
      ref = make_ref()

      send(socket.channel_pid, {:authorize, {self(), ref}, request})

      assert_push "authorize_peer", payload
      assert %{type: :resource, resource: %{id: resource_id}} = payload.target
      assert resource_id == resource.id
      assert payload.peer.id == initiator.id
      assert payload.connection == %{type: :ice, role: :controlled}
      assert payload.local_ice_credentials == request.ice_credentials.receiver
      assert payload.remote_ice_credentials == request.ice_credentials.initiator
      assert payload.expires_at == DateTime.to_unix(request.expires_at, :second)

      refute_receive {:authorized, ^ref, _reply}

      reply_ref = push(socket, "peer_authorized", %{"ref" => payload.ref})
      assert_reply reply_ref, :ok

      assert_receive {:authorized, ^ref, reply}
      assert reply.receiver_id == device.id
      assert reply.resource_id == resource.id
      assert reply.site_id == site.id
    end

    test "pushes authorize_peer with the device itself as the target for a pool", %{
      account: account,
      device: device,
      subject: subject
    } do
      socket = join_channel(device, subject)
      assert_push "init", _

      initiator = client_fixture(account: account) |> fetch_device!()
      pool = device_pool_resource_fixture(account: account, devices: [device])
      request = authorize_request(initiator, Cache.Cacheable.to_cache(pool))

      send(socket.channel_pid, {:authorize, {self(), make_ref()}, request})

      assert_push "authorize_peer", payload
      assert %{type: :device, pool_id: pool_id, filters: _} = payload.target
      assert pool_id == pool.id
    end

    test "drops a request for a resource in a site it does not serve", %{
      account: account,
      device: device,
      subject: subject,
      resource: resource
    } do
      socket = join_channel(device, subject)
      assert_push "init", _

      initiator = client_fixture(account: account) |> fetch_device!()
      request = authorize_request(initiator, Cache.Cacheable.to_cache(Portal.Repo.preload(resource, :site)))
      send(socket.channel_pid, {:authorize, {self(), make_ref()}, request})

      refute_push "authorize_peer", _
    end

    test "refuses a ref it did not sign", %{device: device, subject: subject} do
      socket = join_channel(device, subject)
      assert_push "init", _

      reply_ref = push(socket, "peer_authorized", %{"ref" => "not-a-ref"})
      assert_reply reply_ref, :error, %{reason: :invalid_ref}
    end
  end

  describe "ICE candidates" do
    test "pushes candidates from a gateway keyed by device_id", %{device: device, subject: subject} do
      socket = join_channel(device, subject)
      assert_push "init", _
      gateway_id = Ecto.UUID.generate()

      send(socket.channel_pid, {:ice_candidates, %{type: :gateway, id: gateway_id}, ["c1"]})

      assert_push "ice_candidates", %{device_id: ^gateway_id, candidates: ["c1"]}
    end

    test "drops candidates from a client it holds no authorization for", %{
      device: device,
      subject: subject
    } do
      socket = join_channel(device, subject)
      assert_push "init", _

      send(socket.channel_pid, {:ice_candidates, %{type: :client, id: Ecto.UUID.generate()}, ["c1"]})

      refute_push "ice_candidates", _
    end

    test "sends candidates to a peer it serves as a gateway", %{
      account: account,
      device: device,
      subject: subject,
      site: site,
      resource: resource
    } do
      put_in_site(device, site)
      socket = join_channel(device, subject)
      assert_push "init", _

      initiator = client_fixture(account: account) |> fetch_device!()
      request = authorize_request(initiator, Cache.Cacheable.to_cache(Portal.Repo.preload(resource, :site)))
      send(socket.channel_pid, {:authorize, {self(), make_ref()}, request})
      assert_push "authorize_peer", _

      :ok = PG.register(initiator.id)

      push(socket, "broadcast_ice_candidates", %{
        "candidates" => ["candidate:1 1 UDP 1 10.0.0.1 1 typ host"],
        "device_ids" => [initiator.id]
      })

      device_id = device.id
      assert_receive {:ice_candidates, %{type: :gateway, id: ^device_id}, [_candidate]}
    end

    test "sends candidates to a peer that reaches it through a pool as a client", %{
      account: account,
      device: device,
      subject: subject
    } do
      socket = join_channel(device, subject)
      assert_push "init", _

      initiator = client_fixture(account: account) |> fetch_device!()
      pool = device_pool_resource_fixture(account: account, devices: [device])
      send(socket.channel_pid, {:authorize, {self(), make_ref()}, authorize_request(initiator, Cache.Cacheable.to_cache(pool))})
      assert_push "authorize_peer", _

      :ok = PG.register(initiator.id)

      push(socket, "broadcast_ice_candidates", %{
        "candidates" => ["candidate:1 1 UDP 1 10.0.0.1 1 typ host"],
        "device_ids" => [initiator.id]
      })

      device_id = device.id
      assert_receive {:ice_candidates, %{type: :client, id: ^device_id}, [_candidate]}
      refute_receive {:ice_candidates, %{type: :gateway}, _}
    end

    test "sends candidates only as a gateway to a /device/v1 peer it serves", %{
      account: account,
      device: device,
      subject: subject,
      site: site,
      resource: resource
    } do
      put_in_site(device, site)
      socket = join_channel(device, subject)
      assert_push "init", _

      initiator = client_fixture(account: account) |> fetch_device!()
      :ok = Presence.Devices.connect(initiator, Ecto.UUID.generate(), %{device_v1: true})
      request = authorize_request(initiator, Cache.Cacheable.to_cache(Portal.Repo.preload(resource, :site)))
      send(socket.channel_pid, {:authorize, {self(), make_ref()}, request})
      assert_push "authorize_peer", _

      :ok = PG.register(initiator.id)

      push(socket, "broadcast_ice_candidates", %{
        "candidates" => ["candidate:1 1 UDP 1 10.0.0.1 1 typ host"],
        "device_ids" => [initiator.id]
      })

      device_id = device.id
      assert_receive {:ice_candidates, %{type: :gateway, id: ^device_id}, [_candidate]}
      refute_receive {:ice_candidates, %{type: :client}, _}
    end

    test "pushes ice_candidates_undeliverable when it invalidates candidates for an unknown peer", %{
      device: device,
      subject: subject
    } do
      socket = join_channel(device, subject)
      assert_push "init", _
      peer_id = Ecto.UUID.generate()

      push(socket, "broadcast_invalidated_ice_candidates", %{
        "candidates" => ["candidate:1 1 UDP 1 10.0.0.1 1 typ host"],
        "device_ids" => [peer_id]
      })

      assert_push "ice_candidates_undeliverable", %{device_id: ^peer_id, reason: :offline}
    end

    test "sends nothing to a client it holds no authorization for", %{
      account: account,
      device: device,
      subject: subject
    } do
      socket = join_channel(device, subject)
      assert_push "init", _

      other = client_fixture(account: account) |> fetch_device!()
      :ok = PG.register(other.id)

      push(socket, "broadcast_ice_candidates", %{
        "candidates" => ["candidate:1 1 UDP 1 10.0.0.1 1 typ host"],
        "device_ids" => [other.id]
      })

      refute_receive {:ice_candidates, _, _}
    end
  end

  describe "handle_info/2 changes to what the device serves" do
    test "pushes served_sites_changed and updates presence when the device is put in a site", %{
      account: account,
      device: device,
      subject: subject,
      site: site,
      resource: resource
    } do
      socket = join_channel(device, subject)
      assert_push "init", %{served_sites: []}

      site_device = put_in_site(device, site)
      send(socket.channel_pid, change(:insert, nil, site_device))

      assert_push "served_sites_changed", payload
      assert payload.served_sites == [%{id: site.id, name: site.name}]
      assert [%{id: resource_id}] = payload.served_resources
      assert resource_id == resource.id

      :sys.get_state(socket.channel_pid)
      assert %{metas: [meta | _]} = Presence.Devices.Account.get(account.id, device.id)
      assert meta.site_ids == [site.id]
    end

    test "pushes served_sites_changed when the device is taken out of a site", %{
      device: device,
      subject: subject,
      site: site
    } do
      site_device = put_in_site(device, site)
      socket = join_channel(device, subject)
      assert_push "init", _

      Portal.Repo.delete!(site_device)
      send(socket.channel_pid, change(:delete, site_device, nil))

      assert_push "served_sites_changed", %{served_sites: [], served_resources: []}
    end

    test "pushes served_sites_changed when a site it serves is renamed", %{
      device: device,
      subject: subject,
      site: site
    } do
      put_in_site(device, site)
      socket = join_channel(device, subject)
      assert_push "init", _

      renamed = site |> Ecto.Changeset.change(name: "Renamed") |> Portal.Repo.update!()
      send(socket.channel_pid, change(:update, site, renamed))

      assert_push "served_sites_changed", %{served_sites: [%{name: "Renamed"}]}
    end

    test "ignores a renamed site it does not serve", %{device: device, subject: subject, site: site} do
      socket = join_channel(device, subject)
      assert_push "init", _

      send(socket.channel_pid, change(:update, site, %{site | name: "Renamed"}))

      refute_push "served_sites_changed", _
    end

    test "ignores site changes of other devices", %{account: account, device: device, subject: subject, site: site} do
      socket = join_channel(device, subject)
      assert_push "init", _

      other = client_fixture(account: account) |> fetch_device!()
      send(socket.channel_pid, change(:insert, nil, put_in_site(other, site)))

      refute_push "served_sites_changed", _
    end

    test "pushes resource changes in a site it serves", %{
      account: account,
      device: device,
      subject: subject,
      site: site,
      resource: resource
    } do
      put_in_site(device, site)
      socket = join_channel(device, subject)
      assert_push "init", _

      added = cidr_resource_fixture(account: account, site: site)
      send(socket.channel_pid, change(:insert, nil, added))
      added_id = added.id
      assert_push "served_resource_created_or_updated", %{id: ^added_id}

      send(socket.channel_pid, change(:delete, resource, nil))
      resource_id = resource.id
      assert_push "served_resource_deleted", ^resource_id
    end

    test "pushes served_resource_deleted when a resource leaves a site it serves", %{
      account: account,
      device: device,
      subject: subject,
      site: site,
      resource: resource
    } do
      put_in_site(device, site)
      socket = join_channel(device, subject)
      assert_push "init", _

      other_site = site_fixture(account: account)
      send(socket.channel_pid, change(:update, resource, %{resource | site_id: other_site.id}))

      resource_id = resource.id
      assert_push "served_resource_deleted", ^resource_id
    end

    test "ignores resources in sites it does not serve", %{account: account, device: device, subject: subject} do
      socket = join_channel(device, subject)
      assert_push "init", _

      other = cidr_resource_fixture(account: account, site: site_fixture(account: account))
      send(socket.channel_pid, change(:insert, nil, other))

      refute_push "served_resource_created_or_updated", _
    end
  end

  describe "encode/3" do
    test "takes the site from the legacy key when the version does not support sites" do
      site_id = Ecto.UUID.generate()

      payload = %{
        gateway_id: Ecto.UUID.generate(),
        gateway_public_key: "key",
        gateway_ipv4: "100.64.0.1",
        gateway_ipv6: "fd00::1",
        preshared_key: "psk",
        resource_id: Ecto.UUID.generate(),
        gateway_group_id: site_id,
        client_ice_credentials: %{},
        gateway_ice_credentials: %{},
        use_iceless: false,
        flow_logs_ingest_token: "token"
      }

      assert {"access_granted", %{target: %{site_id: ^site_id}}} =
               PortalAPI.Device.V1.Channel.encode("authorization_created", payload, %{name: "gw", slug: "gw"})
    end
  end

  describe "handle_info/2 an authorization ends" do
    test "pushes deauthorize_peer when a peer may no longer reach a target through it", %{
      account: account,
      device: device,
      subject: subject
    } do
      socket = join_channel(device, subject)
      assert_push "init", _

      initiator = client_fixture(account: account) |> fetch_device!()
      pool = device_pool_resource_fixture(account: account, devices: [device])
      request = authorize_request(initiator, Cache.Cacheable.to_cache(pool))
      send(socket.channel_pid, {:authorize, {self(), make_ref()}, request})
      assert_push "authorize_peer", _

      send(socket.channel_pid, change(:delete, authorization(request, initiator.id, device.id, pool.id), nil))

      initiator_id = initiator.id
      pool_id = pool.id
      assert_push "deauthorize_peer", %{device_id: ^initiator_id, resource_id: ^pool_id}
      refute_push "access_revoked", _
    end

    test "pushes access_revoked when it may no longer reach a peer", %{
      account: account,
      device: device,
      subject: subject
    } do
      socket = join_channel(device, subject)
      assert_push "init", _

      peer = client_fixture(account: account) |> fetch_device!()
      pool = device_pool_resource_fixture(account: account, devices: [peer])
      request = authorize_request(device, Cache.Cacheable.to_cache(pool))

      send(socket.channel_pid, change(:delete, authorization(request, device.id, peer.id, pool.id), nil))

      peer_id = peer.id
      pool_id = pool.id
      assert_push "access_revoked", %{device_id: ^peer_id, resource_id: ^pool_id}
      refute_push "deauthorize_peer", _
    end
  end

  describe "serving a legacy client" do
    test "a client on /client/v3 reaches a resource through the device", %{
      account: account,
      device: device,
      subject: subject,
      site: site,
      resource: resource
    } do
      put_in_site(device, site)
      device_socket = join_channel(device, subject)
      assert_push "init", _

      :ok = Presence.Relays.connect(relay_fixture(%{lat: 37.0, lon: -120.0}))

      group = group_fixture(account: account)
      initiator_actor = actor_fixture(account: account)
      membership_fixture(account: account, actor: initiator_actor, group: group)
      policy_fixture(account: account, group: group, resource: resource)

      initiator_subject =
        subject_fixture(
          account: account,
          actor: initiator_actor,
          type: :client,
          user_agent: "iOS/18.0 apple-client/1.5.16"
        )

      initiator = client_fixture(account: account, actor: initiator_actor) |> fetch_device!()
      initiator_socket = join_client(initiator, initiator_subject)

      push(initiator_socket, "request_access", %{
        "resource_ids" => [resource.id],
        "connected_gateway_ids" => []
      })

      assert_push "authorize_peer", payload
      assert payload.peer.id == initiator.id

      reply_ref = push(device_socket, "peer_authorized", %{"ref" => payload.ref})
      assert_reply reply_ref, :ok

      device_id = device.id
      site_id = site.id
      assert_push "authorization_created", %{gateway_id: ^device_id, site_id: ^site_id}
    end
  end

  describe "reaching a resource another device serves" do
    test "the initiator gets access_granted once the serving device confirmed", %{
      account: account,
      device: device,
      subject: subject,
      site: site,
      resource: resource
    } do
      put_in_site(device, site)
      serving_socket = join_channel(device, subject)
      assert_push "init", _

      :ok = Presence.Relays.connect(relay_fixture(%{lat: 37.0, lon: -120.0}))

      group = group_fixture(account: account)
      initiator_actor = actor_fixture(account: account)
      membership_fixture(account: account, actor: initiator_actor, group: group)
      policy_fixture(account: account, group: group, resource: resource)

      initiator_subject =
        subject_fixture(
          account: account,
          actor: initiator_actor,
          type: :client,
          user_agent: "iOS/18.0 apple-client/1.5.16"
        )

      initiator = client_fixture(account: account, actor: initiator_actor) |> fetch_device!()
      initiator_socket = join_channel(initiator, initiator_subject)
      assert_push "init", _

      push(initiator_socket, "request_access", %{
        "resource_ids" => [resource.id],
        "connected_device_ids" => []
      })

      assert_push "authorize_peer", payload
      assert payload.peer.id == initiator.id
      assert payload.peer.slug == initiator.slug

      reply_ref = push(serving_socket, "peer_authorized", %{"ref" => payload.ref})
      assert_reply reply_ref, :ok

      assert_push "access_granted", granted
      assert granted.peer.id == device.id
      assert granted.peer.name == device.name
      assert granted.peer.slug == device.slug
      assert granted.target == %{type: :resource, resource_id: resource.id, site_id: site.id}
      assert granted.connection == %{type: :ice, role: :controlling}
      assert granted.local_ice_credentials == payload.remote_ice_credentials
      assert granted.remote_ice_credentials == payload.local_ice_credentials
    end

    test "the initiator gets access_denied when no device serves the site", %{
      account: account,
      actor: actor,
      subject: subject,
      resource: resource
    } do
      group = group_fixture(account: account)
      membership_fixture(account: account, actor: actor, group: group)
      policy_fixture(account: account, group: group, resource: resource)

      initiator = client_fixture(account: account, actor: actor) |> fetch_device!()
      socket = join_channel(initiator, subject)
      assert_push "init", _

      push(socket, "request_access", %{"resource_ids" => [resource.id], "connected_device_ids" => []})

      resource_id = resource.id
      assert_push "access_denied", %{type: :resource, resource_id: ^resource_id, reason: :offline}
    end

    test "the initiator gets access_denied for a malformed PSK public key", %{
      account: account,
      actor: actor,
      subject: subject,
      resource: resource
    } do
      group = group_fixture(account: account)
      membership_fixture(account: account, actor: actor, group: group)
      policy_fixture(account: account, group: group, resource: resource)

      initiator = client_fixture(account: account, actor: actor) |> fetch_device!()
      socket = join_channel(initiator, subject)
      assert_push "init", _

      push(socket, "request_access", %{
        "resource_ids" => [resource.id],
        "connected_device_ids" => [],
        "psk_public_key" => "short"
      })

      resource_id = resource.id
      assert_push "access_denied", %{type: :resource, resource_id: ^resource_id, reason: :invalid_psk_public_key}
    end

    test "the initiator gets access_denied for an invalid resource id", %{account: account, subject: subject} do
      initiator = client_fixture(account: account) |> fetch_device!()
      socket = join_channel(initiator, subject)
      assert_push "init", _

      push(socket, "request_access", %{"resource_ids" => ["not-a-uuid"], "device_ip" => "100.64.0.1"})

      assert_push "access_denied", %{type: :device, reason: :invalid_resource_ids}
    end

    test "the initiator gets access_denied for a resource it may not reach", %{
      account: account,
      subject: subject,
      resource: resource
    } do
      initiator = client_fixture(account: account) |> fetch_device!()
      socket = join_channel(initiator, subject)
      assert_push "init", _

      push(socket, "request_access", %{
        "resource_ids" => [resource.id],
        "connected_device_ids" => []
      })

      resource_id = resource.id
      assert_push "access_denied", %{type: :resource, resource_id: ^resource_id, reason: _}
    end
  end

  describe "device-derived preshared keys" do
    @initiator_key Base.encode64(:binary.copy(<<1>>, 32))
    @serving_key Base.encode64(:binary.copy(<<2>>, 32))

    setup :device_psk_pair

    test "each device gets the other's key instead of the portal's secrets", ctx do
      initiator_socket = join_channel(ctx.initiator, ctx.initiator_subject, device_psk_versions: MapSet.new([1]))
      assert_push "init", _

      request_access(initiator_socket, ctx.resource, @initiator_key)

      assert_push "authorize_peer", authorize_peer
      assert authorize_peer.psk_mode == "device_v1"
      assert authorize_peer.peer.psk_public_key == @initiator_key
      refute Map.has_key?(authorize_peer.peer, :preshared_key)
      refute Map.has_key?(authorize_peer, :local_ice_credentials)
      refute Map.has_key?(authorize_peer, :remote_ice_credentials)

      reply_ref = push(ctx.serving_socket, "peer_authorized", %{"ref" => authorize_peer.ref, "psk_public_key" => @serving_key})
      assert_reply reply_ref, :ok

      assert_push "access_granted", granted
      assert granted.psk_mode == "device_v1"
      assert granted.peer.id == ctx.device.id
      assert granted.peer.psk_public_key == @serving_key
      assert granted.target == %{type: :resource, resource_id: ctx.resource.id, site_id: ctx.site.id}
      refute Map.has_key?(granted.peer, :preshared_key)
      refute Map.has_key?(granted, :local_ice_credentials)
      refute Map.has_key?(granted, :remote_ice_credentials)
    end

    test "the ref carries none of the portal's secrets", ctx do
      initiator_socket = join_channel(ctx.initiator, ctx.initiator_subject, device_psk_versions: MapSet.new([1]))
      assert_push "init", _

      request_access(initiator_socket, ctx.resource, @initiator_key)
      assert_push "authorize_peer", %{ref: signed_ref}

      key_base = PortalAPI.Endpoint.config(:secret_key_base)
      {:ok, data} = Plug.Crypto.verify(key_base, "device_authorization_ref", signed_ref, max_age: 60)
      {:ok, binary} = Base.url_decode64(data)
      device_id = ctx.device.id

      assert {^device_id, {:device, _initiator_pid, _ref, _resource_id, _site_id, false}} =
               Plug.Crypto.non_executable_binary_to_term(binary, [:safe])
    end

    test "a /client initiator gets the serving device's key", ctx do
      initiator_socket = join_client(ctx.initiator, ctx.initiator_subject, device_psk_versions: MapSet.new([1]))

      push(initiator_socket, "request_access", %{
        "resource_ids" => [ctx.resource.id],
        "connected_gateway_ids" => [],
        "psk_public_key" => @initiator_key
      })

      assert_push "authorize_peer", %{psk_mode: "device_v1", ref: signed_ref}
      reply_ref = push(ctx.serving_socket, "peer_authorized", %{"ref" => signed_ref, "psk_public_key" => @serving_key})
      assert_reply reply_ref, :ok

      device_id = ctx.device.id
      assert_push "authorization_created", %{gateway_id: ^device_id} = created
      assert created.psk_mode == "device_v1"
      assert created.gateway_psk_public_key == @serving_key
      refute Map.has_key?(created, :preshared_key)
    end

    test "the initiator gets access_denied when the serving device rejected its key", ctx do
      initiator_socket = join_channel(ctx.initiator, ctx.initiator_subject, device_psk_versions: MapSet.new([1]))
      assert_push "init", _

      request_access(initiator_socket, ctx.resource, @initiator_key)
      assert_push "authorize_peer", %{ref: signed_ref}

      reply_ref = push(ctx.serving_socket, "peer_authorized", %{"ref" => signed_ref})
      assert_reply reply_ref, :ok

      resource_id = ctx.resource.id
      assert_push "access_denied", %{type: :resource, resource_id: ^resource_id, reason: :psk_rejected}
      refute_push "access_granted", _
    end

    test "the initiator gets access_denied when the serving device's key is malformed", ctx do
      initiator_socket = join_channel(ctx.initiator, ctx.initiator_subject, device_psk_versions: MapSet.new([1]))
      assert_push "init", _

      request_access(initiator_socket, ctx.resource, @initiator_key)
      assert_push "authorize_peer", %{ref: signed_ref}

      reply_ref = push(ctx.serving_socket, "peer_authorized", %{"ref" => signed_ref, "psk_public_key" => "short"})
      assert_reply reply_ref, :error, %{reason: :invalid_psk_public_key}

      resource_id = ctx.resource.id
      assert_push "access_denied", %{type: :resource, resource_id: ^resource_id, reason: :psk_rejected}
    end

    test "falls back to the portal's secrets when the initiator lacks version 1", ctx do
      initiator_socket = join_channel(ctx.initiator, ctx.initiator_subject)
      assert_push "init", _

      request_access(initiator_socket, ctx.resource, @initiator_key)

      assert_push "authorize_peer", authorize_peer
      refute Map.has_key?(authorize_peer, :psk_mode)
      refute Map.has_key?(authorize_peer.peer, :psk_public_key)
      assert is_binary(authorize_peer.peer.preshared_key)

      reply_ref = push(ctx.serving_socket, "peer_authorized", %{"ref" => authorize_peer.ref, "psk_public_key" => @serving_key})
      assert_reply reply_ref, :ok

      assert_push "access_granted", granted
      refute Map.has_key?(granted, :psk_mode)
      refute Map.has_key?(granted.peer, :psk_public_key)
      assert granted.peer.preshared_key == authorize_peer.peer.preshared_key
      assert granted.local_ice_credentials == authorize_peer.remote_ice_credentials
    end

    defp request_access(socket, resource, psk_public_key) do
      push(socket, "request_access", %{
        "resource_ids" => [resource.id],
        "connected_device_ids" => [],
        "psk_public_key" => psk_public_key
      })
    end
  end

  describe "device-derived preshared keys through a device pool" do
    @initiator_key Base.encode64(:binary.copy(<<1>>, 32))
    @target_key Base.encode64(:binary.copy(<<2>>, 32))
    @capable [device_psk_versions: MapSet.new([1])]

    setup %{account: account, subject: subject, device: device} do
      account = update_account(account, %{features: %{internet_resource: true, device_psk: true}})
      subject = %{subject | account: account}

      :ok = Presence.Relays.connect(relay_fixture(%{lat: 37.0, lon: -120.0}))

      group = group_fixture(account: account)
      initiator_actor = actor_fixture(account: account)
      membership_fixture(account: account, actor: initiator_actor, group: group)

      pool = device_pool_resource_fixture(account: account, devices: [device])
      policy_fixture(account: account, group: group, resource: pool)

      initiator_subject =
        subject_fixture(
          account: account,
          actor: initiator_actor,
          type: :client,
          user_agent: "iOS/18.0 apple-client/1.5.16"
        )

      initiator_subject = %{initiator_subject | account: account}
      initiator = client_fixture(account: account, actor: initiator_actor) |> fetch_device!()

      %{subject: subject, pool: pool, initiator: initiator, initiator_subject: initiator_subject}
    end

    test "two devices on /device/v1 each get the other's key", ctx do
      target_socket = join_channel(ctx.device, ctx.subject, @capable)
      assert_push "init", _
      initiator_socket = join_channel(ctx.initiator, ctx.initiator_subject, @capable)
      assert_push "init", _

      request_pool_access(initiator_socket, ctx)

      assert_push "authorize_peer", authorize_peer
      assert_matches_fixture("authorize_peer", authorize_peer, "authorize_peer.device_v1_pool")
      assert authorize_peer.peer.psk_public_key == @initiator_key

      peer_authorized = fixture_payload("peer_authorized.device_v1") |> Map.merge(%{"ref" => authorize_peer.ref, "psk_public_key" => @target_key})
      reply_ref = push(target_socket, "peer_authorized", peer_authorized)
      assert_reply reply_ref, :ok

      assert_push "access_granted", access_granted
      assert_matches_fixture("access_granted", access_granted, "access_granted.device_v1_pool")
      assert access_granted.peer.id == ctx.device.id
      assert access_granted.peer.psk_public_key == @target_key
      assert access_granted.target == %{type: :device, pool_id: ctx.pool.id}
    end

    test "two devices on /device/v1 use the portal's secrets when the initiator lacks version 1", ctx do
      target_socket = join_channel(ctx.device, ctx.subject, @capable)
      assert_push "init", _
      initiator_socket = join_channel(ctx.initiator, ctx.initiator_subject)
      assert_push "init", _

      request_pool_access(initiator_socket, ctx)

      assert_push "authorize_peer", authorize_peer
      assert_matches_fixture("authorize_peer", authorize_peer, "authorize_peer.portal_pool")

      peer_authorized = fixture_payload("peer_authorized.portal") |> Map.put("ref", authorize_peer.ref)
      reply_ref = push(target_socket, "peer_authorized", peer_authorized)
      assert_reply reply_ref, :ok

      assert_push "access_granted", access_granted
      assert_matches_fixture("access_granted", access_granted, "access_granted.portal_pool")
      assert access_granted.peer.preshared_key == authorize_peer.peer.preshared_key
    end

    test "a /device/v1 initiator gets the key of a /client target", ctx do
      target_socket = join_client(ctx.device, ctx.subject, @capable)
      initiator_socket = join_channel(ctx.initiator, ctx.initiator_subject, @capable)
      assert_push "init", _

      request_pool_access(initiator_socket, ctx)

      assert_push "client_device_access_authorized", %{psk_mode: "device_v1", ref: signed_ref} = authorized
      assert authorized.psk_public_key == @initiator_key

      ack = push(target_socket, "client_device_authorization_created", %{"ref" => signed_ref, "psk_public_key" => @target_key})
      assert_reply ack, :ok

      assert_push "access_granted", access_granted
      assert access_granted.psk_mode == "device_v1"
      assert access_granted.peer.psk_public_key == @target_key
      refute Map.has_key?(access_granted.peer, :preshared_key)
      refute Map.has_key?(access_granted, :local_ice_credentials)
    end

    test "a /client initiator gets the key of a /device/v1 target", ctx do
      target_socket = join_channel(ctx.device, ctx.subject, @capable)
      assert_push "init", _
      initiator_socket = join_client(ctx.initiator, ctx.initiator_subject, @capable)

      push(initiator_socket, "request_access", %{
        "resource_ids" => [ctx.pool.id],
        "ipv4" => Portal.Types.INET.to_string(ctx.device.ipv4),
        "psk_public_key" => @initiator_key
      })

      assert_push "authorize_peer", %{psk_mode: "device_v1", ref: signed_ref}
      reply_ref = push(target_socket, "peer_authorized", %{"ref" => signed_ref, "psk_public_key" => @target_key})
      assert_reply reply_ref, :ok

      device_id = ctx.device.id
      assert_push "client_device_access_authorized", %{client_id: ^device_id, ice_role: :controlling} = granted
      assert granted.psk_mode == "device_v1"
      assert granted.psk_public_key == @target_key
      refute Map.has_key?(granted, :preshared_key)
    end

    test "refuses the /client acknowledgement event", ctx do
      socket = join_channel(ctx.device, ctx.subject, @capable)
      assert_push "init", _

      ref = push(socket, "client_device_authorization_created", %{"ref" => "a-ref"})
      assert_reply ref, :error, %{reason: :unknown_message}
    end

    defp request_pool_access(socket, ctx) do
      push(socket, "request_access", %{
        "resource_ids" => [ctx.pool.id],
        "device_ip" => Portal.Types.INET.to_string(ctx.device.ipv4),
        "psk_public_key" => @initiator_key
      })
    end
  end

  describe "wire fixtures in test/support/fixtures/device_v1" do
    setup %{account: account, site: site} do
      filters = [%{protocol: :tcp, ports: ["443"]}, %{protocol: :icmp}]
      %{resource: cidr_resource_fixture(account: account, site: site, filters: filters)}
    end

    setup :device_psk_pair

    test "device mode matches the device_v1 fixtures", ctx do
      initiator_socket = join_channel(ctx.initiator, ctx.initiator_subject, device_psk_versions: MapSet.new([1]))
      assert_push "init", _

      request = fixture_payload("request_access") |> Map.put("resource_ids", [ctx.resource.id])
      push(initiator_socket, "request_access", request)

      assert_push "authorize_peer", authorize_peer
      assert_matches_fixture("authorize_peer", authorize_peer, "authorize_peer.device_v1")
      assert authorize_peer.peer.psk_public_key == request["psk_public_key"]

      peer_authorized = fixture_payload("peer_authorized.device_v1") |> Map.put("ref", authorize_peer.ref)
      reply_ref = push(ctx.serving_socket, "peer_authorized", peer_authorized)
      assert_reply reply_ref, :ok

      assert_push "access_granted", access_granted
      assert_matches_fixture("access_granted", access_granted, "access_granted.device_v1")
      assert access_granted.peer.psk_public_key == peer_authorized["psk_public_key"]
    end

    test "a rejected key matches the psk_rejected fixture", ctx do
      initiator_socket = join_channel(ctx.initiator, ctx.initiator_subject, device_psk_versions: MapSet.new([1]))
      assert_push "init", _

      push(initiator_socket, "request_access", fixture_payload("request_access") |> Map.put("resource_ids", [ctx.resource.id]))
      assert_push "authorize_peer", %{ref: signed_ref}

      rejected = fixture_payload("peer_authorized.device_v1_rejected") |> Map.put("ref", signed_ref)
      reply_ref = push(ctx.serving_socket, "peer_authorized", rejected)
      assert_reply reply_ref, :ok

      assert_push "access_denied", access_denied
      assert_matches_fixture("access_denied", access_denied, "access_denied.psk_rejected")
      assert access_denied.resource_id == ctx.resource.id
    end

    test "portal mode matches the portal fixtures", ctx do
      initiator_socket = join_channel(ctx.initiator, ctx.initiator_subject)
      assert_push "init", _

      push(initiator_socket, "request_access", fixture_payload("request_access") |> Map.put("resource_ids", [ctx.resource.id]))

      assert_push "authorize_peer", authorize_peer
      assert_matches_fixture("authorize_peer", authorize_peer, "authorize_peer.portal")

      peer_authorized = fixture_payload("peer_authorized.portal") |> Map.put("ref", authorize_peer.ref)
      reply_ref = push(ctx.serving_socket, "peer_authorized", peer_authorized)
      assert_reply reply_ref, :ok

      assert_push "access_granted", access_granted
      assert_matches_fixture("access_granted", access_granted, "access_granted.portal")
      assert access_granted.peer.preshared_key == authorize_peer.peer.preshared_key
    end

    test "every fixture is a known event with a payload" do
      for path <- Path.wildcard(Path.join(@wire_fixtures, "*.json")) do
        name = Path.basename(path, ".json")
        assert %{"event" => event, "payload" => payload} = read_fixture(name)
        assert event == name |> String.split(".") |> hd()
        assert is_map(payload)
      end
    end
  end

  defp device_psk_pair(%{account: account, actor: actor, subject: subject, device: device, site: site} = ctx) do
    account = update_account(account, %{features: %{internet_resource: true, device_psk: true}})
    subject = %{subject | account: account}

    put_in_site(device, site)
    serving_socket = join_channel(device, subject, device_psk_versions: MapSet.new([1]))
    assert_push "init", _

    :ok = Presence.Relays.connect(relay_fixture(%{lat: 37.0, lon: -120.0}))

    group = group_fixture(account: account)
    initiator_actor = actor_fixture(account: account)
    membership_fixture(account: account, actor: initiator_actor, group: group)
    policy_fixture(account: account, group: group, resource: ctx.resource)

    initiator_subject =
      subject_fixture(
        account: account,
        actor: initiator_actor,
        type: :client,
        user_agent: "iOS/18.0 apple-client/1.5.16"
      )

    initiator = client_fixture(account: account, actor: initiator_actor) |> fetch_device!()

    %{
      account: account,
      actor: actor,
      serving_socket: serving_socket,
      initiator: initiator,
      initiator_subject: initiator_subject
    }
  end

  defp change(op, old_struct, struct) do
    %Portal.Changes.Change{
      lsn: System.unique_integer([:positive, :monotonic]),
      op: op,
      old_struct: old_struct,
      struct: struct
    }
  end

  defp authorization(request, initiating_device_id, receiving_device_id, resource_id) do
    %Portal.PolicyAuthorization{
      id: request.policy_authorization_id,
      account_id: Ecto.UUID.generate(),
      initiating_device_id: initiating_device_id,
      receiving_device_id: receiving_device_id,
      resource_id: resource_id,
      expires_at: request.expires_at
    }
  end

  defp put_in_site(device, site) do
    Portal.Repo.insert!(%Portal.SiteDevice{
      account_id: device.account_id,
      site_id: site.id,
      device_id: device.id
    })
  end

  defp authorize_request(initiator, resource) do
    %{
      initiator: Map.take(initiator, [:id, :name, :slug, :public_key, :ipv4, :ipv6]),
      subject: %{},
      resource: resource,
      policy_authorization_id: Ecto.UUID.generate(),
      expires_at: DateTime.add(DateTime.utc_now(), 1, :hour) |> DateTime.truncate(:second),
      preshared_key: "psk",
      ice_credentials: %{
        initiator: %{username: "a", password: "b"},
        receiver: %{username: "c", password: "d"}
      },
      responder_token: "token",
      initiator_iceless_capable: false
    }
  end

  defp join_client(client, subject, opts \\ []) do
    client = %{
      client
      | token_id: subject.credential.id,
        public_key: generate_public_key(),
        last_seen_user_agent: subject.context.user_agent,
        last_seen_version: "1.5.16",
        last_seen_at: DateTime.utc_now()
    }

    {:ok, _reply, socket} =
      PortalAPI.Client.V3.Socket
      |> socket("client:#{client.id}", %{
        client: client,
        session_ref: make_ref(),
        subject: subject,
        client_version: "1.5.16",
        trust_anchor_certificate_ids: [],
        device_psk_versions: Keyword.get(opts, :device_psk_versions, MapSet.new())
      })
      |> subscribe_and_join(PortalAPI.Client.V3.Channel, "client")

    assert_push "init", _
    socket
  end

  defp join_channel(device, subject, opts \\ []) do
    device = %{
      device
      | token_id: subject.credential.id,
        public_key: generate_public_key(),
        last_seen_user_agent: subject.context.user_agent,
        last_seen_version: "1.5.16",
        last_seen_at: DateTime.utc_now()
    }

    {:ok, _reply, socket} =
      PortalAPI.Device.Socket
      |> socket("device:#{device.id}", %{
        client: device,
        session_ref: make_ref(),
        subject: subject,
        client_version: "1.5.16",
        proto_range: %{min: 3, max: 5},
        trust_anchor_certificate_ids: [],
        device_psk_versions: Keyword.get(opts, :device_psk_versions, MapSet.new())
      })
      |> subscribe_and_join(PortalAPI.Device.V1.Channel, "device")

    socket
  end

  # The parts of a message whose values are part of the protocol, not only their type.
  @literal_paths [["psk_mode"], ["connection"], ["target", "type"], ["type"], ["reason"]]

  defp assert_matches_fixture(event, payload, name) do
    fixture = read_fixture(name)
    actual = payload |> JSON.encode!() |> JSON.decode!()

    assert fixture["event"] == event

    assert same_shape?(actual, fixture["payload"]),
           "#{event} no longer has the fields of #{name}.json:\n#{JSON.encode!(actual)}"

    for path <- @literal_paths do
      assert get_in(actual, path) == get_in(fixture["payload"], path), "#{name}.json differs at #{inspect(path)}"
    end
  end

  defp fixture_payload(name), do: read_fixture(name)["payload"]

  defp read_fixture(name), do: Path.join(@wire_fixtures, name <> ".json") |> File.read!() |> JSON.decode!()

  # Objects need the same keys; each element of a list needs the shape of some element in the
  # fixture's list; anything else needs the same JSON type.
  defp same_shape?(actual, expected) when is_map(expected) do
    is_map(actual) and Enum.sort(Map.keys(actual)) == Enum.sort(Map.keys(expected)) and
      Enum.all?(expected, fn {key, value} -> same_shape?(actual[key], value) end)
  end

  defp same_shape?(actual, expected) when is_list(expected) do
    is_list(actual) and Enum.all?(actual, fn element -> Enum.any?(expected, &same_shape?(element, &1)) end)
  end

  defp same_shape?(actual, expected), do: json_type(actual) == json_type(expected)

  defp json_type(value) when is_binary(value), do: :string
  defp json_type(value) when is_number(value), do: :number
  defp json_type(value) when is_boolean(value), do: :boolean
  defp json_type(nil), do: :null
  defp json_type(value) when is_map(value), do: :object
  defp json_type(value) when is_list(value), do: :array
end
