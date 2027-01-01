defmodule PortalAPI.Client.Channel.CreateFlowTest do
  use PortalAPI.Client.ChannelCase, async: true

  describe "handle_in/3 create_flow" do
    test "uses authorization messages on the v2 channel", %{client: client, subject: subject} do
      socket = join_channel(client, subject, channel: PortalAPI.Client.V2.Channel)
      assert_push "init", _init_payload
      resource_id = Ecto.UUID.generate()

      push(socket, "request_authorization", %{"resource_id" => resource_id})

      assert_push "authorization_creation_failed", %{
        reason: :not_found,
        resource_id: ^resource_id
      }
    end

    test "returns error when resource is not found", %{client: client, subject: subject} do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      resource_id = Ecto.UUID.generate()

      push(socket, "create_flow", %{
        "resource_id" => resource_id,
        "connected_gateway_ids" => []
      })

      assert_push "flow_creation_failed", %{reason: :not_found, resource_id: ^resource_id}
    end

    test "returns error when all gateways are offline", %{
      client: client,
      subject: subject,
      dns_resource: resource,
      global_relay: global_relay
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      :ok = Portal.Presence.Relays.connect(global_relay)

      push(socket, "create_flow", %{
        "resource_id" => resource.id,
        "connected_gateway_ids" => []
      })

      assert_push "flow_creation_failed", %{reason: :offline, resource_id: resource_id}
      assert resource_id == resource.id
    end

    test "returns :not_found when client has no policy allowing access to resource", %{
      account: account,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      resource = resource_fixture(account: account)

      gateway = gateway_fixture(account: account) |> Repo.preload(:site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      attrs = %{
        "resource_id" => resource.id,
        "connected_gateway_ids" => []
      }

      push(socket, "create_flow", attrs)

      assert_push "flow_creation_failed", %{reason: :not_found, resource_id: resource_id}
      assert resource_id == resource.id
    end

    # In practice, this will only happen if a client maliciously sends a resource_id, because
    # it won't have this resource in its resource list.
    test "returns :not_found if resource isn't in connectable resources", %{
      account: account,
      client: client,
      group: group,
      site: site,
      gateway: gateway,
      membership: membership,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: membership
      })

      resource =
        resource_fixture(
          account: account,
          site: site
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :insert,
        struct: resource
      })

      policy =
        policy_fixture(
          account: account,
          group: group,
          resource: resource,
          conditions: [
            %{
              property: :remote_ip_location_region,
              operator: :is_not_in,
              values: [subject.context.remote_ip_location_region]
            }
          ]
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 300,
        op: :insert,
        struct: policy
      })

      attrs = %{
        "resource_id" => resource.id,
        "connected_gateway_ids" => []
      }

      gateway = Repo.preload(gateway, :site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      push(socket, "create_flow", attrs)

      assert_push "flow_creation_failed", %{
        reason: :not_found,
        resource_id: resource_id
      }

      assert resource_id == resource.id
    end

    test "returns error when all gateways connected to the resource are offline", %{
      account: account,
      client: client,
      subject: subject,
      dns_resource: resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      gateway = gateway_fixture(account: account) |> Repo.preload(:site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      push(socket, "create_flow", %{
        "resource_id" => resource.id,
        "connected_gateway_ids" => []
      })

      assert_push "flow_creation_failed", %{
        reason: :offline,
        resource_id: resource_id
      }

      assert resource_id == resource.id

      # Queue must NOT have buffered a policy_authorization for the offline
      # gateway: if it did, flushing would create a row that can never be
      # revoked via the dispatched `:reject_access` path (because no
      # `:authorize` ever reached a gateway).
      Portal.Queue.flush(Portal.Queue.name(:policy_authorization_queue))
      assert Repo.all(Portal.PolicyAuthorization) == []
    end

    test "returns online gateway connected to a resource", %{
      dns_resource: resource,
      dns_resource_policy: policy,
      membership: membership,
      client: client,
      gateway_token: gateway_token,
      gateway: gateway,
      global_relay: global_relay,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload

      :ok = Portal.Presence.Relays.connect(global_relay)

      :ok = PG.register(gateway.id)
      :ok = connect_gateway_presence(gateway, gateway_token.id)
      :ok = PubSub.subscribe(Portal.Sockets.socket_id(gateway_token.id))

      # Prime cache
      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: resource
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: policy
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: membership
      })

      push(socket, "create_flow", %{
        "resource_id" => resource.id,
        "connected_gateway_ids" => []
      })

      assert_receive {:authorize, {_channel_pid, _ref}, payload}

      assert %{
               initiator: received_client,
               resource: received_resource,
               expires_at: authorization_expires_at,
               ice_credentials: _ice_credentials,
               preshared_key: preshared_key
             } = payload

      assert received_client.id == client.id
      assert Ecto.UUID.load!(received_resource.id) == resource.id
      assert authorization_expires_at == socket.assigns.subject.expires_at
      assert String.length(preshared_key) == 44

      device_fields = [
        :device_serial,
        :device_uuid,
        :firebase_installation_id,
        :identifier_for_vendor
      ]

      assert Map.take(received_client, device_fields) == Map.take(client, device_fields)
    end

    test "ends the authorization when the attesting certificate expires", %{
      account: account,
      group: group,
      site: site,
      client: client,
      gateway_token: gateway_token,
      gateway: gateway,
      global_relay: global_relay,
      subject: subject
    } do
      resource = dns_resource_fixture(account: account, site: site, ip_stack: :ipv4_only)
      anchor = trust_anchor_fixture(account: account)

      policy_fixture(
        account: account,
        group: group,
        resource: resource,
        device_trust: :selected,
        trust_anchor_ids: [anchor.id]
      )

      attested_until = DateTime.add(DateTime.utc_now(), 10, :second)

      socket =
        join_channel(client, subject,
          attested?: true,
          attested_until: attested_until,
          trust_anchor_ids: [anchor.id]
        )

      assert_push "init", _init_payload

      :ok = Portal.Presence.Relays.connect(global_relay)
      :ok = PG.register(gateway.id)
      :ok = connect_gateway_presence(gateway, gateway_token.id)
      :ok = PubSub.subscribe(Portal.Sockets.socket_id(gateway_token.id))

      push(socket, "create_flow", %{"resource_id" => resource.id, "connected_gateway_ids" => []})

      assert_receive {:authorize, {_channel_pid, _ref}, payload}
      assert Ecto.UUID.load!(payload.resource.id) == resource.id
      assert payload.expires_at == attested_until
      assert DateTime.compare(attested_until, socket.assigns.subject.expires_at) == :lt
    end

    # End-to-end ordering test for the gateway create_flow path. The invariant
    # we're guarding against regressions of: a queued `policy_authorization`
    # that later fails to persist must produce a `:reject_access` AFTER the
    # original `:authorize`, never before. The sender-pid guarantee
    # (both sends originate from the Queue pid) is asserted at the Queue level
    # in `Portal.QueueTest`. Here we verify the channel correctly wires the
    # call site through the Queue: if it didn't, the row would never be
    # buffered and `on_failed` would never fire, so `:reject_access` would
    # never arrive.
    test "delivers :authorize to the gateway before :reject_access on FK violation",
         %{
           dns_resource: resource,
           dns_resource_policy: policy,
           membership: membership,
           client: client,
           gateway_token: gateway_token,
           gateway: gateway,
           global_relay: global_relay,
           subject: subject
         } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload

      :ok = Portal.Presence.Relays.connect(global_relay)
      :ok = PG.register(gateway.id)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: resource
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: policy
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: membership
      })

      push(socket, "create_flow", %{
        "resource_id" => resource.id,
        "connected_gateway_ids" => []
      })

      assert_receive {:authorize, {_channel_pid, _ref}, _allow_payload}

      # Force the queued insert to fail by deleting the policy parent row.
      # After flush, on_failed must fire reject_access for the orphaned entry.
      Portal.Repo.delete!(policy)
      Portal.Queue.flush(Portal.Queue.name(:policy_authorization_queue))

      client_id = client.id
      resource_id = resource.id
      assert_receive {:reject_access, %Portal.PolicyAuthorization{} = pa}
      assert pa.initiating_device_id == client_id
      assert pa.resource_id == resource_id
    end

    test "writes a grant whose policy, resource and device are unchanged at its flush", ctx do
      %{account: account, dns_resource: resource, client: client, subject: subject} = ctx
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      connect_flow_peers(ctx)

      push(socket, "create_flow", %{"resource_id" => resource.id, "connected_gateway_ids" => []})
      assert_receive {:authorize, {_channel_pid, _ref}, _payload}

      Portal.Queue.flush(Portal.Queue.name(:policy_authorization_queue))

      refute_receive {:reject_access, %Portal.PolicyAuthorization{}}, 200

      assert [_grant] =
               Repo.all(from(a in Portal.PolicyAuthorization, where: a.account_id == ^account.id))
    end

    test "rejects a grant whose policy is disabled before its flush", ctx do
      %{dns_resource: resource, dns_resource_policy: policy, client: client, subject: subject} =
        ctx

      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      connect_flow_peers(ctx)

      push(socket, "create_flow", %{"resource_id" => resource.id, "connected_gateway_ids" => []})
      assert_receive {:authorize, {_channel_pid, _ref}, _payload}

      policy |> Ecto.Changeset.change(is_disabled: true) |> Repo.update!()
      Portal.Queue.flush(Portal.Queue.name(:policy_authorization_queue))

      assert_lapsed_grant_rejected(ctx)
    end

    test "rejects a grant whose policy changed after the channel decided it", ctx do
      %{dns_resource: resource, dns_resource_policy: policy, client: client, subject: subject} =
        ctx

      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      connect_flow_peers(ctx)

      push(socket, "create_flow", %{"resource_id" => resource.id, "connected_gateway_ids" => []})
      assert_receive {:authorize, {_channel_pid, _ref}, _payload}

      policy
      |> Ecto.Changeset.change(
        conditions: [%{property: :remote_ip, operator: :is_in_cidr, values: ["192.0.2.0/24"]}]
      )
      |> Repo.update!()

      Portal.Queue.flush(Portal.Queue.name(:policy_authorization_queue))

      assert_lapsed_grant_rejected(ctx)
    end

    test "rejects a grant whose resource changed after the channel decided it", ctx do
      %{dns_resource: resource, client: client, subject: subject} = ctx
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      connect_flow_peers(ctx)

      push(socket, "create_flow", %{"resource_id" => resource.id, "connected_gateway_ids" => []})
      assert_receive {:authorize, {_channel_pid, _ref}, _payload}

      resource |> Ecto.Changeset.change(address: "moved.example.com") |> Repo.update!()
      Portal.Queue.flush(Portal.Queue.name(:policy_authorization_queue))

      assert_lapsed_grant_rejected(ctx)
    end

    test "rejects a grant whose device is unverified before its flush", ctx do
      %{dns_resource: resource, client: client, subject: subject} = ctx

      client = client |> Ecto.Changeset.change(verified_at: DateTime.utc_now()) |> Repo.update!()

      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      connect_flow_peers(ctx)

      push(socket, "create_flow", %{"resource_id" => resource.id, "connected_gateway_ids" => []})
      assert_receive {:authorize, {_channel_pid, _ref}, _payload}

      client |> Ecto.Changeset.change(verified_at: nil) |> Repo.update!()
      Portal.Queue.flush(Portal.Queue.name(:policy_authorization_queue))

      assert_lapsed_grant_rejected(ctx)
    end

    test "returns online gateway connected to an internet resource", %{
      account: account,
      membership: membership,
      internet_resource_policy: policy,
      internet_gateway: gateway,
      internet_resource: resource,
      client: client,
      global_relay: global_relay,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload

      update_account(account,
        features: %{
          internet_resource: true
        }
      )

      :ok = Portal.Presence.Relays.connect(global_relay)

      :ok = PG.register(gateway.id)

      gateway = Repo.preload(gateway, :site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)
      PubSub.subscribe(Portal.Sockets.socket_id(gateway_token.id))

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: resource
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: policy
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: membership
      })

      push(socket, "create_flow", %{
        "resource_id" => resource.id,
        "connected_gateway_ids" => []
      })

      assert_receive {:authorize, {_channel_pid, _ref}, payload}

      assert %{
               initiator: recv_client,
               resource: recv_resource,
               expires_at: authorization_expires_at,
               ice_credentials: _ice_credentials,
               preshared_key: preshared_key
             } = payload

      assert recv_client.id == client.id
      assert Ecto.UUID.load!(recv_resource.id) == resource.id
      assert authorization_expires_at == socket.assigns.subject.expires_at
      assert String.length(preshared_key) == 44
    end

    test "broadcasts authorize_flow to the gateway and flow_created to the client", %{
      dns_resource: resource,
      dns_resource_policy: policy,
      membership: membership,
      client: client,
      gateway_token: gateway_token,
      gateway: gateway,
      subject: subject,
      global_relay: global_relay
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      :ok = Portal.Presence.Relays.connect(global_relay)
      :ok = PG.register(gateway.id)

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: resource
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: policy
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: membership
      })

      :ok = connect_gateway_presence(gateway, gateway_token.id)
      PubSub.subscribe(Portal.Sockets.socket_id(gateway_token.id))

      push(socket, "create_flow", %{
        "resource_id" => resource.id,
        "connected_gateway_ids" => []
      })

      assert_receive {:authorize, {channel_pid, ref}, payload}

      assert %{
               resource: %{id: rid_bytes},
               expires_at: authorization_expires_at,
               preshared_key: preshared_key
             } = payload

      resource_id = Ecto.UUID.load!(rid_bytes)

      Portal.Queue.flush(Portal.Queue.name(:policy_authorization_queue))

      policy_authorization =
        Repo.get_by!(Portal.PolicyAuthorization,
          initiating_device_id: client.id,
          resource_id: resource.id
        )

      assert policy_authorization.initiating_device_id == client.id
      assert policy_authorization.resource_id == resource_id
      assert policy_authorization.receiving_device_id == gateway.id
      assert policy_authorization.policy_id == policy.id
      assert policy_authorization.token_id == subject.credential.id

      assert resource_id == resource.id
      assert authorization_expires_at == socket.assigns.subject.expires_at

      send(
        channel_pid,
        {:authorized, ref, authorized_by(gateway, payload)}
      )

      gateway_group_id = gateway.site.id
      gateway_id = gateway.id
      gateway_public_key = gateway.public_key
      gateway_ipv4 = gateway.ipv4
      gateway_ipv6 = gateway.ipv6

      assert_push "flow_created", payload

      assert %{
               gateway_public_key: ^gateway_public_key,
               gateway_ipv4: ^gateway_ipv4,
               gateway_ipv6: ^gateway_ipv6,
               resource_id: ^resource_id,
               client_ice_credentials: %{
                 username: client_ice_username,
                 password: client_ice_password
               },
               gateway_group_id: ^gateway_group_id,
               gateway_id: ^gateway_id,
               gateway_ice_credentials: %{
                 username: gateway_ice_username,
                 password: gateway_ice_password
               },
               preshared_key: ^preshared_key
             } = payload

      refute Map.has_key?(payload, :site_id)

      assert String.length(client_ice_username) == 4
      assert String.length(client_ice_password) == 22
      assert String.length(gateway_ice_username) == 4
      assert String.length(gateway_ice_password) == 22
      assert client_ice_username != gateway_ice_username
      assert client_ice_password != gateway_ice_password

      public_only_hash =
        [client.id, socket.assigns.client.public_key, gateway.id, gateway.public_key]
        |> Enum.join(":")
        |> then(&:crypto.hash(:sha256, &1))
        |> Base.encode32(case: :lower, padding: false)

      refute String.starts_with?(public_only_hash, client_ice_username <> client_ice_password)
    end

    test "pushes flow_created on an :authorized reply from the gateway", %{
      dns_resource: resource,
      dns_resource_policy: policy,
      membership: membership,
      client: client,
      gateway_token: gateway_token,
      gateway: gateway,
      subject: subject,
      global_relay: global_relay
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      :ok = Portal.Presence.Relays.connect(global_relay)
      :ok = PG.register(gateway.id)

      for struct <- [resource, policy, membership] do
        send(socket.channel_pid, %Changes.Change{
          lsn: System.unique_integer([:positive, :monotonic]),
          op: :insert,
          struct: struct
        })
      end

      :ok = connect_gateway_presence(gateway, gateway_token.id)

      push(socket, "create_flow", %{
        "resource_id" => resource.id,
        "connected_gateway_ids" => []
      })

      assert_receive {:authorize, {_channel_pid, ref}, payload}

      send(
        socket.channel_pid,
        {:authorized, ref, authorized_by(gateway, payload)}
      )

      resource_id = resource.id
      gateway_id = gateway.id
      gateway_public_key = gateway.public_key
      preshared_key = payload.preshared_key

      assert_push "flow_created", %{
        resource_id: ^resource_id,
        gateway_id: ^gateway_id,
        gateway_public_key: ^gateway_public_key,
        preshared_key: ^preshared_key
      }
    end

    test "ingest tokens carry uploads_enabled=true when the policy opts in", %{
      account: account,
      group: group,
      site: site,
      client: client,
      gateway_token: gateway_token,
      gateway: gateway,
      subject: subject,
      global_relay: global_relay
    } do
      resource = resource_fixture(account: account, site: site)

      policy_fixture(
        account: account,
        group: group,
        resource: resource,
        flow_log_uploads_enabled: true
      )

      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      :ok = Portal.Presence.Relays.connect(global_relay)
      :ok = PG.register(gateway.id)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      push(socket, "create_flow", %{
        "resource_id" => resource.id,
        "connected_gateway_ids" => []
      })

      assert_receive {:authorize, {channel_pid, ref}, payload}
      assert is_binary(payload.responder_token)

      assert {:ok, responder_claims, _account} =
               Portal.FlowLogToken.verify(payload.responder_token)

      assert responder_claims["uploads_enabled"] == true
      assert responder_claims["role"] == "responder"
      assert responder_claims["resource_type"] == Atom.to_string(resource.type)
      assert responder_claims["initiator_actor_email"] == subject.actor.email
      assert responder_claims["initiator_device_serial"] == client.device_serial

      assert responder_claims["initiator_ips"] == [
               Portal.Types.IP.to_string(client.ipv4),
               Portal.Types.IP.to_string(client.ipv6)
             ]

      send(
        channel_pid,
        {:authorized, ref, authorized_by(gateway, payload)}
      )

      assert_push "flow_created", %{flow_logs_ingest_token: initiator_token}
      assert is_binary(initiator_token)
      assert initiator_token != payload.responder_token

      assert {:ok, initiator_claims, _account} = Portal.FlowLogToken.verify(initiator_token)
      assert initiator_claims["uploads_enabled"] == true
      assert initiator_claims["role"] == "initiator"
    end

    test "ingest tokens carry uploads_enabled=false when the policy opts out", %{
      account: account,
      group: group,
      site: site,
      client: client,
      gateway_token: gateway_token,
      gateway: gateway,
      subject: subject,
      global_relay: global_relay
    } do
      resource = resource_fixture(account: account, site: site)

      policy_fixture(
        account: account,
        group: group,
        resource: resource,
        flow_log_uploads_enabled: false
      )

      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      :ok = Portal.Presence.Relays.connect(global_relay)
      :ok = PG.register(gateway.id)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      push(socket, "create_flow", %{
        "resource_id" => resource.id,
        "connected_gateway_ids" => []
      })

      assert_receive {:authorize, {channel_pid, ref}, payload}
      assert is_binary(payload.responder_token)

      assert {:ok, responder_claims, _account} =
               Portal.FlowLogToken.verify(payload.responder_token)

      assert responder_claims["uploads_enabled"] == false

      send(
        channel_pid,
        {:authorized, ref, authorized_by(gateway, payload)}
      )

      assert_push "flow_created", %{flow_logs_ingest_token: initiator_token}
      assert is_binary(initiator_token)

      assert {:ok, initiator_claims, _account} = Portal.FlowLogToken.verify(initiator_token)
      assert initiator_claims["uploads_enabled"] == false
    end

    test "flow_created sends site_id to clients that support renamed site payloads", %{
      client: client,
      subject: subject,
      dns_resource: resource,
      gateway: gateway
    } do
      subject =
        put_user_agent(subject, "Windows/10.0.22631 gui-client/1.5.10 (x86_64; 24.1.0)")

      socket = join_channel(client, subject)
      assert_push "init", _init_payload

      timer_ref = Process.send_after(self(), :pending_flow_timeout, 60_000)
      request_ref = make_ref()

      :sys.replace_state(socket.channel_pid, fn state ->
        put_in(
          state.assigns.pending_authorizations,
          %{resource.id => {request_ref, timer_ref, "ingest-token", nil, gateway.id}}
        )
      end)

      preshared_key = "PSK"

      ice_credentials = %{
        initiator: %{username: "A", password: "B"},
        receiver: %{username: "C", password: "D"}
      }

      send(
        socket.channel_pid,
        {:authorized, request_ref,
         %{
           receiver_id: gateway.id,
           resource_id: resource.id,
           site_id: gateway.site.id,
           name: gateway.name,
           slug: gateway.slug,
           public_key: gateway.public_key,
           ipv4: gateway.ipv4,
           ipv6: gateway.ipv6,
           preshared_key: preshared_key,
           ice_credentials: ice_credentials,
           use_iceless: false,
           measure_path_mtu: false
         }}
      )

      site_id = gateway.site.id

      assert_push "flow_created", payload

      assert %{
               resource_id: resource_id,
               site_id: ^site_id,
               gateway_id: gateway_id,
               preshared_key: ^preshared_key
             } = payload

      assert resource_id == resource.id
      assert gateway_id == gateway.id
      refute Map.has_key?(payload, :gateway_group_id)
      refute_receive :pending_flow_timeout
    end

    test "works with service accounts", %{
      account: account,
      dns_resource: resource,
      dns_resource_policy: policy,
      membership: membership,
      gateway: gateway,
      global_relay: global_relay,
      group: group
    } do
      actor = actor_fixture(type: :service_account, account: account)
      client = client_fixture(account: account, actor: actor) |> fetch_device!()
      membership_fixture(account: account, actor: actor, group: group)

      identity = identity_fixture(account: account, actor: actor)
      subject = subject_fixture(account: account, actor: actor, identity: identity)

      {:ok, _reply, socket} =
        PortalAPI.Client.Socket
        |> socket("client:#{client.id}", %{
          client: with_session(client, subject, nil),
          session_ref: make_ref(),
          subject: subject,
          client_version: nil
        })
        |> subscribe_and_join(PortalAPI.Client.Channel, "client")

      :sys.get_state(socket.channel_pid)
      assert_push "init", _init_payload

      :ok = Portal.Presence.Relays.connect(global_relay)

      gateway = Repo.preload(gateway, :site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)
      PubSub.subscribe(Portal.Sockets.socket_id(gateway_token.id))

      :ok = PG.register(gateway.id)

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: resource
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: policy
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: membership
      })

      push(socket, "create_flow", %{
        "resource_id" => resource.id,
        "connected_gateway_ids" => []
      })

      assert_receive {:authorize, {_channel_pid, _ref}, _payload}
    end

    test "selects compatible gateway versions", %{
      account: account,
      site: site,
      dns_resource: resource,
      dns_resource_policy: _policy,
      membership: _membership,
      subject: subject,
      client: client,
      global_relay: global_relay
    } do
      :ok =
        Portal.Presence.Relays.connect(global_relay)

      # Use an older client version for this test
      client_version = "1.4.55"

      gateway =
        gateway_fixture(
          account: account,
          site: site,
          last_seen_user_agent: "Linux/24.04 connlib/1.0.412",
          last_seen_version: "1.0.412"
        )
        |> Repo.preload(:site)

      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      :ok = PG.register(gateway.id)

      {:ok, _reply, socket} =
        PortalAPI.Client.Socket
        |> socket("client:#{client.id}", %{
          client: with_session(client, subject, client_version),
          session_ref: make_ref(),
          subject: subject,
          client_version: client_version
        })
        |> subscribe_and_join(PortalAPI.Client.Channel, "client")

      :sys.get_state(socket.channel_pid)
      assert_push "init", _init_payload

      push(socket, "create_flow", %{
        "resource_id" => resource.id,
        "connected_gateway_ids" => []
      })

      assert_push "flow_creation_failed", %{
        reason: :version_mismatch,
        resource_id: resource_id
      }

      assert resource_id == resource.id

      gateway =
        gateway_fixture(
          account: account,
          site: site,
          last_seen_user_agent: "Linux/24.04 connlib/1.4.11",
          last_seen_version: "1.4.11"
        )
        |> Repo.preload(:site)

      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)
      :ok = PG.register(gateway.id)

      push(socket, "create_flow", %{
        "resource_id" => resource.id,
        "connected_gateway_ids" => []
      })

      assert_receive {:authorize, {_channel_pid, _ref}, _payload}
    end

    test "selects already connected gateway", %{
      account: account,
      site: site,
      dns_resource: resource,
      dns_resource_policy: policy,
      membership: membership,
      global_relay: global_relay,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload

      :ok = Portal.Presence.Relays.connect(global_relay)

      gateway1 =
        gateway_fixture(
          account: account,
          site: site
        )
        |> Repo.preload(:site)

      gateway_token = gateway_token_fixture(account: account, site: gateway1.site)

      :ok = connect_gateway_presence(gateway1, gateway_token.id)

      gateway2 =
        gateway_fixture(
          account: account,
          site: site
        )

      :ok = connect_gateway_presence(gateway2, gateway_token.id)

      :ok = PG.register(gateway1.id)
      :ok = PG.register(gateway2.id)

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: resource
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: policy
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: membership
      })

      push(socket, "create_flow", %{
        "resource_id" => resource.id,
        "connected_gateway_ids" => [gateway2.id]
      })

      assert_receive {:authorize, {_channel_pid, _ref}, %{}}

      Portal.Queue.flush(Portal.Queue.name(:policy_authorization_queue))

      assert Repo.get_by(Portal.PolicyAuthorization,
               resource_id: resource.id,
               receiving_device_id: gateway2.id,
               account_id: account.id
             )

      push(socket, "create_flow", %{
        "resource_id" => resource.id,
        "connected_gateway_ids" => [gateway1.id]
      })

      assert_receive {:authorize, {_channel_pid, _ref}, %{}}

      Portal.Queue.flush(Portal.Queue.name(:policy_authorization_queue))

      assert Repo.get_by(Portal.PolicyAuthorization,
               resource_id: resource.id,
               receiving_device_id: gateway1.id,
               account_id: account.id
             )
    end
  end

  describe "handle_info/2 authorization_creation_timeout" do
    test "pushes flow_creation_failed when gateway does not respond in time", %{
      dns_resource: resource,
      dns_resource_policy: policy,
      membership: membership,
      client: client,
      gateway_token: gateway_token,
      gateway: gateway,
      global_relay: global_relay,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      :ok = Portal.Presence.Relays.connect(global_relay)
      :ok = PG.register(gateway.id)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: resource
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: policy
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: membership
      })

      push(socket, "create_flow", %{
        "resource_id" => resource.id,
        "connected_gateway_ids" => []
      })

      assert_receive {:authorize, {_channel_pid, _ref}, _payload}

      fire_authorization_creation_timeout(socket.channel_pid, resource.id)

      assert_push "flow_creation_failed", %{resource_id: resource_id, reason: :offline}
      assert resource_id == resource.id
    end

    test "ignores a late :authorized reply after the flow has timed out", %{
      dns_resource: resource,
      dns_resource_policy: policy,
      membership: membership,
      client: client,
      gateway_token: gateway_token,
      gateway: gateway,
      global_relay: global_relay,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      :ok = Portal.Presence.Relays.connect(global_relay)
      :ok = PG.register(gateway.id)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: resource
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: policy
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: membership
      })

      push(socket, "create_flow", %{
        "resource_id" => resource.id,
        "connected_gateway_ids" => []
      })

      assert_receive {:authorize, {channel_pid, ref}, payload}

      fire_authorization_creation_timeout(channel_pid, resource.id)

      assert_push "flow_creation_failed", %{resource_id: resource_id, reason: :offline}
      assert resource_id == resource.id

      send(
        channel_pid,
        {:authorized, ref, authorized_by(gateway, payload)}
      )

      # The late connect should be ignored — no "flow_created" push
      refute_push "flow_created", _
    end

    test "accepts :authorized only for the pending request and its gateway", %{
      account: account,
      dns_resource: resource,
      dns_resource_policy: policy,
      membership: membership,
      client: client,
      gateway_token: gateway_token,
      gateway: gateway,
      global_relay: global_relay,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      :ok = Portal.Presence.Relays.connect(global_relay)
      :ok = PG.register(gateway.id)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      for struct <- [resource, policy, membership] do
        send(socket.channel_pid, %Changes.Change{
          lsn: System.unique_integer([:positive, :monotonic]),
          op: :insert,
          struct: struct
        })
      end

      push(socket, "create_flow", %{"resource_id" => resource.id, "connected_gateway_ids" => []})
      assert_receive {:authorize, {channel_pid, ref1}, payload1}

      push(socket, "create_flow", %{"resource_id" => resource.id, "connected_gateway_ids" => []})
      assert_receive {:authorize, {^channel_pid, ref2}, payload2}
      refute ref1 == ref2
      other_site = site_fixture(account: account)
      other_gateway = gateway_fixture(account: account, site: other_site)

      send(
        channel_pid,
        {:authorized, ref1, authorized_by(gateway, payload1)}
      )

      send(
        channel_pid,
        {:authorized, ref2, authorized_by(other_gateway, payload2)}
      )

      refute_push "flow_created", _

      send(
        channel_pid,
        {:authorized, ref2, authorized_by(gateway, payload2)}
      )

      assert_push "flow_created", %{resource_id: resource_id, gateway_id: gateway_id}
      assert resource_id == resource.id
      assert gateway_id == gateway.id
    end

    test "v2 pushes authorization_created and ignores its timeout after success", %{
      dns_resource: resource,
      dns_resource_policy: policy,
      membership: membership,
      client: client,
      gateway_token: gateway_token,
      gateway: gateway,
      global_relay: global_relay,
      subject: subject
    } do
      socket = join_channel(client, subject, channel: PortalAPI.Client.V2.Channel)
      assert_push "init", _init_payload
      :ok = Portal.Presence.Relays.connect(global_relay)
      :ok = PG.register(gateway.id)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: resource
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: policy
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: membership
      })

      push(socket, "request_authorization", %{
        "resource_id" => resource.id,
        "connected_gateway_ids" => []
      })

      assert_receive {:authorize, {channel_pid, ref}, payload}

      generation = gateway_authorization_generation(channel_pid, resource.id)

      send(
        channel_pid,
        {:authorized, ref, authorized_by(gateway, payload)}
      )

      assert_push "authorization_created", %{resource_id: resource_id}
      assert resource_id == resource.id

      send(channel_pid, {:authorization_creation_timeout, resource.id, generation})

      refute_push "authorization_creation_failed", _
    end

    test "second create_flow for same resource replaces the timer without dropping the flow", %{
      dns_resource: resource,
      dns_resource_policy: policy,
      membership: membership,
      client: client,
      gateway_token: gateway_token,
      gateway: gateway,
      global_relay: global_relay,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      :ok = Portal.Presence.Relays.connect(global_relay)
      :ok = PG.register(gateway.id)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      for struct <- [resource, policy, membership] do
        send(socket.channel_pid, %Changes.Change{
          lsn: System.unique_integer([:positive, :monotonic]),
          op: :insert,
          struct: struct
        })
      end

      push(socket, "create_flow", %{"resource_id" => resource.id, "connected_gateway_ids" => []})
      assert_receive {:authorize, {channel_pid, _ref1}, payload1}
      stale_generation = gateway_authorization_generation(channel_pid, resource.id)

      push(socket, "create_flow", %{"resource_id" => resource.id, "connected_gateway_ids" => []})
      assert_receive {:authorize, {^channel_pid, ref2}, payload2}
      assert payload2.ice_credentials == payload1.ice_credentials
      refute gateway_authorization_generation(channel_pid, resource.id) == stale_generation

      send(channel_pid, {:authorization_creation_timeout, resource.id, stale_generation})
      refute_push "flow_creation_failed", _

      send(
        channel_pid,
        {:authorized, ref2, authorized_by(gateway, payload2)}
      )

      assert_push "flow_created", %{resource_id: resource_id}
      assert resource_id == resource.id
    end

    test "returns :offline when gateway is in presence but not registered in PG", %{
      client: client,
      subject: subject,
      gateway: gateway,
      gateway_token: gateway_token,
      dns_resource: resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", _

      gateway = Repo.preload(gateway, :site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)
      # Do NOT PG.register(gateway.id)

      push(socket, "create_flow", %{
        "resource_id" => resource.id,
        "connected_gateway_ids" => []
      })

      assert_push "flow_creation_failed", %{reason: :offline, resource_id: resource_id}
      assert resource_id == resource.id
    end

    test "returns :forbidden with violated_properties when all policies are violated", %{
      client: client,
      subject: subject,
      dns_resource: resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", _

      :sys.replace_state(socket.channel_pid, fn state ->
        %{state | assigns: %{state.assigns | cache: %{state.assigns.cache | policies: %{}}}}
      end)

      push(socket, "create_flow", %{
        "resource_id" => resource.id,
        "connected_gateway_ids" => []
      })

      assert_push "flow_creation_failed", %{
        reason: :forbidden,
        resource_id: resource_id,
        violated_properties: _
      }

      assert resource_id == resource.id
    end

    test "returns :version_mismatch when client version string is invalid", %{
      client: client,
      subject: subject,
      gateway: gateway,
      gateway_token: gateway_token,
      dns_resource: resource
    } do
      # Join with a valid version so recompute_authorized_resources doesn't crash,
      # then replace only the client_version assign with an invalid string.
      socket = join_channel(client, subject)
      assert_push "init", _

      :sys.replace_state(socket.channel_pid, fn state ->
        %{state | assigns: %{state.assigns | client_version: "not-a-semver"}}
      end)

      gateway = Repo.preload(gateway, :site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      push(socket, "create_flow", %{
        "resource_id" => resource.id,
        "connected_gateway_ids" => []
      })

      assert_push "flow_creation_failed", %{reason: :version_mismatch, resource_id: resource_id}
      assert resource_id == resource.id
    end

    test "returns :version_mismatch when gateway has no version", %{
      account: account,
      client: client,
      subject: subject,
      site: site,
      dns_resource: resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", _

      gateway =
        gateway_fixture(
          account: account,
          site: site,
          last_seen_version: nil
        )
        |> Repo.preload(:site)

      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      push(socket, "create_flow", %{
        "resource_id" => resource.id,
        "connected_gateway_ids" => []
      })

      assert_push "flow_creation_failed", %{reason: :version_mismatch, resource_id: resource_id}
      assert resource_id == resource.id
    end
  end

  describe "handle_in/3 create_flow for static_device_pool" do
    setup %{account: account, group: group, actor: actor, subject: subject} do
      # Override the default subject's user_agent so device pool resources
      # are eligible for the connectable list (apple >= 1.5.16).
      subject = %{
        subject
        | context: %{
            subject.context
            | user_agent: "Mac OS/14 apple-client/1.5.16"
          }
      }

      _ = actor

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
        device_pool_resource_fixture(account: account, devices: [target_client])

      policy_fixture(account: account, group: group, resource: pool_resource)

      %{
        subject: subject,
        target_actor: target_actor,
        target_client: target_client,
        target_subject: target_subject,
        pool_resource: pool_resource
      }
    end

    test "prepare_connection replies offline for a pool", %{
      client: client,
      subject: subject,
      pool_resource: pool_resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", _

      ref = push(socket, "prepare_connection", %{"resource_id" => pool_resource.id})
      assert_reply ref, :error, %{reason: :offline}
    end

    test "sends authorized to both clients when target ipv4 is found in presence", %{
      client: client,
      subject: subject,
      target_client: target_client,
      target_subject: target_subject,
      pool_resource: pool_resource
    } do
      initiating_socket = join_channel(client, subject)
      assert_push "init", _

      join_channel(target_client, target_subject)
      assert_push "init", _

      target_ip = Portal.Types.INET.to_string(target_client.ipv4)
      target_client_id = target_client.id
      target_client_name = target_client.name
      target_client_slug = target_client.slug
      initiating_client_id = client.id
      initiating_client_name = client.name
      initiating_client_slug = client.slug

      push(initiating_socket, "create_flow", %{
        "resource_id" => pool_resource.id,
        "ipv4" => target_ip
      })

      assert_push "client_device_access_authorized",
                  %{
                    client_id: ^target_client_id,
                    client_name: ^target_client_name,
                    client_slug: ^target_client_slug,
                    ice_role: :controlling
                  } = source_payload

      # The initiator already knows which resource they're flowing to; they sent
      # the create_flow with that resource_id. They also don't need expires_at
      # (mirrors flow_created for gateway flows) — the portal will push a denial
      # when access is revoked.
      refute Map.has_key?(source_payload, :resource)
      refute Map.has_key?(source_payload, :subject)
      refute Map.has_key?(source_payload, :expires_at)
      refute Map.has_key?(source_payload, :client_fqdns)

      assert_push "client_device_access_authorized",
                  %{
                    client_id: ^initiating_client_id,
                    client_name: ^initiating_client_name,
                    client_slug: ^initiating_client_slug,
                    ice_role: :controlled,
                    expires_at: target_expires_at
                  } = target_payload

      # The target gets the full resource view so connlib can enforce filters.
      pool_resource_id = pool_resource.id
      assert %{id: ^pool_resource_id, type: :static_device_pool} = target_payload.resource
      assert is_list(target_payload.resource.filters)
      refute Map.has_key?(target_payload, :subject)

      assert {:ok, claims, _account} =
               Portal.FlowLogToken.verify(target_payload.flow_logs_ingest_token)

      assert claims["role"] == "responder"
      assert claims["initiator_actor_id"] == subject.actor.id
      assert claims["initiator_actor_name"] == subject.actor.name

      for claim <- ~w[initiator_actor_email initiator_auth_provider_id initiator_device_serial
                      initiator_device_uuid initiator_device_identifier_for_vendor
                      initiator_device_firebase_installation_id] do
        refute Map.has_key?(claims, claim)
      end

      assert {:ok, initiator_claims, _account} =
               Portal.FlowLogToken.verify(source_payload.flow_logs_ingest_token)

      assert initiator_claims["initiator_actor_email"] == subject.actor.email
      assert initiator_claims["initiator_device_serial"] == client.device_serial

      refute Map.has_key?(target_payload, :client_fqdns)
      assert is_integer(target_expires_at)
    end

    test "sends matching ICE credentials that are keyed with a server secret", %{
      client: client,
      subject: subject,
      target_client: target_client,
      target_subject: target_subject,
      pool_resource: pool_resource
    } do
      initiating_socket = join_channel(client, subject)
      assert_push "init", _

      target_socket = join_channel(target_client, target_subject)
      assert_push "init", _

      push(initiating_socket, "create_flow", %{
        "resource_id" => pool_resource.id,
        "ipv4" => Portal.Types.INET.to_string(target_client.ipv4)
      })

      assert_push "client_device_access_authorized",
                  %{
                    ice_role: :controlling,
                    local_ice_credentials: initiator_credentials,
                    remote_ice_credentials: receiver_credentials
                  }

      assert_push "client_device_access_authorized",
                  %{
                    ice_role: :controlled,
                    local_ice_credentials: ^receiver_credentials,
                    remote_ice_credentials: ^initiator_credentials
                  }

      assert String.length(initiator_credentials.username) == 4
      assert String.length(initiator_credentials.password) == 22
      assert String.length(receiver_credentials.username) == 4
      assert String.length(receiver_credentials.password) == 22
      assert initiator_credentials != receiver_credentials

      public_only_hash =
        [
          client.id,
          initiating_socket.assigns.client.public_key,
          target_client.id,
          target_socket.assigns.client.public_key
        ]
        |> Enum.join(":")
        |> then(&:crypto.hash(:sha256, &1))
        |> Base.encode32(case: :lower, padding: false)

      refute String.starts_with?(
               public_only_hash,
               initiator_credentials.username <> initiator_credentials.password
             )
    end

    test "reports iceless inputs separately via telemetry", %{
      client: client,
      subject: subject,
      target_client: target_client,
      target_subject: target_subject,
      pool_resource: pool_resource
    } do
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

      initiating_socket = join_channel(client, subject)
      assert_push "init", _

      target_socket = join_channel(target_client, target_subject)
      assert_push "init", _

      # The account fixture has the feature on, so both peers advertising the
      # capability is the case where the connection actually goes ICE-less.
      push(initiating_socket, "set_snownet_capabilities", %{"iceless" => true})
      push(target_socket, "set_snownet_capabilities", %{"iceless" => true})

      # Synchronous call on each channel, so both capability pushes are out of
      # their mailboxes before the authorization can race them.
      :sys.get_state(initiating_socket.channel_pid)
      :sys.get_state(target_socket.channel_pid)

      push(initiating_socket, "create_flow", %{
        "resource_id" => pool_resource.id,
        "ipv4" => Portal.Types.INET.to_string(target_client.ipv4)
      })

      assert_push "client_device_access_authorized", %{use_iceless: true}

      # The handler runs in the emitting channel, so match on the target's pid to
      # ignore events from other tests sharing the globally attached handler.
      target_channel_pid = target_socket.channel_pid
      assert_receive {:authorization_granted, ^target_channel_pid, metadata}

      assert metadata == %{
               receiver: :client,
               iceless_feature_enabled: true,
               initiator_iceless_capable: true,
               receiver_iceless_capable: true
             }
    end

    test "negotiates path_mtu when both clients are capable", %{
      client: client,
      subject: subject,
      target_client: target_client,
      target_subject: target_subject,
      pool_resource: pool_resource
    } do
      initiating_socket = join_channel(client, subject)
      assert_push "init", _

      target_socket = join_channel(target_client, target_subject)
      assert_push "init", _

      push(initiating_socket, "set_snownet_capabilities", %{"path_mtu" => true})
      push(target_socket, "set_snownet_capabilities", %{"path_mtu" => true})

      :sys.get_state(initiating_socket.channel_pid)
      :sys.get_state(target_socket.channel_pid)

      push(initiating_socket, "create_flow", %{
        "resource_id" => pool_resource.id,
        "ipv4" => Portal.Types.INET.to_string(target_client.ipv4)
      })

      assert_push "client_device_access_authorized", %{
        ice_role: :controlled,
        measure_path_mtu: true
      }

      assert_push "client_device_access_authorized", %{
        ice_role: :controlling,
        measure_path_mtu: true
      }
    end

    test "sends authorized when target ipv6 is found in presence", %{
      client: client,
      subject: subject,
      target_client: target_client,
      target_subject: target_subject,
      pool_resource: pool_resource
    } do
      initiating_socket = join_channel(client, subject)
      assert_push "init", _

      join_channel(target_client, target_subject)
      assert_push "init", _

      target_ipv6 = Portal.Types.INET.to_string(target_client.ipv6)
      target_client_id = target_client.id

      push(initiating_socket, "create_flow", %{
        "resource_id" => pool_resource.id,
        "ipv6" => target_ipv6
      })

      assert_push "client_device_access_authorized", %{
        client_id: ^target_client_id,
        ice_role: :controlling
      }
    end

    test "sends denied with :offline when target is in pool but not online", %{
      client: client,
      subject: subject,
      target_client: target_client,
      pool_resource: pool_resource
    } do
      initiating_socket = join_channel(client, subject)
      assert_push "init", _

      target_ip = Portal.Types.INET.to_string(target_client.ipv4)
      target_client_id = target_client.id

      push(initiating_socket, "create_flow", %{
        "resource_id" => pool_resource.id,
        "ipv4" => target_ip
      })

      assert_push "client_device_access_denied", %{
        client_id: ^target_client_id,
        ipv4: ^target_ip,
        reason: :offline
      }
    end

    test "sends denied with :forbidden when target ipv4 is not a member of the pool",
         %{
           account: account,
           client: client,
           subject: subject,
           pool_resource: pool_resource
         } do
      other_actor = actor_fixture(account: account)
      other_client = client_fixture(account: account, actor: other_actor) |> fetch_device!()

      other_subject =
        subject_fixture(
          account: account,
          actor: other_actor,
          type: :client,
          user_agent: "Linux/24.04 gui-client/1.5.13"
        )

      initiating_socket = join_channel(client, subject)
      assert_push "init", _

      join_channel(other_client, other_subject)
      assert_push "init", _

      other_ip = Portal.Types.INET.to_string(other_client.ipv4)

      push(initiating_socket, "create_flow", %{
        "resource_id" => pool_resource.id,
        "ipv4" => other_ip
      })

      assert_push "client_device_access_denied", %{ipv4: ^other_ip, reason: :forbidden}
    end

    test "sends flow_creation_failed with :not_found when actor has no membership in policy's group",
         %{
           account: account,
           client: client,
           subject: subject,
           target_client: target_client
         } do
      pool =
        device_pool_resource_fixture(account: account, devices: [target_client])

      # Create a policy in another group the actor is not a member of — the resource
      # is therefore not in the actor's connectable_resources.
      other_group = group_fixture(account: account)
      policy_fixture(account: account, group: other_group, resource: pool)

      initiating_socket = join_channel(client, subject)
      assert_push "init", _

      target_ip = Portal.Types.INET.to_string(target_client.ipv4)

      push(initiating_socket, "create_flow", %{
        "resource_id" => pool.id,
        "ipv4" => target_ip
      })

      assert_push "flow_creation_failed", %{reason: :not_found}
    end

    test "sends denied with :ambiguous_address when both ipv4 and ipv6 are provided",
         %{client: client, subject: subject, pool_resource: pool_resource} do
      socket = join_channel(client, subject)
      assert_push "init", _

      push(socket, "create_flow", %{
        "resource_id" => pool_resource.id,
        "ipv4" => "100.65.0.1",
        "ipv6" => "fd00::1"
      })

      assert_push "client_device_access_denied", %{reason: :ambiguous_address}
    end

    test "sends denied with :missing_address when neither ipv4 nor ipv6 is provided",
         %{client: client, subject: subject, pool_resource: pool_resource} do
      socket = join_channel(client, subject)
      assert_push "init", _

      push(socket, "create_flow", %{"resource_id" => pool_resource.id})

      assert_push "client_device_access_denied", %{reason: :missing_address}
    end

    test "sends denied with :invalid_address when the IP string is malformed",
         %{client: client, subject: subject, pool_resource: pool_resource} do
      socket = join_channel(client, subject)
      assert_push "init", _

      push(socket, "create_flow", %{
        "resource_id" => pool_resource.id,
        "ipv4" => "not-an-ip"
      })

      assert_push "client_device_access_denied", %{reason: :invalid_address}
    end

    test "sends denied with :offline when target is in presence but disconnected from PG",
         %{
           account: account,
           client: client,
           subject: subject,
           target_client: target_client,
           target_subject: target_subject,
           pool_resource: pool_resource
         } do
      # Manually track presence without joining the channel — this is the race
      # window where presence still shows the target but PG.deliver fails.
      session_meta = %{
        ipv4: target_client.ipv4.address,
        ipv6: target_client.ipv6.address,
        name: target_client.name,
        public_key: Portal.DeviceFixtures.generate_public_key(),
        psk_base: target_client.psk_base,
        remote_ip: %Postgrex.INET{address: {100, 64, 0, 99}},
        version: "1.5.16",
        user_agent: "Mac OS/14 apple-client/1.5.16"
      }

      :ok =
        Presence.Devices.connect(
          target_client,
          target_subject.credential.id,
          session_meta
        )

      initiating_socket = join_channel(client, subject)
      assert_push "init", _

      target_ip = Portal.Types.INET.to_string(target_client.ipv4)
      target_client_id = target_client.id

      push(initiating_socket, "create_flow", %{
        "resource_id" => pool_resource.id,
        "ipv4" => target_ip
      })

      assert_push "client_device_access_denied", %{
        client_id: ^target_client_id,
        ipv4: ^target_ip,
        reason: :offline
      }

      # Queue must not buffer the row when the dispatch fails — flushing should
      # leave no `Portal.PolicyAuthorization` rows behind.
      Portal.Queue.flush(Portal.Queue.name(:policy_authorization_queue))
      assert Portal.Repo.all(Portal.PolicyAuthorization) == []

      _ = account
    end

    test "sends denied with :invalid_address when the ipv6 string is malformed",
         %{client: client, subject: subject, pool_resource: pool_resource} do
      socket = join_channel(client, subject)
      assert_push "init", _

      push(socket, "create_flow", %{
        "resource_id" => pool_resource.id,
        "ipv6" => "not-an-ipv6"
      })

      assert_push "client_device_access_denied", %{reason: :invalid_address}
    end

    test "sends denied with :offline when target ipv6 is in pool but not online",
         %{
           client: client,
           subject: subject,
           target_client: target_client,
           pool_resource: pool_resource
         } do
      socket = join_channel(client, subject)
      assert_push "init", _

      target_ipv6 = Portal.Types.INET.to_string(target_client.ipv6)
      target_client_id = target_client.id

      push(socket, "create_flow", %{
        "resource_id" => pool_resource.id,
        "ipv6" => target_ipv6
      })

      assert_push "client_device_access_denied", %{
        client_id: ^target_client_id,
        ipv6: ^target_ipv6,
        reason: :offline
      }
    end

    test "sends denied with :version_mismatch when target client predates the c2c message support",
         %{
           account: account,
           client: client,
           subject: subject,
           target_actor: target_actor,
           target_client: target_client,
           pool_resource: pool_resource
         } do
      # Apple < 1.5.14 does not handle client_device_access_authorized/denied
      old_target_subject =
        subject_fixture(
          account: account,
          actor: target_actor,
          type: :client,
          user_agent: "Mac OS/14 apple-client/1.5.13"
        )

      initiating_socket = join_channel(client, subject)
      assert_push "init", _

      join_channel(target_client, old_target_subject)
      assert_push "init", _

      target_ip = Portal.Types.INET.to_string(target_client.ipv4)
      target_client_id = target_client.id

      push(initiating_socket, "create_flow", %{
        "resource_id" => pool_resource.id,
        "ipv4" => target_ip
      })

      assert_push "client_device_access_denied", %{
        client_id: ^target_client_id,
        ipv4: ^target_ip,
        reason: :version_mismatch
      }
    end

    test "sends denied with :version_mismatch when initiator and target are on different minor versions",
         %{
           account: account,
           client: client,
           subject: subject,
           target_actor: target_actor,
           target_client: target_client,
           pool_resource: pool_resource
         } do
      # Initiator is on 1.5.16 (per setup); put target on a later minor with c2c support.
      mismatched_target_subject =
        subject_fixture(
          account: account,
          actor: target_actor,
          type: :client,
          user_agent: "Mac OS/14 apple-client/1.6.0"
        )

      initiating_socket = join_channel(client, subject)
      assert_push "init", _

      join_channel(target_client, mismatched_target_subject)
      assert_push "init", _

      target_ip = Portal.Types.INET.to_string(target_client.ipv4)
      target_client_id = target_client.id

      push(initiating_socket, "create_flow", %{
        "resource_id" => pool_resource.id,
        "ipv4" => target_ip
      })

      assert_push "client_device_access_denied", %{
        client_id: ^target_client_id,
        ipv4: ^target_ip,
        reason: :version_mismatch
      }
    end
  end
end
