defmodule PortalAPI.Client.Channel.JoinTest do
  use PortalAPI.Client.ChannelCase, async: true

  describe "join/3" do
    test "applies a change that commits while it loads its state", %{
      client: client,
      subject: subject,
      membership: membership,
      dns_resource: dns_resource
    } do
      after_query("policy_authorizations", client.id, fn ->
        Repo.delete!(membership)
        :ok = Changes.Hooks.Memberships.on_delete(1, wal(membership))
      end)

      join_channel(client, subject)
      assert_push "init", %{resources: resources}
      assert Enum.any?(resources, &(&1.id == dns_resource.id))

      dns_resource_id = dns_resource.id
      assert_push "resource_deleted", ^dns_resource_id
    end

    test "deletes the grants whose policy does not hold for this connection", %{
      account: account,
      actor: actor,
      group: group,
      membership: membership,
      client: client,
      subject: subject,
      site: site,
      gateway: gateway,
      dns_resource: dns_resource,
      dns_resource_policy: dns_resource_policy
    } do
      office_resource = dns_resource_fixture(account: account, site: site)

      office_policy =
        policy_fixture(
          account: account,
          group: group,
          resource: office_resource,
          conditions: [%{property: :remote_ip, operator: :is_in_cidr, values: ["192.0.2.0/24"]}]
        )

      grant_attrs = [
        account: account,
        actor: actor,
        client: client,
        gateway: gateway,
        group: group,
        membership: membership
      ]

      office_grant =
        Portal.PolicyAuthorizationFixtures.policy_authorization_fixture(
          grant_attrs ++ [resource: office_resource, policy: office_policy]
        )

      kept_grant =
        Portal.PolicyAuthorizationFixtures.policy_authorization_fixture(
          grant_attrs ++ [resource: dns_resource, policy: dns_resource_policy]
        )

      subject = %{subject | context: %{subject.context | remote_ip: {198, 51, 100, 7}}}
      join_channel(client, subject)
      assert_push "init", _init_payload

      refute Repo.get_by(Portal.PolicyAuthorization, account_id: account.id, id: office_grant.id)
      assert Repo.get_by(Portal.PolicyAuthorization, account_id: account.id, id: kept_grant.id)
    end

    test "keeps a grant whose address condition still holds", %{
      account: account,
      actor: actor,
      group: group,
      membership: membership,
      client: client,
      subject: subject,
      site: site,
      gateway: gateway
    } do
      office_resource = dns_resource_fixture(account: account, site: site)

      office_policy =
        policy_fixture(
          account: account,
          group: group,
          resource: office_resource,
          conditions: [%{property: :remote_ip, operator: :is_in_cidr, values: ["192.0.2.0/24"]}]
        )

      office_grant =
        Portal.PolicyAuthorizationFixtures.policy_authorization_fixture(
          account: account,
          actor: actor,
          client: client,
          gateway: gateway,
          group: group,
          membership: membership,
          resource: office_resource,
          policy: office_policy
        )

      subject = %{subject | context: %{subject.context | remote_ip: {192, 0, 2, 7}}}
      join_channel(client, subject)
      assert_push "init", _init_payload

      assert Repo.get_by(Portal.PolicyAuthorization, account_id: account.id, id: office_grant.id)
    end

    test "disconnects when the actor is disabled before it joins", %{
      actor: actor,
      client: client,
      subject: subject
    } do
      Process.flag(:trap_exit, true)
      actor |> Ecto.Changeset.change(is_disabled: true) |> Repo.update!()

      catch_exit(join_channel(client, subject))

      assert_push "disconnect", %{reason: "token_expired"}
      assert_receive {:EXIT, _pid, :shutdown}
      refute_push "init", _init_payload
    end

    test "joins as the actor of its token, not the actor the row recorded", %{
      account: account,
      client: client,
      subject: subject
    } do
      other = actor_fixture(account: account)
      other |> Ecto.Changeset.change(is_disabled: true) |> Repo.update!()
      client |> Ecto.Changeset.change(actor_id: other.id) |> Repo.update!()

      join_channel(client, subject)

      assert_push "init", _init_payload
    end

    test "disconnects when the account is disabled before it joins", %{
      account: account,
      client: client,
      subject: subject
    } do
      Process.flag(:trap_exit, true)
      account |> Ecto.Changeset.change(is_disabled: true) |> Repo.update!()

      catch_exit(join_channel(client, subject))

      assert_push "disconnect", %{reason: "token_expired"}
      assert_receive :socket_drain
      assert_receive {:EXIT, _pid, :shutdown}
      refute_push "init", _init_payload
    end

    test "tracks presence after join", %{account: account, client: client, subject: subject} do
      join_channel(client, subject)
      assert_push "init", _init_payload

      presence = Presence.Devices.Account.list(account.id)

      assert %{metas: [%{online_at: online_at, phx_ref: _ref}]} = Map.fetch!(presence, client.id)
      assert is_number(online_at)
    end

    test "tracks a legacy client as serving no site and having a TUN interface", %{
      account: account,
      client: client,
      subject: subject
    } do
      join_channel(client, subject)
      assert_push "init", _init_payload

      assert %{metas: [meta]} = Map.fetch!(Presence.Devices.Account.list(account.id), client.id)
      assert meta.site_ids == []
      assert meta.capabilities == [:tun]
      assert meta.proto_min == meta.proto_max
    end

    test "after_join enqueues the session and a flush persists it", %{
      client: client,
      subject: subject
    } do
      session_ref = make_ref()
      socket = join_channel(client, subject, session_ref: session_ref)
      assert_push "init", _init_payload

      Portal.Queue.flush(Portal.Queue.name(:client_session_queue))

      persisted =
        Portal.Repo.get_by!(Portal.Device, id: client.id, account_id: client.account_id)

      assert persisted.token_id == subject.credential.id
      assert persisted.public_key == socket.assigns.client.public_key
      assert persisted.last_seen_user_agent == socket.assigns.client.last_seen_user_agent
      assert persisted.last_seen_version == socket.assigns.client.last_seen_version
      assert persisted.last_seen_at
    end

    test "session logs preserve the subject's attestation snapshot", %{
      client: client,
      subject: subject
    } do
      subject =
        Portal.Authentication.Subject.with_device(subject, %{
          client
          | last_attested_device_serial: "SERIAL",
            last_attested_cert_issuer: <<0, 255>>,
            last_attested_at: ~U[2026-09-01 00:00:00Z]
        })

      join_channel(client, subject)
      assert_push "init", _init_payload
      Portal.Queue.flush(Portal.Queue.name(:client_session_queue))

      log = Portal.Repo.get_by!(Portal.SessionLog, account_id: client.account_id)
      assert log.subject["attested_device_serial"] == "SERIAL"
      assert log.subject["attested_cert_issuer"] == "AP8="
      assert log.subject["attested_at"] == "2026-09-01T00:00:00Z"
      refute Map.has_key?(log.subject, "attested_mdm_device_id")
    end

    test "a session the flush cannot write stays unconfirmed without a disconnect", %{
      client: client,
      subject: subject
    } do
      session_ref = make_ref()
      subject = put_in(subject.context.remote_ip_location_city, <<0xFF>>)
      socket = join_channel(client, subject, session_ref: session_ref)
      assert_push "init", _init_payload

      log = capture_log(fn -> Portal.Queue.flush(Portal.Queue.name(:client_session_queue)) end)
      assert log =~ "Queue client session on_flush crashed (1 entries)"

      assert {^session_ref, _timer_ref} =
               :sys.get_state(socket.channel_pid).assigns.session_durability

      refute_push "disconnect", _payload
      refute Portal.Repo.get_by(Portal.SessionLog, account_id: client.account_id)
    end

    test "an entry the database rejects does not end the other sessions in the batch", %{
      client: client,
      subject: subject
    } do
      session_ref = make_ref()
      socket = join_channel(client, subject, session_ref: session_ref)
      assert_push "init", _init_payload

      other = client_fixture()

      rejected = %{
        session_ref: make_ref(),
        account_id: other.account_id,
        device_id: other.id,
        token_id: nil,
        device_serial: <<0>>
      }

      queue = Portal.Queue.name(:client_session_queue)

      Portal.Queue.enqueue(queue, rejected,
        metadata: %{subject: %{}, timestamp: DateTime.utc_now()}
      )

      log = capture_log(fn -> Portal.Queue.flush(queue) end)
      assert log =~ "on_flush crashed (1 entries)"

      refute :sys.get_state(socket.channel_pid).assigns.session_durability
      refute_push "disconnect", _payload

      assert Portal.Repo.get_by!(Portal.SessionLog, account_id: client.account_id)
      refute Portal.Repo.get_by(Portal.SessionLog, account_id: other.account_id)
    end

    test "session_durability timer is cancelled by the queue's confirm message", %{
      client: client,
      subject: subject
    } do
      session_ref = make_ref()
      socket = join_channel(client, subject, session_ref: session_ref)
      assert_push "init", _init_payload

      assert {^session_ref, _timer_ref} =
               :sys.get_state(socket.channel_pid).assigns.session_durability

      Portal.Queue.flush(Portal.Queue.name(:client_session_queue))

      refute :sys.get_state(socket.channel_pid).assigns.session_durability
    end

    test "an abnormal channel exit drains the transport so connlib reconnects", %{
      client: client,
      subject: subject
    } do
      Process.flag(:trap_exit, true)

      socket = join_channel(client, subject)
      assert_push "init", _init_payload

      # In ChannelTest the test process is the transport_pid, so terminate/2's
      # drain lands in our mailbox.
      assert socket.transport_pid == self()

      # An abnormal stop runs terminate/2, modeling an in-process crash (e.g. a
      # Postgrex query raising on timeout). The harness links us, hence {:EXIT}.
      capture_log(fn ->
        GenServer.stop(socket.channel_pid, :boom)
        assert_receive {:EXIT, _pid, :boom}
      end)

      assert_receive :socket_drain
    end

    test "a graceful channel stop does NOT drain the transport", %{
      client: client,
      subject: subject
    } do
      Process.flag(:trap_exit, true)

      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      assert socket.transport_pid == self()

      # A :shutdown stop already sends phx_close, which connlib treats as a clean
      # reconnect, so terminate/2 must NOT additionally drain the transport.
      GenServer.stop(socket.channel_pid, :shutdown)

      refute_receive :socket_drain
    end

    test "does not crash when subject expiration is too large", %{
      client: client,
      subject: subject
    } do
      expires_at = DateTime.utc_now() |> DateTime.add(100_000_000_000, :millisecond)
      subject = %{subject | expires_at: expires_at}

      # We need to trap exits to avoid test process termination
      # because it is linked to the created test channel process
      Process.flag(:trap_exit, true)

      device = fetch_device!(client)

      {:ok, _reply, _socket} =
        PortalAPI.Client.Socket
        |> socket("client:#{client.id}", %{
          client: with_session(device, subject, nil),
          session_ref: make_ref(),
          subject: subject,
          client_version: nil
        })
        |> subscribe_and_join(PortalAPI.Client.Channel, "client")

      refute_receive {:EXIT, _pid, _}
      refute_receive {:socket_close, _pid, _}
    end

    test "pushes disconnect event and closes when the token is deleted", %{
      client: client,
      subject: subject
    } do
      Process.flag(:trap_exit, true)
      join_channel(client, subject)

      assert_push "init", _init_payload

      token = Repo.get_by(Portal.DeviceToken, id: subject.credential.id)

      data = %{
        "id" => token.id,
        "account_id" => token.account_id,
        "expires_at" => token.expires_at
      }

      lsn = System.unique_integer([:positive, :monotonic])
      Portal.Changes.Hooks.DeviceTokens.on_delete(lsn, data)

      assert_push "disconnect", %{reason: "token_expired"}
      assert_receive :socket_drain
      assert_receive {:EXIT, _pid, :shutdown}
    end

    test "pushes disconnect event and closes when the token is deleted before the join", %{
      client: client,
      subject: subject
    } do
      Process.flag(:trap_exit, true)
      Repo.delete!(Repo.get_by!(Portal.DeviceToken, id: subject.credential.id))
      :ok = PG.join(PG.device_actor_key(client.id, subject.actor.id))

      catch_exit(join_channel(client, subject))
      assert_push "disconnect", %{reason: "token_expired"}
      assert_receive :socket_drain
      refute_push "init", _
      refute_received {:superseded, _claim}
    end

    test "sends account slug in init message", %{
      account: account,
      client: client,
      subject: subject
    } do
      join_channel(client, subject)

      assert_push "init", %{account_slug: account_slug}
      assert account_slug == account.slug
    end

    test "sends no metrics config on older channels", %{
      client: client,
      subject: subject
    } do
      metrics_rule_fixture()
      socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)

      assert_push "init", init
      refute Map.has_key?(init, :metrics)
      refute_push "metrics_config", _payload

      send(socket.channel_pid, :refresh_metrics_token)
      refute_push "metrics_config", _payload
    end

    test "sends no metrics token without an ingest URL", %{
      client: client,
      subject: subject
    } do
      metrics_rule_fixture()
      socket = join_channel(client, subject, channel: PortalAPI.Client.V4.Channel)
      assert_push "init", _init_payload
      assert_push "metrics_config", %{endpoint: nil, token: nil, patterns: []}

      send(socket.channel_pid, :refresh_metrics_token)
      assert_push "metrics_config", %{endpoint: nil, token: nil, patterns: []}
    end

    test "sends no metrics token while no rule matches the client", %{
      client: client,
      subject: subject
    } do
      Portal.Config.put_env_override(
        :portal,
        :otlp_metrics_ingest_url,
        "https://otlp.example.com/v1/metrics"
      )

      metrics_rule_fixture(match: %{"device_type" => "gateway"})
      socket = join_channel(client, subject, channel: PortalAPI.Client.V4.Channel)
      assert_push "init", init
      refute Map.has_key?(init, :metrics)
      assert_push "metrics_config", %{token: nil, export_interval_secs: 60, patterns: []}

      send(socket.channel_pid, :refresh_metrics_token)
      assert_push "metrics_config", %{token: nil, patterns: []}
    end

    test "sends a metrics token after init and refreshes it", %{
      account: account,
      client: client,
      subject: subject
    } do
      Portal.Config.put_env_override(
        :portal,
        :otlp_metrics_ingest_url,
        "https://otlp.example.com/v1/metrics"
      )

      metrics_rule_fixture(match: %{"account_id" => account.id}, patterns: ["b"])
      socket = join_channel(client, subject, channel: PortalAPI.Client.V4.Channel)

      assert_push "init", _init_payload

      assert_push "metrics_config", %{
        endpoint: "https://otlp.example.com/v1/metrics",
        export_interval_secs: 60,
        patterns: ["b"],
        token: token
      }

      claims = JOSE.JWT.peek_payload(token).fields
      assert {:ok, version} = Portal.Version.fetch_version(subject.context.user_agent)
      assert claims["account_id"] == account.id
      assert claims["account_slug"] == account.slug
      assert claims["device_id"] == client.id
      assert claims["device_type"] == "client"
      assert claims["device_version"] == version
      assert claims["metrics"] == ["b"]
      refute Map.has_key?(claims, "label_devices")
      refute Map.has_key?(claims, "actor_id")

      plan = account |> Portal.Billing.plan_type() |> Atom.to_string()
      metrics_rule_fixture(match: %{"plan" => plan}, patterns: ["b", "a"])
      send(socket.channel_pid, :refresh_metrics_token)

      assert_push "metrics_config", %{patterns: ["a", "b"], token: token}
      assert JOSE.JWT.peek_payload(token).fields["metrics"] == ["a", "b"]
    end

    test "labels the client and its actor when a rule targets the actor, at the shortest export interval",
         %{
           account: account,
           actor: actor,
           client: client,
           subject: subject
         } do
      Portal.Config.put_env_override(
        :portal,
        :otlp_metrics_ingest_url,
        "https://otlp.example.com/v1/metrics"
      )

      metrics_rule_fixture(
        match: %{"account_id" => account.id},
        patterns: ["b"],
        export_interval_secs: 30
      )

      metrics_rule_fixture(
        match: %{"actor_id" => actor.id},
        patterns: ["*"],
        export_interval_secs: 10
      )

      metrics_rule_fixture(
        match: %{"device_id" => client.id},
        patterns: ["c"],
        expires_at: DateTime.add(DateTime.utc_now(), -1, :day)
      )

      join_channel(client, subject, channel: PortalAPI.Client.V4.Channel)

      assert_push "init", _init_payload

      assert_push "metrics_config", %{
        export_interval_secs: 10,
        patterns: ["*", "b"],
        token: token
      }

      claims = JOSE.JWT.peek_payload(token).fields
      assert claims["label_devices"] == true
      assert claims["actor_id"] == actor.id
      assert claims["device_id"] == client.id
    end

    test "labels every client of an account when an account-scoped rule asks to", %{
      account: account,
      actor: actor,
      client: client,
      subject: subject
    } do
      Portal.Config.put_env_override(
        :portal,
        :otlp_metrics_ingest_url,
        "https://otlp.example.com/v1/metrics"
      )

      metrics_rule_fixture(match: %{"account_id" => account.id}, label_devices: true)
      join_channel(client, subject, channel: PortalAPI.Client.V4.Channel)

      assert_push "init", _init_payload
      assert_push "metrics_config", %{patterns: ["*"], token: token}

      claims = JOSE.JWT.peek_payload(token).fields
      assert claims["label_devices"] == true
      assert claims["actor_id"] == actor.id
    end

    test "pushes the metrics config when a rule that matched or matches the client changes", %{
      account: account,
      actor: actor,
      client: client,
      subject: subject
    } do
      Portal.Config.put_env_override(
        :portal,
        :otlp_metrics_ingest_url,
        "https://otlp.example.com/v1/metrics"
      )

      socket = join_channel(client, subject, channel: PortalAPI.Client.V4.Channel)
      assert_push "init", _init_payload
      assert_push "metrics_config", %{token: nil}

      other = metrics_rule_fixture(match: %{"actor_id" => actor_fixture(account: account).id})
      send(socket.channel_pid, %Changes.Change{lsn: 100, op: :insert, struct: other})
      refute_push "metrics_config", _payload

      rule = metrics_rule_fixture(match: %{"actor_id" => actor.id}, patterns: ["a"])
      send(socket.channel_pid, %Changes.Change{lsn: 101, op: :insert, struct: rule})

      assert_push "metrics_config", %{token: token, patterns: ["a"]}
      assert JOSE.JWT.peek_payload(token).fields["metrics"] == ["a"]

      updated = rule |> Ecto.Changeset.change(match: other.match) |> Repo.update!()

      send(socket.channel_pid, %Changes.Change{
        lsn: 102,
        op: :update,
        old_struct: rule,
        struct: updated
      })

      assert_push "metrics_config", %{token: nil, patterns: []}

      send(socket.channel_pid, %Changes.Change{lsn: 103, op: :delete, old_struct: updated})
      refute_push "metrics_config", _payload

      send(socket.channel_pid, %Changes.Change{lsn: 101, op: :insert, struct: rule})
      refute_push "metrics_config", _payload
    end

    test "sends actor name in init message", %{
      actor: actor,
      client: client,
      subject: subject
    } do
      join_channel(client, subject)

      assert_push "init", %{actor_name: actor_name}
      assert actor_name == actor.name
    end

    test "sends session expiry in init message", %{
      client: client,
      subject: subject
    } do
      join_channel(client, subject)

      assert_push "init", %{expires_at: expires_at}
      assert expires_at == DateTime.to_unix(subject.expires_at, :second)
    end

    test "disables flow log uploads in init when the flow logs API URL is unset", %{
      client: client,
      subject: subject
    } do
      Portal.Config.put_env_override(:portal, :flow_logs_api_url, nil)

      join_channel(client, subject)

      assert_push "init", %{flow_logs: flow_logs}
      assert flow_logs == %{api_url: "", upload_interval_secs: 0, upload_batch_size: 0}
    end

    test "sends list of available resources after join", %{
      client: client,
      subject: subject,
      internet_site: internet_site,
      site: site,
      dns_resource: dns_resource,
      cidr_resource: cidr_resource,
      ip_resource: ip_resource,
      nonconforming_resource: nonconforming_resource,
      internet_resource: internet_resource,
      offline_resource: offline_resource
    } do
      join_channel(client, subject)

      assert_push "init", %{
        resources: resources,
        interface: interface,
        relays: relays,
        flow_logs: %{
          api_url: "https://flow-api.firezone.dev/",
          upload_interval_secs: 60,
          upload_batch_size: 1000
        }
      }

      assert length(resources) == 4
      assert length(relays) == 0

      assert %{
               id: dns_resource.id,
               type: :dns,
               ip_stack: :ipv4_only,
               name: dns_resource.name,
               address: dns_resource.address,
               address_description: dns_resource.address_description,
               gateway_groups: [
                 %{
                   id: site.id,
                   name: site.name
                 }
               ],
               filters: [
                 %{protocol: :tcp, port_range_end: 80, port_range_start: 80},
                 %{protocol: :tcp, port_range_end: 433, port_range_start: 433},
                 %{protocol: :udp, port_range_end: 200, port_range_start: 100},
                 %{protocol: :icmp}
               ]
             } in resources

      assert %{
               id: cidr_resource.id,
               type: :cidr,
               name: cidr_resource.name,
               address: cidr_resource.address,
               address_description: cidr_resource.address_description,
               gateway_groups: [
                 %{
                   id: site.id,
                   name: site.name
                 }
               ],
               filters: [
                 %{protocol: :tcp, port_range_end: 80, port_range_start: 80},
                 %{protocol: :tcp, port_range_end: 433, port_range_start: 433},
                 %{protocol: :udp, port_range_end: 200, port_range_start: 100},
                 %{protocol: :icmp}
               ]
             } in resources

      assert %{
               id: ip_resource.id,
               type: :cidr,
               name: ip_resource.name,
               address: "#{ip_resource.address}/32",
               address_description: ip_resource.address_description,
               gateway_groups: [
                 %{
                   id: site.id,
                   name: site.name
                 }
               ],
               filters: [
                 %{protocol: :tcp, port_range_end: 80, port_range_start: 80},
                 %{protocol: :tcp, port_range_end: 433, port_range_start: 433},
                 %{protocol: :udp, port_range_end: 200, port_range_start: 100},
                 %{protocol: :icmp}
               ]
             } in resources

      assert %{
               id: internet_resource.id,
               type: :internet,
               gateway_groups: [
                 %{
                   id: internet_site.id,
                   name: internet_site.name
                 }
               ],
               can_be_disabled: true
             } in resources

      refute Enum.any?(resources, &(&1.id == nonconforming_resource.id))
      refute Enum.any?(resources, &(&1.id == offline_resource.id))

      legacy_payload = Enum.find(resources, &(&1.id == dns_resource.id))
      refute Map.has_key?(legacy_payload, :sites)

      assert interface == %{
               ipv4: client.ipv4,
               ipv6: client.ipv6,
               upstream_dns: [
                 %{address: "[1:2:3:4:5:6:7:8]:53", protocol: :ip_port},
                 %{protocol: :ip_port, address: "1.1.1.1:53"},
                 %{protocol: :ip_port, address: "8.8.8.8:53"}
               ],
               upstream_do53: [
                 %{ip: "1:2:3:4:5:6:7:8"},
                 %{ip: "1.1.1.1"},
                 %{ip: "8.8.8.8"}
               ],
               upstream_doh: [],
               search_domain: "example.com"
             }
    end

    test "sends sites instead of gateway_groups to clients that support renamed site payloads", %{
      client: client,
      subject: subject,
      site: site,
      dns_resource: dns_resource
    } do
      subject =
        put_user_agent(subject, "Windows/10.0.22631 gui-client/1.5.10 (x86_64; 24.1.0)")

      join_channel(client, subject)

      assert_push "init", %{resources: resources}

      payload = Enum.find(resources, &(&1.id == dns_resource.id))

      assert payload.sites == [
               %{
                 id: site.id,
                 name: site.name
               }
             ]

      refute Map.has_key?(payload, :gateway_groups)
    end

    test "only sends the same resource once", %{
      account: account,
      actor: actor,
      subject: subject,
      client: client,
      dns_resource: resource
    } do
      identity_fixture(actor: actor, account: account)
      identity_fixture(actor: actor, account: account)

      second_group = group_fixture(account: account)
      membership_fixture(account: account, actor: actor, group: second_group)

      policy_fixture(
        account: account,
        group: second_group,
        resource: resource
      )

      PortalAPI.Client.Socket
      |> socket("client:#{client.id}", %{
        client: with_session(client, subject, nil),
        session_ref: make_ref(),
        subject: subject,
        client_version: nil
      })
      |> subscribe_and_join(PortalAPI.Client.Channel, "client")

      assert_push "init", %{resources: resources}
      assert Enum.count(resources, &(Map.get(&1, :address) == resource.address)) == 1
    end

    test "sends backwards compatible list of resources if client version is below 1.2", %{
      account: account,
      subject: subject,
      client: client,
      site: site,
      group: group
    } do
      star_mapped_resource =
        dns_resource_fixture(
          address: "**.glob-example.com",
          account: account,
          site: site
        )

      question_mark_mapped_resource =
        dns_resource_fixture(
          address: "*.question-example.com",
          account: account,
          site: site
        )

      mid_question_mark_mapped_resource =
        dns_resource_fixture(
          address: "foo.*.example.com",
          account: account,
          site: site
        )

      mid_star_mapped_resource =
        dns_resource_fixture(
          address: "foo.**.glob-example.com",
          account: account,
          site: site
        )

      mid_single_char_mapped_resource =
        dns_resource_fixture(
          address: "us-east?-d.glob-example.com",
          account: account,
          site: site
        )

      for resource <- [
            star_mapped_resource,
            question_mark_mapped_resource,
            mid_question_mark_mapped_resource,
            mid_star_mapped_resource,
            mid_single_char_mapped_resource
          ] do
        policy_fixture(
          account: account,
          group: group,
          resource: resource
        )
      end

      PortalAPI.Client.Socket
      |> socket("client:#{client.id}", %{
        client: with_session(client, subject, "1.1.55"),
        session_ref: make_ref(),
        subject: subject,
        client_version: "1.1.55"
      })
      |> subscribe_and_join(PortalAPI.Client.Channel, "client")

      assert_push "init", %{
        resources: resources
      }

      resource_addresses =
        resources
        |> Enum.reject(&(&1.type == :internet))
        |> Enum.map(& &1.address)

      assert "*.glob-example.com" in resource_addresses
      assert "?.question-example.com" in resource_addresses

      assert "foo.*.example.com" not in resource_addresses
      assert "foo.?.example.com" not in resource_addresses

      assert "foo.**.glob-example.com" not in resource_addresses
      assert "foo.*.glob-example.com" not in resource_addresses

      assert "us-east?-d.glob-example.com" not in resource_addresses
      assert "us-east*-d.glob-example.com" not in resource_addresses
    end

    test "subscribes for relays presence", %{client: client, subject: subject} do
      relay1 = connect_relay(%{lat: 37.0, lon: -120.0})
      relay2 = connect_relay(%{lat: 38.0, lon: -121.0})

      PortalAPI.Client.Socket
      |> socket("client:#{client.id}", %{
        client: with_session(client, subject, nil),
        session_ref: make_ref(),
        subject: subject,
        client_version: nil
      })
      |> subscribe_and_join(PortalAPI.Client.Channel, "client")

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

      assert relay1_id == relay1.id
      assert relay_view1.id == relay2.id
      assert relay_view2.id == relay2.id
    end

    test "relay credentials are stable across reconnects", %{client: client, subject: subject} do
      connect_relay(%{lat: 37.0, lon: -120.0})

      assigns = %{
        client: with_session(client, subject, nil),
        session_ref: make_ref(),
        subject: subject,
        client_version: nil
      }

      Process.flag(:trap_exit, true)

      {:ok, _reply, socket1} =
        PortalAPI.Client.Socket
        |> socket("client:#{client.id}", assigns)
        |> subscribe_and_join(PortalAPI.Client.Channel, "client")

      assert_push "init", %{relays: relays1}

      Process.exit(socket1.channel_pid, :shutdown)
      assert_receive {:EXIT, _, :shutdown}

      {:ok, _reply, socket2} =
        PortalAPI.Client.Socket
        |> socket("client:#{client.id}", assigns)
        |> subscribe_and_join(PortalAPI.Client.Channel, "client")

      assert_push "init", %{relays: relays2}

      Process.exit(socket2.channel_pid, :shutdown)
      assert_receive {:EXIT, _, :shutdown}

      assert relays1 == relays2
    end

    test "subscribes for account relays presence if there were no relays online", %{
      client: client,
      subject: subject
    } do
      join_channel(client, subject)
      # Consume the init message
      assert_push "init", %{relays: []}

      relay = connect_relay(%{lat: 37.0, lon: -120.0})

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

      other_relay = connect_relay(%{lat: 37.0, lon: -120.0})

      # Should receive relays_presence since client has < 2 relays
      assert_push "relays_presence",
                  %{
                    disconnected_ids: [],
                    connected: connected
                  }

      # Both relays should be in the connected list
      relay_ids = Enum.map(connected, & &1.id) |> Enum.uniq()
      assert relay.id in relay_ids
      assert other_relay.id in relay_ids
    end

    test "does not return the relay that is disconnected as online one", %{
      client: client,
      subject: subject
    } do
      relay1 = connect_relay(%{lat: 37.0, lon: -120.0})

      PortalAPI.Client.Socket
      |> socket("client:#{client.id}", %{
        client: with_session(client, subject, nil),
        session_ref: make_ref(),
        subject: subject,
        client_version: nil
      })
      |> subscribe_and_join(PortalAPI.Client.Channel, "client")

      assert_push "init", %{relays: [relay_view | _] = relays}
      relay_view_ids = Enum.map(relays, & &1.id) |> Enum.uniq() |> Enum.sort()
      assert relay_view_ids == [relay1.id]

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
                    connected: []
                  }

      assert relay1_id == relay1.id
    end
  end

  describe "join/3 with a gateway in a listed pool" do
    test "lists no gateway", %{account: account, client: client, group: group, subject: subject} do
      subject = put_user_agent(subject, "Mac OS/14 apple-client/1.5.16")

      pool_resource =
        device_pool_resource_fixture(
          account: account,
          devices: [gateway_fixture(account: account)]
        )

      policy_fixture(account: account, group: group, resource: pool_resource)

      join_channel(client, subject)
      assert_push "init", %{resources: resources}

      assert %{devices: []} = Enum.find(resources, &(&1.id == pool_resource.id))
    end
  end
end
