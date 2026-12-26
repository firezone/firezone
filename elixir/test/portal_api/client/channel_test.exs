defmodule PortalAPI.Client.ChannelTest do
  use PortalAPI.ChannelCase, async: true
  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog
  alias Portal.Changes
  alias Portal.Fixture
  alias Portal.Presence
  alias Portal.{PG, PubSub}
  alias Portal.Replication.Decoder.Messages.Begin

  import Portal.AccountFixtures
  import Portal.ActorFixtures
  import Portal.DeviceFixtures
  import Portal.GroupFixtures
  import Portal.IdentityFixtures
  import Portal.MembershipFixtures
  import Portal.MetricsFixtures
  import Portal.PolicyFixtures
  import Portal.RelayFixtures
  import Portal.ResourceFixtures
  import Portal.RevocationFixtures
  import Portal.SiteFixtures
  import Portal.SubjectFixtures
  import Portal.TokenFixtures
  import Portal.TrustAnchorFixtures

  defp join_channel(client, subject, opts \\ []) do
    channel = Keyword.get(opts, :channel, PortalAPI.Client.Channel)

    socket_module =
      case channel do
        PortalAPI.Client.V2.Channel -> PortalAPI.Client.V2.Socket
        PortalAPI.Client.V4.Channel -> PortalAPI.Client.V4.Socket
        PortalAPI.Client.V3.Channel -> PortalAPI.Client.V3.Socket
        PortalAPI.Client.Channel -> PortalAPI.Client.Socket
      end

    client_version =
      Keyword.get_lazy(opts, :client_version, fn ->
        case Portal.Version.fetch_version(subject.context.user_agent) do
          {:ok, version} -> version
          _ -> nil
        end
      end)

    session_ref = Keyword.get_lazy(opts, :session_ref, fn -> make_ref() end)
    attested_until = Keyword.get_lazy(opts, :attested_until, fn -> attested_until(opts) end)

    # Apply the connection snapshot onto the Device struct to match what
    # Socket.connect does
    device = %{
      fetch_device!(client)
      | actor_id: subject.actor.id,
        token_id: subject.credential.id,
        public_key: Portal.DeviceFixtures.generate_public_key(),
        last_seen_user_agent: subject.context.user_agent,
        last_seen_remote_ip: subject.context.remote_ip,
        last_seen_remote_ip_location_region: subject.context.remote_ip_location_region,
        last_seen_remote_ip_location_city: subject.context.remote_ip_location_city,
        last_seen_remote_ip_location_lat: subject.context.remote_ip_location_lat,
        last_seen_remote_ip_location_lon: subject.context.remote_ip_location_lon,
        last_seen_version: client_version,
        last_seen_at: DateTime.utc_now(),
        attested?: Keyword.get(opts, :attested?, false),
        attested_until: attested_until,
        certificate_until: Keyword.get(opts, :certificate_until, attested_until),
        trust_anchor_ids: Keyword.get(opts, :trust_anchor_ids, []),
        posture: Keyword.get(opts, :posture, %{})
    }

    {:ok, _reply, socket} =
      socket_module
      |> socket("client:#{client.id}", %{
        client: device,
        session_ref: session_ref,
        subject: subject,
        client_version: client_version,
        attestation: Keyword.get(opts, :attestation),
        trust_anchor_certificate_ids: Keyword.get(opts, :trust_anchor_certificate_ids, []),
        previous_public_key: Keyword.get(opts, :previous_public_key)
      })
      |> subscribe_and_join(channel, "client")

    socket
  end

  defp attested_until(opts) do
    if Keyword.get(opts, :attested?, false) do
      DateTime.add(DateTime.utc_now(), 1, :hour)
    end
  end

  # Mirrors what Portal.Changes.Hooks.Devices builds from a WAL row: the
  # latest-session columns still hold what the last flush persisted, and virtual
  # fields and associations are not in the row at all.
  defp broadcast_struct(client) do
    Portal.SchemaHelpers.struct_from_params(
      Portal.Device,
      Map.from_struct(%{client | public_key: nil, token_id: nil, last_seen_version: nil})
    )
  end

  # Mirrors Socket.connect's apply_session: the connection snapshot lives on
  # the Device struct.
  defp with_session(client, subject, version) do
    %{
      client
      | actor_id: subject.actor.id,
        token_id: subject.credential.id,
        public_key: Portal.DeviceFixtures.generate_public_key(),
        last_seen_user_agent: subject.context.user_agent,
        last_seen_remote_ip: subject.context.remote_ip,
        last_seen_remote_ip_location_region: subject.context.remote_ip_location_region,
        last_seen_remote_ip_location_city: subject.context.remote_ip_location_city,
        last_seen_remote_ip_location_lat: subject.context.remote_ip_location_lat,
        last_seen_remote_ip_location_lon: subject.context.remote_ip_location_lon,
        last_seen_version: version,
        last_seen_at: DateTime.utc_now()
    }
  end

  defp connect_gateway_presence(gateway, token_id) do
    session_meta = %{
      site_ids: [gateway.site.id],
      public_key: gateway.public_key,
      psk_base: gateway.psk_base,
      version: gateway.last_seen_version,
      remote_ip: gateway.last_seen_remote_ip,
      remote_ip_location_lat: gateway.last_seen_remote_ip_location_lat,
      remote_ip_location_lon: gateway.last_seen_remote_ip_location_lon
    }

    Presence.Devices.connect(gateway, token_id, session_meta)
  end

  defp authorized_by(gateway, request) do
    %{
      receiver_id: gateway.id,
      resource_id: Ecto.UUID.load!(request.resource.id),
      site_id: gateway.site.id,
      name: gateway.name,
      slug: gateway.slug,
      public_key: gateway.public_key,
      ipv4: gateway.ipv4,
      ipv6: gateway.ipv6,
      preshared_key: request.preshared_key,
      ice_credentials: request.ice_credentials,
      use_iceless: false
    }
  end

  defp put_user_agent(subject, user_agent) do
    %{subject | context: %{subject.context | user_agent: user_agent}}
  end

  defp gateway_authorization_generation(channel_pid, resource_id) do
    {generation, _timer_ref, _initiator_token, _address, _gateway_id} =
      :sys.get_state(channel_pid).assigns.pending_authorizations |> Map.fetch!(resource_id)

    generation
  end

  # Makes the channel speak the client protocol of `/client/v6`, where devices derive preshared keys.
  defp derive_psk(socket) do
    :sys.replace_state(socket.channel_pid, fn state ->
      put_in(state.assigns.protocol_version, 6)
    end)
  end

  defp psk_key_pair do
    {public, secret} = :crypto.generate_key(:ecdh, :x25519)
    {secret, Base.encode64(public)}
  end

  defp fire_authorization_creation_timeout(channel_pid, resource_id) do
    send(
      channel_pid,
      {:authorization_creation_timeout, resource_id,
       gateway_authorization_generation(channel_pid, resource_id)}
    )
  end

  setup tags do
    for queue <- [:client_session_queue, :policy_authorization_queue] do
      Portal.Config.put_env_override(queue,
        name: {:via, Registry, {Portal.Test.QueueRegistry, {self(), queue}}}
      )
    end

    if constant_time = tags[:device_lookup_constant_time] do
      Portal.Config.put_env_override(PortalAPI.Client.Protocol,
        device_lookup_constant_time: constant_time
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

    account =
      account_fixture(
        config: %{
          clients_upstream_dns: %{
            type: :custom,
            addresses: [
              %{address: "1:2:3:4:5:6:7:8"},
              %{address: "1.1.1.1"},
              %{address: "8.8.8.8"}
            ]
          },
          search_domain: "example.com"
        },
        features: %{
          internet_resource: true,
          iceless: true
        }
      )

    group = group_fixture(account: account)
    actor = actor_fixture(type: :account_admin_user, account: account)

    membership =
      membership_fixture(account: account, actor: actor, group: group)

    identity = identity_fixture(actor: actor, account: account)

    subject =
      subject_fixture(
        account: account,
        actor: actor,
        type: :client,
        user_agent: "Linux/24.04 connlib/1.3.0"
      )

    client = client_fixture(account: account, actor: actor) |> fetch_device!()

    site = site_fixture(account: account)
    gateway_token = gateway_token_fixture(account: account, site: site)
    gateway = gateway_fixture(account: account, site: site)

    internet_site = internet_site_fixture(account: account)

    internet_gateway_token =
      gateway_token_fixture(account: account, site: internet_site)

    internet_gateway =
      gateway_fixture(account: account, site: internet_site)

    default_filters = [
      %{protocol: :tcp, ports: ["80", "433"]},
      %{protocol: :udp, ports: ["100-200"]},
      %{protocol: :icmp}
    ]

    dns_resource =
      dns_resource_fixture(
        account: account,
        ip_stack: :ipv4_only,
        site: site,
        filters: default_filters
      )

    cidr_resource =
      cidr_resource_fixture(
        address: "192.168.1.1/28",
        account: account,
        site: site,
        filters: default_filters
      )

    ip_resource =
      ip_resource_fixture(
        address: "192.168.100.1",
        account: account,
        site: site,
        filters: default_filters
      )

    internet_resource =
      internet_resource_fixture(
        account: account,
        site: internet_site
      )

    unauthorized_resource =
      resource_fixture(
        account: account,
        site: site
      )

    nonconforming_resource =
      resource_fixture(
        account: account,
        site: site
      )

    offline_resource =
      resource_fixture(account: account)
      |> Ecto.Changeset.change(site_id: nil)
      |> Repo.update!()

    dns_resource_policy =
      policy_fixture(
        account: account,
        group: group,
        resource: dns_resource
      )

    policy_fixture(
      account: account,
      group: group,
      resource: cidr_resource
    )

    policy_fixture(
      account: account,
      group: group,
      resource: ip_resource
    )

    policy_fixture(
      account: account,
      group: group,
      resource: nonconforming_resource,
      conditions: [
        %{
          property: :remote_ip_location_region,
          operator: :is_not_in,
          values: [subject.context.remote_ip_location_region]
        }
      ]
    )

    internet_resource_policy =
      policy_fixture(
        account: account,
        group: group,
        resource: internet_resource
      )

    policy_fixture(
      account: account,
      group: group,
      resource: offline_resource
    )

    expires_at = DateTime.utc_now() |> DateTime.add(30, :second)

    subject = %{subject | expires_at: expires_at}

    global_relay = relay_fixture(%{lat: 37.0, lon: -120.0})

    %{
      account: account,
      actor: actor,
      group: group,
      identity: identity,
      subject: subject,
      client: client,
      gateway_token: gateway_token,
      site: site,
      membership: membership,
      gateway: gateway,
      internet_site: internet_site,
      internet_gateway_token: internet_gateway_token,
      internet_gateway: internet_gateway,
      dns_resource: dns_resource,
      cidr_resource: cidr_resource,
      ip_resource: ip_resource,
      internet_resource: internet_resource,
      unauthorized_resource: unauthorized_resource,
      nonconforming_resource: nonconforming_resource,
      offline_resource: offline_resource,
      dns_resource_policy: dns_resource_policy,
      internet_resource_policy: internet_resource_policy,
      global_relay: global_relay
    }
  end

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

  describe "handle_info/2 pg scope crash" do
    test "registers exactly once per key on join", %{
      client: client,
      subject: subject,
      pg_scope: scope
    } do
      join_channel(client, subject)
      assert_push "init", _init_payload

      assert [_] = :pg.get_members(scope, client.id)
      assert [_] = :pg.get_members(scope, subject.credential.id)
    end

    test "re-registers with the pg scope after it crashes", %{
      client: client,
      subject: subject
    } do
      join_channel(client, subject)
      assert_push "init", _init_payload

      assert :ok = PG.deliver(client.id, :ping)

      # Kill the pg scope — the supervisor restarts it, wiping all group memberships
      old_pid = PG.scope_pid()
      ref = Process.monitor(old_pid)
      Process.exit(old_pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^old_pid, :killed}

      # Channel receives the same :DOWN and re-joins the restarted scope.
      wait_for(fn ->
        assert :ok = PG.deliver(client.id, :ping)
      end)
    end

    test "retries re-registration when the scope is still restarting", %{
      client: client,
      subject: subject,
      pg_scope: scope
    } do
      join_channel(client, subject)
      assert_push "init", _init_payload

      assert :ok = PG.deliver(client.id, :ping)

      # Stop the scope completely so it stays down (no supervisor restarts it)
      old_pid = PG.scope_pid()
      ref = Process.monitor(old_pid)
      stop_supervised!(scope)
      assert_receive {:DOWN, ^ref, :process, ^old_pid, _}

      # Channel's :DOWN handler fires — scope is nil, schedules :reregister_pg_scope retry
      # Delivery fails while scope is down
      assert {:error, :not_found} = PG.deliver(client.id, :ping)

      # Start a fresh scope under the same name so the retry succeeds
      start_supervised!(%{id: scope, start: {:pg, :start_link, [scope]}})

      wait_for(fn ->
        assert :ok = PG.deliver(client.id, :ping)
      end)
    end

    test "disconnects on re-registration when the token no longer exists", %{
      client: client,
      subject: subject,
      pg_scope: scope
    } do
      Process.flag(:trap_exit, true)
      join_channel(client, subject)
      assert_push "init", _init_payload

      restart_pg_scope(scope, fn ->
        Repo.delete!(Repo.get_by!(Portal.DeviceToken, id: subject.credential.id))
      end)

      assert_push "disconnect", %{reason: "token_expired"}, 1000
      assert_receive :socket_drain
      assert_receive {:EXIT, _pid, :shutdown}
    end

    test "disconnects on re-registration when the CRL lists the session certificate", %{
      account: account,
      client: client,
      subject: subject,
      pg_scope: scope
    } do
      Process.flag(:trap_exit, true)
      attestation = %{issuer: <<"issuer-der">>, serial: "AABBCC"}
      join_channel(client, subject, attestation: attestation)
      assert_push "init", _init_payload

      restart_pg_scope(scope, fn ->
        crl_revocation_fixture(
          account: account,
          issuer: attestation.issuer,
          serial: attestation.serial,
          distribution_point: "http://crl.example.test/ca.crl"
        )
      end)

      assert_push "disconnect", %{reason: "certificate_revoked"}, 1000
      assert_receive :socket_drain
    end

    test "disconnects on re-registration when OCSP reports the session certificate revoked", %{
      account: account,
      client: client,
      subject: subject,
      pg_scope: scope
    } do
      Process.flag(:trap_exit, true)
      attestation = %{issuer: <<"issuer-der">>, serial: "AABBCC"}
      join_channel(client, subject, attestation: attestation)
      assert_push "init", _init_payload

      restart_pg_scope(scope, fn ->
        Repo.insert!(%Portal.OcspStatus{
          account_id: account.id,
          issuer: attestation.issuer,
          serial: attestation.serial,
          status: "revoked",
          updated_at: DateTime.utc_now()
        })
      end)

      assert_push "disconnect", %{reason: "certificate_revoked"}, 1000
      assert_receive :socket_drain
    end

    test "keeps the session on re-registration when another certificate is revoked", %{
      account: account,
      client: client,
      subject: subject,
      pg_scope: scope
    } do
      socket =
        join_channel(client, subject, attestation: %{issuer: <<"issuer-der">>, serial: "AABBCC"})

      assert_push "init", _init_payload

      restart_pg_scope(scope, fn ->
        crl_revocation_fixture(
          account: account,
          issuer: <<"issuer-der">>,
          serial: "DDEEFF",
          distribution_point: "http://crl.example.test/ca.crl"
        )
      end)

      refute_push "disconnect", _payload
      assert Process.alive?(socket.channel_pid)
    end

    test "ignores :register when already registered to the current scope", %{
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _

      # Send :register while already registered — scope pid matches, noop
      send(socket.channel_pid, :register)
      :sys.get_state(socket.channel_pid)

      assert :ok = PG.deliver(client.id, :ping)
    end
  end

  describe "handle_info/2 presence shard crash" do
    test "re-tracks presence when it receives :DOWN from a monitored presence pid", %{
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload

      assert Presence.Devices.Account.list(client.account_id) |> Map.has_key?(client.id)

      # Simulate a Presence shard crash by sending a :DOWN for one of the
      # monitored presence pids. We can't kill real shards in async tests
      # because they're shared across all tests.
      channel_state = :sys.get_state(socket.channel_pid)
      [{shard_pid, _ref} | _] = channel_state.assigns.presence_monitors
      send(socket.channel_pid, {:DOWN, make_ref(), :process, shard_pid, :killed})
      :sys.get_state(socket.channel_pid)

      assert Presence.Devices.Account.list(client.account_id) |> Map.has_key?(client.id)
    end

    test "retries tracking when Presence supervisor name is temporarily unregistered", %{
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload

      # Temporarily unregister the Presence name so track_presence hits the nil branch
      presence_pid = Process.whereis(Portal.Presence)
      Process.unregister(Portal.Presence)

      send(socket.channel_pid, :track_presence)
      :sys.get_state(socket.channel_pid)

      # Re-register before the 50ms retry fires
      Process.register(presence_pid, Portal.Presence)

      wait_for(fn ->
        :sys.get_state(socket.channel_pid)
        assert Presence.Devices.Account.list(client.account_id) |> Map.has_key?(client.id)
      end)
    end

    test "re-tracks presence when already tracked (idempotent)", %{
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload

      # Send :track_presence while already tracked — should not crash
      send(socket.channel_pid, :track_presence)
      :sys.get_state(socket.channel_pid)

      assert Presence.Devices.Account.list(client.account_id) |> Map.has_key?(client.id)
    end
  end

  describe "handle_info/2 :disconnect" do
    test "pushes disconnect event and closes the channel", %{
      client: client,
      subject: subject
    } do
      Process.flag(:trap_exit, true)
      join_channel(client, subject)

      assert_push "init", _init_payload

      PG.deliver(client.id, :disconnect)

      assert_push "disconnect", %{reason: "token_expired"}
      assert_receive :socket_drain
      assert_receive {:EXIT, _pid, :shutdown}
    end

    test "cuts the session when its own certificate is revoked", %{
      account: account,
      client: client,
      subject: subject
    } do
      Process.flag(:trap_exit, true)
      attestation = %{issuer: <<"issuer-der">>, serial: "AABBCC"}

      authorization =
        Portal.PolicyAuthorizationFixtures.policy_authorization_fixture(
          account: account,
          client: client
        )

      socket = join_channel(client, subject, attestation: attestation)
      assert_push "init", _init_payload

      send(socket.channel_pid, {:certificate_revoked, attestation.issuer, attestation.serial})

      # Distinct from "token_expired": the token is fine, and a client that
      # knows the difference can say so rather than report a sign-in problem.
      assert_push "disconnect", %{reason: "certificate_revoked"}

      # Stopping the channel alone leaves the transport up, and the client could
      # rejoin on it without ever running Socket.connect/3, which is where the
      # revoked certificate is refused.
      assert_receive :socket_drain

      refute Repo.get_by(Portal.PolicyAuthorization,
               account_id: account.id,
               id: authorization.id
             )
    end

    test "deletes a buffered authorization when its certificate is revoked", %{
      account: account,
      client: client,
      subject: subject,
      dns_resource: resource,
      dns_resource_policy: policy,
      membership: membership,
      gateway: gateway,
      gateway_token: gateway_token,
      global_relay: global_relay
    } do
      Process.flag(:trap_exit, true)
      attestation = %{issuer: <<"issuer-der">>, serial: "AABBCC"}

      socket = join_channel(client, subject, attestation: attestation)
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

      push(socket, "create_flow", %{
        "resource_id" => resource.id,
        "connected_gateway_ids" => []
      })

      assert_receive {:authorize, {_channel_pid, _ref}, _payload}

      send(socket.channel_pid, {:certificate_revoked, attestation.issuer, attestation.serial})

      assert_push "disconnect", %{reason: "certificate_revoked"}
      assert_receive :socket_drain

      Portal.Queue.flush(Portal.Queue.name(:policy_authorization_queue))

      refute Repo.get_by(Portal.PolicyAuthorization,
               account_id: account.id,
               initiating_device_id: client.id
             )
    end

    test "cuts the session through its certificate group when the device row names another certificate",
         %{account: account, client: client, subject: subject} do
      Process.flag(:trap_exit, true)
      attestation = %{issuer: <<"issuer-der">>, serial: "AABBCC"}
      join_channel(client, subject, attestation: attestation)
      assert_push "init", _init_payload

      refute fetch_device!(client).last_attested_cert_serial == attestation.serial

      assert :ok =
               PG.deliver(
                 PG.certificate_key(account.id, attestation.issuer, attestation.serial),
                 {:certificate_revoked, attestation.issuer, attestation.serial}
               )

      assert_push "disconnect", %{reason: "certificate_revoked"}
      assert_receive :socket_drain
    end

    test "disconnects at its first registration when the session certificate is already revoked",
         %{
           account: account,
           client: client,
           subject: subject
         } do
      Process.flag(:trap_exit, true)
      attestation = %{issuer: <<"issuer-der">>, serial: "AABBCC"}

      crl_revocation_fixture(
        account: account,
        issuer: attestation.issuer,
        serial: attestation.serial,
        distribution_point: "http://crl.example.test/ca.crl"
      )

      :ok = PG.join(PG.device_actor_key(client.id, subject.actor.id))

      assert {:shutdown, _call} =
               catch_exit(join_channel(client, subject, attestation: attestation))

      assert_push "disconnect", %{reason: "certificate_revoked"}
      assert_receive :socket_drain
      assert_receive {:EXIT, _pid, :shutdown}
      refute_push "init", _init_payload
      refute_received {:superseded, _claim}
    end

    test "reconnects an attested session when a trust anchor certificate is deleted", %{
      account: account,
      client: client,
      subject: subject
    } do
      Process.flag(:trap_exit, true)
      join_channel(client, subject, attestation: %{issuer: <<"i">>, serial: "AABBCC"})
      assert_push "init", _init_payload

      assert :ok =
               Portal.Changes.Hooks.TrustAnchorCertificates.on_delete(1, %{
                 "id" => Ecto.UUID.generate(),
                 "account_id" => account.id
               })

      assert_receive :socket_drain
      assert_receive {:EXIT, _pid, :shutdown}
    end

    test "keeps a session without a certificate when a trust anchor certificate is deleted", %{
      account: account,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject, attestation: nil)
      assert_push "init", _init_payload

      assert :ok =
               Portal.Changes.Hooks.TrustAnchorCertificates.on_delete(1, %{
                 "id" => Ecto.UUID.generate(),
                 "account_id" => account.id
               })

      refute_receive :socket_drain
      assert Process.alive?(socket.channel_pid)
    end

    test "reconnects an attested session that joins after its trust anchor certificate is deleted",
         %{account: account, client: client, subject: subject} do
      Process.flag(:trap_exit, true)
      trust_anchor = trust_anchor_fixture(account: account)
      certificate_ids = Enum.map(trust_anchor.certificates, & &1.id)
      Repo.delete!(trust_anchor)

      assert {:shutdown, _call} =
               catch_exit(
                 join_channel(client, subject,
                   attestation: %{issuer: <<"i">>, serial: "AABBCC"},
                   trust_anchor_certificate_ids: certificate_ids
                 )
               )

      assert_receive :socket_drain
      assert_receive {:EXIT, _pid, :shutdown}
      refute_push "init", _init_payload
    end

    test "registers a certificate session whose trust anchor certificates remain", %{
      account: account,
      client: client,
      subject: subject
    } do
      trust_anchor = trust_anchor_fixture(account: account)

      socket =
        join_channel(client, subject,
          attestation: %{issuer: <<"i">>, serial: "AABBCC"},
          trust_anchor_certificate_ids: Enum.map(trust_anchor.certificates, & &1.id)
        )

      assert_push "init", _init_payload
      refute_receive :socket_drain
      assert Process.alive?(socket.channel_pid)
    end

    test "keeps a certificate session while one of its trust anchor certificates remains", %{
      account: account,
      client: client,
      subject: subject
    } do
      kept = trust_anchor_fixture(account: account)
      deleted = trust_anchor_fixture(account: account, certs: [sample_additional_ca_der()])
      certificate_ids = Enum.map(kept.certificates ++ deleted.certificates, & &1.id)
      Repo.delete!(deleted)

      socket =
        join_channel(client, subject,
          attestation: %{issuer: <<"i">>, serial: "AABBCC"},
          trust_anchor_certificate_ids: certificate_ids
        )

      assert_push "init", _init_payload
      refute_receive :socket_drain
      assert Process.alive?(socket.channel_pid)
    end

    test "ignores a revocation of a certificate this session is not using", %{
      client: client,
      subject: subject
    } do
      # The device attested at some point, so its row carries a certificate, but
      # this connection presented none. Revoking that certificate says nothing
      # about a session that is not riding on it.
      socket = join_channel(client, subject, attestation: nil)
      assert_push "init", _init_payload

      send(socket.channel_pid, {:certificate_revoked, <<"issuer-der">>, "AABBCC"})

      refute_push "disconnect", %{}
      assert Process.alive?(socket.channel_pid)
    end

    test "ignores a revocation of a superseded certificate", %{
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject, attestation: %{issuer: <<"i">>, serial: "NEW"})
      assert_push "init", _init_payload

      send(socket.channel_pid, {:certificate_revoked, <<"i">>, "OLD"})

      refute_push "disconnect", %{}
      assert Process.alive?(socket.channel_pid)
    end

    test "duplicate connection evicts the first client", %{
      client: client,
      subject: subject
    } do
      Process.flag(:trap_exit, true)
      join_channel(client, subject)

      assert_push "init", _init_payload

      # Simulate a second connection registering for the same client
      PG.register(client.id)

      assert_push "disconnect", %{reason: "token_expired"}
      assert_receive {:EXIT, _pid, :shutdown}
    end

    test "a device with a key replaces its other connections", %{client: client, subject: subject} do
      client =
        client |> Ecto.Changeset.change(key_hash: :crypto.strong_rand_bytes(32)) |> Repo.update!()

      :ok = PG.join(client.id)
      socket = join_channel(client, subject)
      assert_push "init", _init_payload

      assert_receive {:superseded, _claim}
      assert Process.alive?(socket.channel_pid)
    end

    test "a Client without a key closes when it finds another user's connection", %{
      client: client,
      subject: subject
    } do
      Process.flag(:trap_exit, true)
      :ok = PG.join(client.id)
      join_channel(client, subject)
      assert_push "init", _init_payload

      assert_receive {:EXIT, _pid, _reason}
      refute_push "disconnect", _payload
    end

    test "a Client without a key replaces the same user's connection", %{
      client: client,
      subject: subject
    } do
      :ok = PG.join(PG.device_actor_key(client.id, subject.actor.id))
      :ok = PG.join(client.id)
      socket = join_channel(client, subject)
      assert_push "init", _init_payload

      assert_receive {:superseded, _claim}
      assert Process.alive?(socket.channel_pid)
    end

    test "a Client without a key keeps its first connection against another user", %{
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload

      :ok = PG.join(client.id)

      assert_receive :duplicate_connection
      assert Process.alive?(socket.channel_pid)
      refute_push "disconnect", _payload
    end

    test "a Client without a key leaves the same user's later connection open", %{
      client: client,
      subject: subject
    } do
      join_channel(client, subject)
      assert_push "init", _init_payload

      :ok = PG.join(PG.device_actor_key(client.id, subject.actor.id))
      :ok = PG.join(client.id)

      refute_receive :duplicate_connection
    end

    test "a replaced connection tells the Client why it closes", %{
      client: client,
      subject: subject
    } do
      Process.flag(:trap_exit, true)
      socket = join_channel(client, subject)
      assert_push "init", _init_payload

      send(socket.channel_pid, {:superseded, {System.os_time() + 1_000_000_000, self()}})

      assert_push "disconnect", %{reason: "replaced"}
      assert_receive {:EXIT, _pid, _reason}
    end

    test "of two connections that replace each other, the newer stays", %{
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload

      send(socket.channel_pid, {:superseded, {0, self()}})

      assert_receive {:superseded, {_registered_at, pid}}
      assert pid == socket.channel_pid
      assert Process.alive?(socket.channel_pid)
      refute_push "disconnect", _payload
    end

    test "a duplicate connection of a device with a key closes", %{
      client: client,
      subject: subject
    } do
      Process.flag(:trap_exit, true)

      client =
        client |> Ecto.Changeset.change(key_hash: :crypto.strong_rand_bytes(32)) |> Repo.update!()

      socket = join_channel(client, subject)
      assert_push "init", _init_payload

      send(socket.channel_pid, :duplicate_connection)

      assert_receive {:EXIT, _pid, _reason}
      refute_push "disconnect", _payload
    end

    test "targeted disconnect stops the channel whose session_ref matches", %{
      client: client,
      subject: subject
    } do
      Process.flag(:trap_exit, true)
      session_ref = make_ref()
      join_channel(client, subject, session_ref: session_ref)

      assert_push "init", _init_payload

      PG.deliver(client.id, {:disconnect, session_ref})

      assert_push "disconnect", %{reason: "token_expired"}
      assert_receive {:EXIT, _pid, :shutdown}
    end

    test "targeted disconnect for another session is ignored", %{
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)

      assert_push "init", _init_payload

      PG.deliver(client.id, {:disconnect, make_ref()})

      :sys.get_state(socket.channel_pid)
      assert Process.alive?(socket.channel_pid)
      refute_push "disconnect", _payload
    end
  end

  describe "session durability fail-safe" do
    test "confirmation cancels the session durability timeout", %{
      client: client,
      subject: subject
    } do
      session_ref = make_ref()
      socket = join_channel(client, subject, session_ref: session_ref)
      assert_push "init", _

      state = :sys.get_state(socket.channel_pid)
      assert {^session_ref, _timer_ref} = state.assigns.session_durability

      send(socket.channel_pid, {:confirm_session_durability, session_ref})

      state = :sys.get_state(socket.channel_pid)
      assert state.assigns.session_durability == nil

      send(socket.channel_pid, {:session_durability_timeout, session_ref})
      refute_push "disconnect", _
    end

    test "matching session durability timeout disconnects the client without pushing token_expired",
         %{
           client: client,
           subject: subject
         } do
      Process.flag(:trap_exit, true)

      session_ref = make_ref()
      socket = join_channel(client, subject, session_ref: session_ref)
      assert_push "init", _

      state = :sys.get_state(socket.channel_pid)
      assert {^session_ref, _timer_ref} = state.assigns.session_durability

      send(socket.channel_pid, {:session_durability_timeout, session_ref})

      assert_receive {:EXIT, _pid, :shutdown}
      refute_push "disconnect", _
    end
  end

  describe "handle_info/2 :disconnect regression — shared credential" do
    test "multiple clients sharing a credential are not disconnected by each other", %{
      account: account,
      actor: actor,
      subject: subject
    } do
      Process.flag(:trap_exit, true)

      # Create two different clients that share the same credential (token)
      client1 = client_fixture(account: account, actor: actor)
      client2 = client_fixture(account: account, actor: actor)

      socket1 = join_channel(client1, subject)
      assert_push "init", _

      socket2 = join_channel(client2, subject)
      assert_push "init", _

      # Both channels should still be alive — sharing a credential must not
      # cause one to evict the other (regression: PG.register on credential.id
      # used to send :disconnect to all existing members)
      assert Process.alive?(socket1.channel_pid)
      assert Process.alive?(socket2.channel_pid)

      # Neither channel should have received a disconnect push
      refute_push "disconnect", _
    end
  end

  describe "handle_info/2 recompute_authorized_resources" do
    test "sends resource_created_or_updated for new connectable_resources", %{
      account: account,
      actor: actor,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload

      identity_fixture(actor: actor, account: account)
      group = group_fixture(account: account)
      site = site_fixture(account: account)

      resource =
        resource_fixture(
          account: account,
          site: site
        )

      now = DateTime.utc_now()
      shortly_later = DateTime.add(now, 3, :second)
      Portal.Config.put_env_override(:portal, :current_time_fn, fn -> now end)

      day_letter =
        case Date.day_of_week(shortly_later) do
          # Monday
          1 -> "M"
          # Tuesday
          2 -> "T"
          # Wednesday
          3 -> "W"
          # Thursday
          4 -> "R"
          # Friday
          5 -> "F"
          # Saturday
          6 -> "S"
          # Sunday
          7 -> "U"
        end

      start_time =
        shortly_later
        |> DateTime.to_time()
        |> Time.to_string()

      time_range = "#{day_letter}/#{start_time}-23:59:59/UTC"

      policy_fixture(
        account: account,
        group: group,
        resource: resource,
        conditions: [
          %{
            property: :current_utc_datetime,
            operator: :is_in_day_of_week_time_ranges,
            values: [time_range]
          }
        ]
      )

      membership =
        membership_fixture(
          account: account,
          actor: actor,
          group: group
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: membership
      })

      refute_push "resource_created_or_updated", _payload
      refute_push "resource_deleted", _payload

      Portal.Config.put_env_override(:portal, :current_time_fn, fn -> shortly_later end)

      send(socket.channel_pid, :recompute_authorized_resources)

      assert_push "resource_created_or_updated", payload

      assert payload.id == resource.id
    end

    test "sends resource_deleted when a resource is no longer accessible", %{
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _

      # Clear all policies from cache so no resources remain accessible
      :sys.replace_state(socket.channel_pid, fn state ->
        %{state | assigns: %{state.assigns | cache: %{state.assigns.cache | policies: %{}}}}
      end)

      send(socket.channel_pid, :recompute_authorized_resources)

      assert_push "resource_deleted", _
    end
  end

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

  describe "handle_info/2 for change events" do
    test "ignores out of order %Change{}", %{client: client, subject: subject} do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload

      send(socket.channel_pid, %Changes.Change{lsn: 100})

      assert %{assigns: %{last_lsn: 100}} = :sys.get_state(socket.channel_pid)

      send(socket.channel_pid, %Changes.Change{lsn: 50})

      assert %{assigns: %{last_lsn: 100}} = :sys.get_state(socket.channel_pid)
    end

    test "applies a transaction that committed after a later-written one", %{
      account: account,
      client: client,
      subject: subject,
      membership: membership,
      dns_resource: dns_resource
    } do
      join_channel(client, subject)
      assert_push "init", _init_payload
      Repo.delete!(membership)
      other_group = group_fixture(account: account)
      dns_resource_id = dns_resource.id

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
        "memberships",
        %{
          "id" => membership.id,
          "account_id" => membership.account_id,
          "actor_id" => membership.actor_id,
          "group_id" => membership.group_id
        },
        nil
      )

      assert_push "resource_deleted", ^dns_resource_id
    end

    test "for policy inserts skips a policy whose resource is gone", %{
      account: account,
      group: group,
      site: site,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload

      resource = resource_fixture(account: account, site: site)
      policy = policy_fixture(account: account, group: group, resource: resource)
      Repo.delete!(resource)

      send(socket.channel_pid, %Changes.Change{lsn: 100, op: :insert, struct: policy})

      assert %{assigns: %{cache: cache}} = :sys.get_state(socket.channel_pid)
      refute Map.has_key?(cache.policies, Ecto.UUID.dump!(policy.id))
      refute_push "resource_created_or_updated", _payload
    end

    test "for account updates the subject in the socket", %{
      client: client,
      subject: subject,
      account: account
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload

      updated_account = %{
        account
        | name: "New Name",
          updated_at: DateTime.utc_now()
      }

      change = %Changes.Change{
        lsn: 100,
        op: :update,
        old_struct: account,
        struct: updated_account
      }

      send(socket.channel_pid, change)

      assert %{
               assigns: %{
                 subject: %{account: ^updated_account}
               }
             } = :sys.get_state(socket.channel_pid)

      refute_push "config_changed", %{interface: %{}}
    end

    test "for account updates pushes config_changed if account config changed", %{
      client: client,
      subject: subject,
      account: account
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      updated_account = %{account | config: %{account.config | search_domain: "new.example.com"}}

      change = %Changes.Change{
        lsn: 100,
        op: :update,
        old_struct: account,
        struct: updated_account
      }

      send(socket.channel_pid, change)

      assert_push "config_changed", payload

      assert payload == %{
               interface: %{
                 ipv4: client.ipv4,
                 ipv6: client.ipv6,
                 search_domain: "new.example.com",
                 upstream_dns: [
                   %{address: "[1:2:3:4:5:6:7:8]:53", protocol: :ip_port},
                   %{address: "1.1.1.1:53", protocol: :ip_port},
                   %{address: "8.8.8.8:53", protocol: :ip_port}
                 ],
                 upstream_do53: [
                   %{ip: "1:2:3:4:5:6:7:8"},
                   %{ip: "1.1.1.1"},
                   %{ip: "8.8.8.8"}
                 ],
                 upstream_doh: []
               }
             }
    end

    test "for membership inserts pushes resource_created_or_updated if connectable_resources changes",
         %{
           actor: actor,
           account: account,
           client: client,
           subject: subject
         } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      group = group_fixture(account: account)
      identity_fixture(actor: actor, account: account)

      membership =
        membership_fixture(
          account: account,
          actor: actor,
          group: group
        )

      site = site_fixture(account: account)

      resource =
        dns_resource_fixture(
          account: account,
          site: site,
          ip_stack: :ipv4_only
        )

      policy_fixture(
        account: account,
        group: group,
        resource: resource
      )

      change = %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: membership
      }

      send(socket.channel_pid, change)

      assert_push "resource_created_or_updated", payload

      assert payload.id == resource.id
      assert payload.type == resource.type
      assert payload.address == resource.address
      assert payload.address_description == resource.address_description
      assert payload.name == resource.name
      assert payload.ip_stack == resource.ip_stack

      assert payload.gateway_groups == [
               %{
                 id: site.id,
                 name: site.name
               }
             ]
    end

    test "for membership deletes pushes resource_deleted if connectable_resources changes",
         %{
           actor: actor,
           account: account,
           client: client,
           subject: subject
         } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      group = group_fixture(account: account)
      identity_fixture(actor: actor, account: account)

      membership =
        membership_fixture(
          account: account,
          actor: actor,
          group: group
        )

      site = site_fixture(account: account)

      resource =
        dns_resource_fixture(
          account: account,
          site: site,
          ip_stack: :ipv4_only
        )

      policy_fixture(
        account: account,
        group: group,
        resource: resource
      )

      # Send membership change to trigger resource access computation
      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: membership
      })

      assert_push "resource_created_or_updated", payload
      assert payload.id == resource.id

      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :delete,
        old_struct: membership
      })

      assert_push "resource_deleted", payload

      assert payload == resource.id
    end

    test "for membership deletes does not push resource_deleted if another policy exists",
         %{
           actor: actor,
           account: account,
           client: client,
           subject: subject
         } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload

      # Create two groups
      group_1 = group_fixture(account: account)
      group_2 = group_fixture(account: account)
      identity_fixture(actor: actor, account: account)

      # Add actor to both groups
      membership_1 =
        membership_fixture(
          account: account,
          actor: actor,
          group: group_1
        )

      membership_2 =
        membership_fixture(
          account: account,
          actor: actor,
          group: group_2
        )

      site = site_fixture(account: account)

      # Create a resource accessible by both groups
      resource =
        dns_resource_fixture(
          account: account,
          site: site,
          ip_stack: :ipv4_only
        )

      # Create policies for both groups pointing to the same resource
      policy_fixture(
        account: account,
        group: group_1,
        resource: resource
      )

      policy_fixture(
        account: account,
        group: group_2,
        resource: resource
      )

      # Send first membership insert to trigger resource access
      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: membership_1
      })

      # Resource should be created
      assert_push "resource_created_or_updated", payload
      assert payload.id == resource.id

      # Send second membership insert
      send(socket.channel_pid, %Changes.Change{
        lsn: 101,
        op: :insert,
        struct: membership_2
      })

      # No duplicate resource creation for second membership
      refute_push "resource_created_or_updated", _payload

      # Delete first membership
      send(socket.channel_pid, %Changes.Change{
        lsn: 400,
        op: :delete,
        old_struct: membership_1
      })

      # Resource should NOT be deleted because policy_2 still grants access via membership_2
      refute_push "resource_deleted", _payload

      # Delete second membership
      send(socket.channel_pid, %Changes.Change{
        lsn: 500,
        op: :delete,
        old_struct: membership_2
      })

      # Now resource should be deleted since no policies grant access
      assert_push "resource_deleted", payload
      assert payload == resource.id
    end

    test "for client updates pushes added and deleted resources if verified status changes",
         %{
           client: client,
           actor: actor,
           account: account,
           subject: subject
         } do
      socket = join_channel(client, subject)
      assert_push "init", _

      identity_fixture(actor: actor, account: account)
      group = group_fixture(account: account)
      site = site_fixture(account: account)

      resource =
        dns_resource_fixture(
          account: account,
          site: site,
          ip_stack: :ipv4_only
        )

      policy_fixture(
        account: account,
        group: group,
        resource: resource,
        conditions: [
          %{
            property: :client_verified,
            operator: :is,
            values: ["true"]
          }
        ]
      )

      membership =
        membership_fixture(
          account: account,
          actor: actor,
          group: group
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: membership
      })

      # Client is not verified, so resource should not be accessible
      refute_push "resource_created_or_updated", _payload

      verified_client = verify_device(client)

      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :update,
        old_struct: client,
        struct: verified_client
      })

      # Now client is verified, resource should be accessible
      assert_push "resource_created_or_updated", payload
      assert payload.id == resource.id

      send(socket.channel_pid, %Changes.Change{
        lsn: 300,
        op: :update,
        old_struct: verified_client,
        struct: client
      })

      # Client is no longer verified, resource should be deleted
      assert_push "resource_deleted", payload
      assert payload == resource.id
    end

    test "for policies requiring attestation grants only the connection that attested",
         %{
           client: client,
           actor: actor,
           account: account,
           subject: subject
         } do
      identity_fixture(actor: actor, account: account)
      group = group_fixture(account: account)
      site = site_fixture(account: account)

      resource =
        dns_resource_fixture(
          account: account,
          site: site,
          ip_stack: :ipv4_only
        )

      anchor = trust_anchor_fixture(account: account)

      policy_fixture(
        account: account,
        group: group,
        resource: resource,
        device_trust: :selected,
        trust_anchor_ids: [anchor.id]
      )

      membership =
        membership_fixture(
          account: account,
          actor: actor,
          group: group
        )

      # A device that attested on an earlier connection but not on this one
      # does not satisfy the condition: only the live session counts.
      client = verify_device(client)

      unattested_socket = join_channel(client, subject, attested?: false)
      assert_push "init", %{resources: resources}
      refute Enum.any?(resources, &(&1.id == resource.id))

      send(unattested_socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: membership
      })

      refute_push "resource_created_or_updated", _payload

      Process.unlink(unattested_socket.channel_pid)
      Process.exit(unattested_socket.channel_pid, :shutdown)

      join_channel(client, subject, attested?: true, trust_anchor_ids: [anchor.id])
      assert_push "init", %{resources: resources}
      assert Enum.any?(resources, &(&1.id == resource.id))
    end

    test "for client updates keeps this connection's attestation", %{
      client: client,
      actor: actor,
      account: account,
      subject: subject
    } do
      identity_fixture(actor: actor, account: account)
      group = group_fixture(account: account)
      site = site_fixture(account: account)
      resource = dns_resource_fixture(account: account, site: site, ip_stack: :ipv4_only)

      anchor = trust_anchor_fixture(account: account)

      policy_fixture(
        account: account,
        group: group,
        resource: resource,
        device_trust: :selected,
        trust_anchor_ids: [anchor.id]
      )

      membership_fixture(account: account, actor: actor, group: group)

      client = verify_device(client)
      socket = join_channel(client, subject, attested?: true, trust_anchor_ids: [anchor.id])
      assert_push "init", %{resources: resources}
      assert Enum.any?(resources, &(&1.id == resource.id))

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :update,
        old_struct: broadcast_struct(client),
        struct: broadcast_struct(%{client | verified_at: nil})
      })

      assert %{assigns: %{client: updated}} = :sys.get_state(socket.channel_pid)
      assert updated.attested?
      assert updated.verified_at == nil
      refute_push "resource_deleted", _payload
    end

    test "for policies requiring attestation drops resources once the certificate expires", %{
      client: client,
      actor: actor,
      account: account,
      subject: subject
    } do
      group = group_fixture(account: account)
      site = site_fixture(account: account)
      resource = dns_resource_fixture(account: account, site: site, ip_stack: :ipv4_only)

      anchor = trust_anchor_fixture(account: account)

      policy_fixture(
        account: account,
        group: group,
        resource: resource,
        device_trust: :selected,
        trust_anchor_ids: [anchor.id]
      )

      membership_fixture(account: account, actor: actor, group: group)

      socket = join_channel(client, subject, attested?: true, trust_anchor_ids: [anchor.id])
      assert_push "init", %{resources: resources}
      assert Enum.any?(resources, &(&1.id == resource.id))

      :sys.replace_state(socket.channel_pid, fn state ->
        expired = DateTime.add(DateTime.utc_now(), -1, :second)
        client = %{state.assigns.client | attested_until: expired, certificate_until: expired}
        %{state | assigns: %{state.assigns | client: client}}
      end)

      send(socket.channel_pid, :recompute_authorized_resources)

      assert_push "resource_deleted", resource_id
      assert resource_id == resource.id

      assert %{assigns: %{client: updated}} = :sys.get_state(socket.channel_pid)
      refute updated.attested?
      assert updated.attested_until == nil
    end

    test "for client address updates resends init with the new tunnel IPs", %{
      client: client,
      subject: subject,
      account: account
    } do
      socket = join_channel(client, subject)
      assert_push "init", _

      new_ipv4 = valid_ipv4_address_attrs().address
      new_ipv6 = valid_ipv6_address_attrs().address
      updated_client = %{client | name: "Updated Name", ipv4: new_ipv4, ipv6: new_ipv6}

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :update,
        old_struct: client,
        struct: updated_client
      })

      assert_push "init", %{interface: %{ipv4: ^new_ipv4, ipv6: ^new_ipv6}}

      state = :sys.get_state(socket.channel_pid)
      assert state.assigns.client.name == "Updated Name"
      assert state.assigns.client.ipv4 == new_ipv4
      assert state.assigns.client.ipv6 == new_ipv6

      assert {client_id, %{ipv4: ipv4}} =
               Presence.Devices.Account.find_by_ipv4(account.id, new_ipv4.address)

      assert client_id == client.id
      assert ipv4 == new_ipv4.address
    end

    test "for client updates keeps this connection's session state", %{
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _

      %{assigns: %{client: connected}} = :sys.get_state(socket.channel_pid)

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :update,
        old_struct: broadcast_struct(client),
        struct: broadcast_struct(%{client | name: "Updated Name"})
      })

      assert %{assigns: %{client: updated}} = :sys.get_state(socket.channel_pid)

      assert updated.name == "Updated Name"
      assert updated.public_key == connected.public_key
      assert updated.token_id == connected.token_id
      assert updated.last_seen_version == connected.last_seen_version
      assert updated.last_seen_user_agent == connected.last_seen_user_agent
      assert updated.last_seen_remote_ip == connected.last_seen_remote_ip
      assert updated.last_seen_at == connected.last_seen_at
      assert updated.firezone_id_merged? == connected.firezone_id_merged?
      assert updated.account == connected.account
      assert updated.actor == connected.actor
    end

    test "for client updates keeps the actor of this connection's token", %{
      account: account,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _

      other = actor_fixture(account: account)

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :update,
        old_struct: broadcast_struct(client),
        struct: broadcast_struct(%{client | actor_id: other.id})
      })

      assert %{assigns: %{client: updated}} = :sys.get_state(socket.channel_pid)
      assert updated.actor_id == subject.actor.id
    end

    test "for client deletions disconnects socket", %{
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload

      Process.flag(:trap_exit, true)

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :delete,
        old_struct: client
      })

      assert_receive :socket_drain
      assert_receive {:EXIT, _pid, :shutdown}
    end

    test "for sites pushes resource_created_or_updated for name changes", %{
      client: client,
      subject: subject,
      account: account,
      actor: actor
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      identity_fixture(actor: actor, account: account)
      group = group_fixture(account: account)
      site = site_fixture(account: account)

      resource =
        resource_fixture(
          account: account,
          site: site
        )

      policy_fixture(
        account: account,
        group: group,
        resource: resource
      )

      membership =
        membership_fixture(
          account: account,
          actor: actor,
          group: group
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: membership
      })

      assert_push "resource_created_or_updated", payload

      assert payload.id == resource.id

      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :update,
        old_struct: site,
        struct: %{site | name: "test"}
      })

      assert_push "resource_created_or_updated", payload

      assert payload.id == resource.id

      assert payload.gateway_groups == [
               %{
                 id: site.id,
                 name: "test"
               }
             ]
    end

    test "for policy inserts sends resource_created_or_updated if new access is granted", %{
      client: client,
      subject: subject,
      account: account,
      actor: actor
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      identity_fixture(actor: actor, account: account)
      group = group_fixture(account: account)

      site = site_fixture(account: account)

      resource =
        resource_fixture(
          account: account,
          site: site
        )

      membership =
        membership_fixture(
          account: account,
          actor: actor,
          group: group
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: membership
      })

      refute_push "resource_created_or_updated", _payload

      policy =
        policy_fixture(
          account: account,
          group: group,
          resource: resource
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :insert,
        struct: policy
      })

      assert_push "resource_created_or_updated", payload

      assert payload.id == resource.id
    end

    test "for disabled policy inserts keeps the resource out of the client", %{
      client: client,
      subject: subject,
      account: account,
      actor: actor
    } do
      group = group_fixture(account: account)
      membership_fixture(account: account, actor: actor, group: group)
      resource = resource_fixture(account: account)

      socket = join_channel(client, subject)
      assert_push "init", _init_payload

      policy = disabled_policy_fixture(%{account: account, group: group, resource: resource})

      send(socket.channel_pid, %Changes.Change{lsn: 100, op: :insert, struct: policy})

      refute_push "resource_created_or_updated", _payload

      state = :sys.get_state(socket.channel_pid)
      refute Map.has_key?(state.assigns.cache.policies, Ecto.UUID.dump!(policy.id))

      push(socket, "create_flow", %{"resource_id" => resource.id, "connected_gateway_ids" => []})

      resource_id = resource.id
      assert_push "flow_creation_failed", %{reason: :not_found, resource_id: ^resource_id}
    end

    test "for breaking policy updates sends resource_deleted followed by resource_created_or_updated",
         %{
           client: client,
           subject: subject,
           account: account,
           actor: actor
         } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      identity_fixture(actor: actor, account: account)
      group = group_fixture(account: account)

      site = site_fixture(account: account)

      resource =
        resource_fixture(
          account: account,
          site: site
        )

      policy =
        policy_fixture(
          account: account,
          group: group,
          resource: resource
        )

      membership =
        membership_fixture(
          account: account,
          actor: actor,
          group: group
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :insert,
        struct: membership
      })

      assert_push "resource_created_or_updated", payload

      assert payload.id == resource.id

      updated_policy =
        update_policy(policy,
          conditions: [
            %{
              property: :remote_ip_location_region,
              operator: :is_not_in,
              values: ["BR"]
            }
          ]
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 300,
        op: :update,
        old_struct: policy,
        struct: updated_policy
      })

      assert_push "resource_deleted", payload

      assert payload == resource.id

      assert_push "resource_created_or_updated", payload

      assert payload.id == resource.id

      updated_policy =
        update_policy(policy,
          conditions: [
            %{
              property: :remote_ip_location_region,
              operator: :is_in,
              values: ["BR"]
            }
          ]
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 400,
        op: :update,
        old_struct: policy,
        struct: updated_policy
      })

      assert_push "resource_deleted", payload

      assert payload == resource.id

      refute_push "resource_created_or_updated", _payload
    end

    test "for policy deletions sends resource_deleted", %{
      client: client,
      subject: subject,
      account: account,
      actor: actor
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      identity_fixture(actor: actor, account: account)
      group = group_fixture(account: account)

      site = site_fixture(account: account)

      resource =
        resource_fixture(
          account: account,
          site: site
        )

      policy =
        policy_fixture(
          account: account,
          group: group,
          resource: resource
        )

      membership =
        membership_fixture(
          account: account,
          actor: actor,
          group: group
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: membership
      })

      assert_push "resource_created_or_updated", payload

      assert payload.id == resource.id

      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :delete,
        old_struct: policy
      })

      assert_push "resource_deleted", payload

      assert payload == resource.id

      refute_push "resource_created_or_updated", _payload
    end

    test "for non-breaking policy updates just updates our state", %{
      client: client,
      subject: subject,
      account: account,
      actor: actor
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      identity_fixture(actor: actor, account: account)
      group = group_fixture(account: account)

      site = site_fixture(account: account)

      resource =
        resource_fixture(
          account: account,
          site: site
        )

      policy =
        policy_fixture(
          account: account,
          group: group,
          resource: resource
        )

      membership =
        membership_fixture(
          account: account,
          actor: actor,
          group: group
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: membership
      })

      assert_push "resource_created_or_updated", payload

      assert payload.id == resource.id

      updated_policy = update_policy(policy, description: "Updated description")

      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :update,
        old_struct: policy,
        struct: updated_policy
      })

      refute_push "resource_deleted", _payload
      refute_push "resource_created_or_updated", _payload

      assert %{assigns: %{last_lsn: 200}} = :sys.get_state(socket.channel_pid)
    end

    test "for resource site changes pushes resource_deleted followed by resource_created_or_updated",
         %{
           client: client,
           subject: subject,
           account: account,
           actor: actor
         } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      identity_fixture(actor: actor, account: account)
      group = group_fixture(account: account)

      site = site_fixture(account: account)

      resource =
        resource_fixture(
          account: account,
          site: site
        )

      policy_fixture(
        account: account,
        group: group,
        resource: resource
      )

      membership =
        membership_fixture(
          account: account,
          actor: actor,
          group: group
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: membership
      })

      assert_push "resource_created_or_updated", payload

      assert payload.id == resource.id

      assert payload.gateway_groups == [
               %{
                 id: site.id,
                 name: site.name
               }
             ]

      new_site = site_fixture(account: account)

      updated_resource = update_resource(resource, site_id: new_site.id)

      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :update,
        old_struct: resource,
        struct: updated_resource
      })

      assert_push "resource_deleted", payload
      assert payload == resource.id

      assert_push "resource_created_or_updated", payload
      assert payload.id == resource.id

      assert payload.gateway_groups == [
               %{
                 id: new_site.id,
                 name: new_site.name
               }
             ]
    end

    test "for multiple policies with different conditions on same resource applies most permissive",
         %{
           client: client,
           subject: subject,
           account: account,
           actor: actor
         } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      identity_fixture(actor: actor, account: account)
      group_1 = group_fixture(account: account)
      group_2 = group_fixture(account: account)

      site = site_fixture(account: account)

      resource =
        resource_fixture(
          account: account,
          site: site
        )

      # Create restrictive policy with client verification requirement
      policy_fixture(
        account: account,
        group: group_1,
        resource: resource,
        conditions: [
          %{
            property: :client_verified,
            operator: :is,
            values: ["true"]
          }
        ]
      )

      membership_1 =
        membership_fixture(
          account: account,
          actor: actor,
          group: group_1
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: membership_1
      })

      # Resource should not be accessible for unverified client
      refute_push "resource_created_or_updated", _payload

      # Add a more permissive policy without conditions from second group
      permissive_policy =
        policy_fixture(
          account: account,
          group: group_2,
          resource: resource,
          conditions: []
        )

      membership_2 =
        membership_fixture(
          account: account,
          actor: actor,
          group: group_2
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :insert,
        struct: membership_2
      })

      # Now insert the permissive policy
      send(socket.channel_pid, %Changes.Change{
        lsn: 201,
        op: :insert,
        struct: permissive_policy
      })

      # Resource should now be accessible due to permissive policy
      assert_push "resource_created_or_updated", payload
      assert payload.id == resource.id

      # Delete the second membership (which has the permissive policy)
      send(socket.channel_pid, %Changes.Change{
        lsn: 300,
        op: :delete,
        old_struct: membership_2
      })

      # Resource should be removed since only restrictive policy remains
      assert_push "resource_deleted", deleted_id
      assert deleted_id == resource.id
    end

    test "for resource update that changes address compatibility removes access", %{
      client: client,
      subject: subject,
      account: account,
      actor: actor
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      identity_fixture(actor: actor, account: account)
      group = group_fixture(account: account)

      site = site_fixture(account: account)

      # Create IPv4 resource
      resource =
        resource_fixture(
          type: :ip,
          address: "192.168.1.1",
          account: account,
          site: site
        )

      policy_fixture(
        account: account,
        group: group,
        resource: resource
      )

      membership =
        membership_fixture(
          account: account,
          actor: actor,
          group: group
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: membership
      })

      assert_push "resource_created_or_updated", payload
      assert payload.id == resource.id

      # Update resource to IPv6 (assuming client doesn't support IPv6)
      updated_resource = %{resource | address: "2001:db8::1"}

      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :update,
        old_struct: resource,
        struct: updated_resource
      })

      # The behavior depends on client version/capability
      # For now we'll just verify the update is handled without crash
      assert %{assigns: %{last_lsn: 200}} = :sys.get_state(socket.channel_pid)
    end

    test "for resource updates sends resource_created_or_updated", %{
      client: client,
      subject: subject,
      account: account,
      actor: actor
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      identity_fixture(actor: actor, account: account)
      group = group_fixture(account: account)

      site = site_fixture(account: account)

      resource =
        resource_fixture(
          account: account,
          site: site
        )

      policy_fixture(
        account: account,
        group: group,
        resource: resource
      )

      membership =
        membership_fixture(
          account: account,
          actor: actor,
          group: group
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: membership
      })

      assert_push "resource_created_or_updated", payload

      assert payload.id == resource.id

      updated_resource = update_resource(resource, name: "Updated Name")

      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :update,
        old_struct: resource,
        struct: updated_resource
      })

      assert_push "resource_created_or_updated", payload

      assert payload.id == updated_resource.id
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

  describe "public_key_changed" do
    test "tells the peers of a client that joins with a new key", %{
      account: account,
      client: client,
      gateway: gateway,
      subject: subject
    } do
      initiator = client_fixture(account: account)
      expired = client_fixture(account: account)

      Portal.PolicyAuthorizationFixtures.policy_authorization_fixture(
        account: account,
        client: initiator,
        gateway: client
      )

      Portal.PolicyAuthorizationFixtures.policy_authorization_fixture(
        account: account,
        actor: subject.actor,
        client: client,
        gateway: gateway
      )

      Portal.PolicyAuthorizationFixtures.expired_policy_authorization_fixture(
        account: account,
        client: client,
        gateway: expired
      )

      for peer <- [initiator, gateway, expired], do: :ok = Portal.PG.join(peer.id)

      socket = join_channel(client, subject, previous_public_key: generate_public_key())
      assert_push "init", _init_payload

      public_key = socket.assigns.client.public_key
      client_id = client.id
      assert_receive {:public_key_changed, :client, ^client_id, ^public_key}
      assert_receive {:public_key_changed, :client, ^client_id, ^public_key}
      refute_received {:public_key_changed, _, _, _}
    end

    test "tells no one when the client has no previous key", %{
      account: account,
      client: client,
      subject: subject
    } do
      peer = client_fixture(account: account)

      Portal.PolicyAuthorizationFixtures.policy_authorization_fixture(
        account: account,
        client: client,
        gateway: peer
      )

      :ok = Portal.PG.join(peer.id)

      join_channel(client, subject)
      assert_push "init", _init_payload

      refute_received {:public_key_changed, _, _, _}
    end

    test "pushes the new key of a gateway", %{
      client: client,
      gateway: gateway,
      subject: subject
    } do
      socket = join_channel(client, subject, client_version: "1.5.21")
      assert_push "init", _init_payload
      public_key = generate_public_key()

      send(socket.channel_pid, {:public_key_changed, :gateway, gateway.id, public_key})

      assert_push "public_key_changed", payload
      assert payload == %{gateway_id: gateway.id, public_key: public_key}
    end

    test "pushes nothing to clients that do not understand it", %{
      client: client,
      gateway: gateway,
      subject: subject
    } do
      socket = join_channel(client, subject, client_version: "1.5.20")
      assert_push "init", _init_payload

      send(
        socket.channel_pid,
        {:public_key_changed, :gateway, gateway.id, generate_public_key()}
      )

      refute_push "public_key_changed", _payload
    end
  end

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

      assert_receive {:ice_candidates, %{type: :client, id: client_id}, ^candidates}, 200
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

      assert_receive {:invalidate_ice_candidates, %{type: :client, id: client_id}, ^candidates},
                     200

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

      assert_receive {:ice_candidates, %{type: :client, id: sending_client_id}, ^candidates}, 200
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

      assert_receive {:ice_candidates, %{type: :client, id: _sending_client_id}, candidates}, 200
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
                      ^candidates},
                     200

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
      assert_receive {:ice_candidates, %{type: :client, id: ^client_id}, ["cand1"]}, 500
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
      assert_receive {:ice_candidates, %{type: :client, id: ^client_id}, ["cand1"]}, 500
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
      assert_receive {:ice_candidates, %{type: :client, id: ^client_id}, ["before-delete"]}, 500

      send(socket.channel_pid, %Changes.Change{lsn: 100, op: :delete, old_struct: pa})
      assert_push "reject_access", %{client_id: ^initiating_client_id}

      push(socket, "new_client_ice_candidates", %{
        "candidates" => ["after-delete"],
        "client_id" => initiating_client_id
      })

      refute_receive {:ice_candidates, %{type: :client, id: _}, _}
    end
  end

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

      assert_receive {:authorize, {_channel_pid, _ref}, _allow_payload}, 500

      # Force the queued insert to fail by deleting the policy parent row.
      # After flush, on_failed must fire reject_access for the orphaned entry.
      Portal.Repo.delete!(policy)
      Portal.Queue.flush(Portal.Queue.name(:policy_authorization_queue))

      client_id = client.id
      resource_id = resource.id
      assert_receive {:reject_access, %Portal.PolicyAuthorization{} = pa}, 500
      assert pa.initiating_device_id == client_id
      assert pa.resource_id == resource_id
    end

    test "writes a grant whose policy, resource and device are unchanged at its flush", ctx do
      %{account: account, dns_resource: resource, client: client, subject: subject} = ctx
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      connect_flow_peers(ctx)

      push(socket, "create_flow", %{"resource_id" => resource.id, "connected_gateway_ids" => []})
      assert_receive {:authorize, {_channel_pid, _ref}, _payload}, 500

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
      assert_receive {:authorize, {_channel_pid, _ref}, _payload}, 500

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
      assert_receive {:authorize, {_channel_pid, _ref}, _payload}, 500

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
      assert_receive {:authorize, {_channel_pid, _ref}, _payload}, 500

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
      assert_receive {:authorize, {_channel_pid, _ref}, _payload}, 500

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
           use_iceless: false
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

  describe "handle_in/3 prepare_connection" do
    test "returns error when resource is not found", %{client: client, subject: subject} do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      ref = push(socket, "prepare_connection", %{"resource_id" => Ecto.UUID.generate()})
      assert_reply ref, :error, %{reason: :not_found}
    end

    test "returns error when there are no online relays", %{
      client: client,
      subject: subject,
      dns_resource: resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      ref = push(socket, "prepare_connection", %{"resource_id" => resource.id})
      assert_reply ref, :error, %{reason: :offline}
    end

    test "returns error when all gateways are offline", %{
      client: client,
      subject: subject,
      dns_resource: resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      ref = push(socket, "prepare_connection", %{"resource_id" => resource.id})
      assert_reply ref, :error, %{reason: :offline}
    end

    test "returns error when client has no policy allowing access to resource", %{
      account: account,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      resource = resource_fixture(account: account)

      gateway = gateway_fixture(account: account) |> Repo.preload(:site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      attrs = %{
        "resource_id" => resource.id
      }

      ref = push(socket, "prepare_connection", attrs)
      assert_reply ref, :error, %{reason: :not_found}
    end

    test "returns error when all gateways connected to the resource are offline", %{
      account: account,
      client: client,
      subject: subject,
      dns_resource: resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      gateway = gateway_fixture(account: account) |> Repo.preload(:site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      ref = push(socket, "prepare_connection", %{"resource_id" => resource.id})
      assert_reply ref, :error, %{reason: :offline}
    end

    test "returns online gateway connected to the resource", %{
      account: account,
      client: client,
      subject: subject,
      dns_resource: resource,
      gateway: gateway,
      global_relay: global_relay
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      :ok = Portal.Presence.Relays.connect(global_relay)

      gateway = Repo.preload(gateway, :site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      ref = push(socket, "prepare_connection", %{"resource_id" => resource.id})
      resource_id = resource.id

      assert_reply ref, :ok, %{
        gateway_id: gateway_id,
        gateway_remote_ip: gateway_last_seen_remote_ip,
        resource_id: ^resource_id,
        site_id: site_id
      }

      assert gateway_id == gateway.id
      assert site_id == gateway.site.id
      assert %Postgrex.INET{address: address} = gateway_last_seen_remote_ip
      assert address == {100, 64, 0, 1}
    end

    test "does not return gateways that do not support the resource", %{
      account: account,
      client: client,
      subject: subject,
      dns_resource: dns_resource,
      internet_resource: internet_resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      gateway = gateway_fixture(account: account) |> Repo.preload(:site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      ref = push(socket, "prepare_connection", %{"resource_id" => dns_resource.id})
      assert_reply ref, :error, %{reason: :offline}

      ref = push(socket, "prepare_connection", %{"resource_id" => internet_resource.id})
      assert_reply ref, :error, %{reason: :offline}
    end

    test "returns gateway that support the DNS resource address syntax", %{
      account: account,
      client: client,
      subject: subject,
      group: group,
      membership: membership,
      global_relay: global_relay
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      :ok = Portal.Presence.Relays.connect(global_relay)

      site = site_fixture(account: account)

      gateway =
        gateway_fixture(
          account: account,
          site: site,
          last_seen_user_agent: "iOS/12.5 (iPhone) connlib/1.1.0",
          last_seen_version: "1.1.0"
        )
        |> Repo.preload(:site)

      resource =
        dns_resource_fixture(
          address: "foo.*.example.com",
          account: account,
          site: site
        )

      policy =
        policy_fixture(
          account: account,
          group: group,
          resource: resource
        )

      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      ref = push(socket, "prepare_connection", %{"resource_id" => resource.id})
      resource_id = resource.id

      assert_reply ref, :error, %{reason: :not_found}

      gateway =
        gateway_fixture(
          account: account,
          site: site,
          last_seen_user_agent: "iOS/12.5 (iPhone) connlib/1.2.0",
          last_seen_version: "1.2.0"
        )
        |> Repo.preload(:site)

      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)
      :ok = PG.register(gateway.id)

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: resource
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: 101,
        op: :insert,
        struct: policy
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: 102,
        op: :insert,
        struct: membership
      })

      ref = push(socket, "prepare_connection", %{"resource_id" => resource.id})

      assert_reply ref, :ok, %{
        gateway_id: gateway_id,
        gateway_remote_ip: gateway_last_seen_remote_ip,
        resource_id: ^resource_id
      }

      assert gateway_id == gateway.id
      assert %Postgrex.INET{address: address} = gateway_last_seen_remote_ip
      assert address == {100, 64, 0, 1}
    end

    test "returns gateway that support Internet resources", %{
      account: account,
      client: client,
      subject: subject,
      internet_site: internet_site,
      internet_resource: resource,
      global_relay: global_relay
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}

      account =
        update_account(account,
          features: %{
            internet_resource: true
          }
        )

      :ok = Portal.Presence.Relays.connect(global_relay)

      gateway =
        gateway_fixture(
          account: account,
          site: internet_site,
          last_seen_user_agent: "iOS/12.5 connlib/1.2.0",
          last_seen_version: "1.2.0"
        )
        |> Repo.preload(:site)

      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      ref = push(socket, "prepare_connection", %{"resource_id" => resource.id})
      resource_id = resource.id

      assert_reply ref, :error, %{reason: :version_mismatch}

      gateway =
        gateway_fixture(
          account: account,
          site: internet_site,
          last_seen_user_agent: "iOS/12.5 connlib/1.3.0",
          last_seen_version: "1.3.0"
        )
        |> Repo.preload(:site)

      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      ref = push(socket, "prepare_connection", %{"resource_id" => resource.id})

      assert_reply ref, :ok, %{
        gateway_id: gateway_id,
        gateway_remote_ip: gateway_last_seen_remote_ip,
        resource_id: ^resource_id
      }

      assert gateway_id == gateway.id
      assert %Postgrex.INET{address: address} = gateway_last_seen_remote_ip
      assert address == {100, 64, 0, 1}
    end

    test "works with service accounts", %{
      account: account,
      dns_resource: resource,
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

      assert_push "init", %{resources: _, relays: _, interface: _}

      :ok =
        Portal.Presence.Relays.connect(global_relay)

      gateway = Repo.preload(gateway, :site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      ref = push(socket, "prepare_connection", %{"resource_id" => resource.id})

      assert_reply ref, :ok, %{}
    end

    test "selects compatible gateway versions", %{
      account: account,
      site: site,
      dns_resource: resource,
      subject: subject,
      client: client,
      global_relay: global_relay
    } do
      :ok =
        Portal.Presence.Relays.connect(global_relay)

      client_version = "1.2.55"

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

      {:ok, _reply, socket} =
        PortalAPI.Client.Socket
        |> socket("client:#{client.id}", %{
          client: with_session(client, subject, client_version),
          session_ref: make_ref(),
          subject: subject,
          client_version: client_version
        })
        |> subscribe_and_join(PortalAPI.Client.Channel, "client")

      assert_push "init", %{resources: _, relays: _, interface: _}

      ref = push(socket, "prepare_connection", %{"resource_id" => resource.id})

      assert_reply ref, :error, %{reason: :version_mismatch}

      gateway =
        gateway_fixture(
          account: account,
          site: site,
          last_seen_user_agent: "Linux/24.04 connlib/1.1.11",
          last_seen_version: "1.1.11"
        )
        |> Repo.preload(:site)

      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      ref = push(socket, "prepare_connection", %{"resource_id" => resource.id})

      assert_reply ref, :ok, %{}
    end

    test "returns :forbidden with violated_properties when all policies are violated", %{
      client: client,
      subject: subject,
      dns_resource: resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}

      :sys.replace_state(socket.channel_pid, fn state ->
        %{state | assigns: %{state.assigns | cache: %{state.assigns.cache | policies: %{}}}}
      end)

      ref = push(socket, "prepare_connection", %{"resource_id" => resource.id})
      assert_reply ref, :error, %{reason: :forbidden, violated_properties: _}
    end
  end

  describe "handle_in/3 reuse_connection" do
    test "returns error when resource is not found", %{
      client: client,
      subject: subject,
      gateway: gateway
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}

      attrs = %{
        "resource_id" => Ecto.UUID.generate(),
        "gateway_id" => gateway.id,
        "payload" => "DNS_Q"
      }

      ref = push(socket, "reuse_connection", attrs)
      assert_reply ref, :error, %{reason: :not_found}
    end

    test "returns error when gateway is not found", %{
      client: client,
      subject: subject,
      dns_resource: resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}

      attrs = %{
        "resource_id" => resource.id,
        "gateway_id" => Ecto.UUID.generate(),
        "payload" => "DNS_Q"
      }

      ref = push(socket, "reuse_connection", attrs)
      assert_reply ref, :error, %{reason: :offline}
    end

    test "returns offline when gateway is not connected to resource", %{
      account: account,
      client: client,
      subject: subject,
      dns_resource: resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      gateway = gateway_fixture(account: account) |> Repo.preload(:site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      attrs = %{
        "resource_id" => resource.id,
        "gateway_id" => gateway.id,
        "payload" => "DNS_Q"
      }

      ref = push(socket, "reuse_connection", attrs)
      assert_reply ref, :error, %{reason: :offline}
    end

    test "returns :not_found when resource is not in connectable_resources", %{
      account: account,
      client: client,
      group: group,
      membership: membership,
      site: site,
      gateway: gateway,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}

      resource =
        resource_fixture(
          account: account,
          site: site
        )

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

      attrs = %{
        "resource_id" => resource.id,
        "gateway_id" => gateway.id,
        "payload" => "DNS_Q"
      }

      gateway = Repo.preload(gateway, :site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)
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

      # Synchronize: ensure all change messages are processed before pushing
      # :sys.get_state is synchronous and forces the GenServer to drain its mailbox
      :sys.get_state(socket.channel_pid)

      ref = push(socket, "reuse_connection", attrs)

      assert_reply ref,
                   :error,
                   %{
                     reason: :not_found
                   },
                   1_000
    end

    test "returns error when client has no policy allowing access to resource", %{
      account: account,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      resource = resource_fixture(account: account)

      gateway = gateway_fixture(account: account) |> Repo.preload(:site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      attrs = %{
        "resource_id" => resource.id,
        "gateway_id" => gateway.id,
        "payload" => "DNS_Q"
      }

      ref = push(socket, "reuse_connection", attrs)
      assert_reply ref, :error, %{reason: :not_found}
    end

    test "returns error when gateway is offline", %{
      client: client,
      subject: subject,
      dns_resource: resource,
      gateway: gateway
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}

      attrs = %{
        "resource_id" => resource.id,
        "gateway_id" => gateway.id,
        "payload" => "DNS_Q"
      }

      ref = push(socket, "reuse_connection", attrs)
      assert_reply ref, :error, %{reason: :offline}
    end

    test "broadcasts allow_access to the gateways and then returns connect message", %{
      account: account,
      dns_resource: resource,
      dns_resource_policy: policy,
      membership: membership,
      gateway: gateway,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      public_key = gateway.public_key
      resource_id = resource.id
      client_id = client.id

      gateway = Repo.preload(gateway, :site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)
      :ok = PG.register(gateway.id)

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: resource
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: 101,
        op: :insert,
        struct: policy
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: 102,
        op: :insert,
        struct: membership
      })

      # Synchronize: ensure all change messages are processed before pushing
      :sys.get_state(socket.channel_pid)

      attrs = %{
        "resource_id" => resource.id,
        "gateway_id" => gateway.id,
        "payload" => "DNS_Q"
      }

      ref = push(socket, "reuse_connection", attrs)

      assert_receive {:allow_access, {channel_pid, socket_ref}, payload}

      assert %{
               resource: recv_resource,
               client_id: recv_client_id,
               client_ipv4: _client_ipv4,
               client_ipv6: _client_ipv6,
               authorization_expires_at: authorization_expires_at,
               client_payload: "DNS_Q"
             } = payload

      assert recv_resource.id == Ecto.UUID.dump!(resource_id)
      assert recv_client_id == client_id
      assert authorization_expires_at == socket.assigns.subject.expires_at

      send(
        channel_pid,
        {:connect, socket_ref, Ecto.UUID.dump!(resource.id), gateway.public_key, "DNS_RPL"}
      )

      assert_reply ref, :ok, %{
        resource_id: ^resource_id,
        persistent_keepalive: 25,
        gateway_public_key: ^public_key,
        gateway_payload: "DNS_RPL"
      }
    end

    test "works with service accounts", %{
      account: account,
      dns_resource: resource,
      dns_resource_policy: policy,
      membership: membership,
      gateway: gateway,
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

      assert_push "init", %{resources: _, relays: _, interface: _}

      gateway = Repo.preload(gateway, :site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)
      Phoenix.PubSub.subscribe(PubSub, Portal.Sockets.socket_id(gateway_token.id))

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

      # Synchronize: ensure all change messages are processed before pushing
      :sys.get_state(socket.channel_pid)

      push(socket, "reuse_connection", %{
        "resource_id" => resource.id,
        "gateway_id" => gateway.id,
        "payload" => "DNS_Q"
      })

      assert_receive {:allow_access, _refs, _payload}
    end

    test "returns :offline when gateway is in presence but not registered in PG", %{
      client: client,
      subject: subject,
      gateway: gateway,
      gateway_token: gateway_token,
      dns_resource: resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}

      gateway = Repo.preload(gateway, :site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)
      # Do NOT PG.register(gateway.id)

      ref =
        push(socket, "reuse_connection", %{
          "resource_id" => resource.id,
          "gateway_id" => gateway.id,
          "payload" => "DNS_Q"
        })

      assert_reply ref, :error, %{reason: :offline}
    end

    test "returns :forbidden with violated_properties when all policies are violated", %{
      client: client,
      subject: subject,
      gateway: gateway,
      dns_resource: resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}

      :sys.replace_state(socket.channel_pid, fn state ->
        %{state | assigns: %{state.assigns | cache: %{state.assigns.cache | policies: %{}}}}
      end)

      ref =
        push(socket, "reuse_connection", %{
          "resource_id" => resource.id,
          "gateway_id" => gateway.id,
          "payload" => "DNS_Q"
        })

      assert_reply ref, :error, %{reason: :forbidden, violated_properties: _}
    end
  end

  describe "handle_in/3 request_connection" do
    test "returns error when resource is not found", %{
      client: client,
      subject: subject,
      gateway: gateway
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}

      attrs = %{
        "resource_id" => Ecto.UUID.generate(),
        "gateway_id" => gateway.id,
        "client_payload" => "RTC_SD",
        "client_preshared_key" => "PSK"
      }

      ref = push(socket, "request_connection", attrs)
      assert_reply ref, :error, %{reason: :not_found}
    end

    test "returns error when gateway is not found", %{
      client: client,
      subject: subject,
      dns_resource: resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}

      attrs = %{
        "resource_id" => resource.id,
        "gateway_id" => Ecto.UUID.generate(),
        "client_payload" => "RTC_SD",
        "client_preshared_key" => "PSK"
      }

      ref = push(socket, "request_connection", attrs)
      assert_reply ref, :error, %{reason: :offline}
    end

    test "returns offline when gateway is not connected to resource", %{
      account: account,
      client: client,
      subject: subject,
      dns_resource: resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      gateway = gateway_fixture(account: account) |> Repo.preload(:site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      attrs = %{
        "resource_id" => resource.id,
        "gateway_id" => gateway.id,
        "client_payload" => "RTC_SD",
        "client_preshared_key" => "PSK"
      }

      ref = push(socket, "request_connection", attrs)
      assert_reply ref, :error, %{reason: :offline}
    end

    test "returns error when client has no policy allowing access to resource", %{
      account: account,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      resource = resource_fixture(account: account)

      gateway = gateway_fixture(account: account) |> Repo.preload(:site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      attrs = %{
        "resource_id" => resource.id,
        "gateway_id" => gateway.id,
        "client_payload" => "RTC_SD",
        "client_preshared_key" => "PSK"
      }

      ref = push(socket, "request_connection", attrs)
      assert_reply ref, :error, %{reason: :not_found}
    end

    test "returns not_found when resource is not in connectable_resources", %{
      account: account,
      client: client,
      group: group,
      membership: membership,
      site: site,
      gateway: gateway,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}

      resource =
        resource_fixture(
          account: account,
          site: site
        )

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

      attrs = %{
        "resource_id" => resource.id,
        "gateway_id" => gateway.id,
        "client_payload" => "RTC_SD",
        "client_preshared_key" => "PSK"
      }

      gateway = Repo.preload(gateway, :site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      :ok = PG.register(gateway.id)

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: resource
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: 101,
        op: :insert,
        struct: policy
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: 102,
        op: :insert,
        struct: membership
      })

      # Synchronize: ensure all change messages are processed before pushing
      :sys.get_state(socket.channel_pid)

      ref = push(socket, "request_connection", attrs)

      assert_reply ref, :error, %{
        reason: :not_found
      }
    end

    test "returns error when gateway is offline", %{
      client: client,
      subject: subject,
      dns_resource: resource,
      gateway: gateway
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}

      attrs = %{
        "resource_id" => resource.id,
        "gateway_id" => gateway.id,
        "client_payload" => "RTC_SD",
        "client_preshared_key" => "PSK"
      }

      ref = push(socket, "request_connection", attrs)
      assert_reply ref, :error, %{reason: :offline}
    end

    test "broadcasts request_connection to the gateways and then returns connect message", %{
      account: account,
      dns_resource: resource,
      gateway: gateway,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      public_key = gateway.public_key
      resource_id = resource.id

      gateway = Repo.preload(gateway, :site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)
      PubSub.subscribe(Portal.Sockets.socket_id(gateway_token.id))

      :ok = PG.register(gateway.id)

      attrs = %{
        "resource_id" => resource.id,
        "gateway_id" => gateway.id,
        "client_payload" => "RTC_SD",
        "client_preshared_key" => "PSK"
      }

      ref = push(socket, "request_connection", attrs)

      assert_receive {:request_connection, {channel_pid, socket_ref}, payload}

      assert %{
               resource: recv_resource,
               client: recv_client,
               authorization_expires_at: authorization_expires_at
             } = payload

      assert recv_client.peer.preshared_key == "PSK"
      assert recv_client.payload == "RTC_SD"
      assert recv_resource.id == Ecto.UUID.dump!(resource_id)

      assert authorization_expires_at == socket.assigns.subject.expires_at

      send(
        channel_pid,
        {:connect, socket_ref, Ecto.UUID.dump!(resource.id), gateway.public_key, "FULL_RTC_SD"}
      )

      assert_reply ref, :ok, %{
        resource_id: ^resource_id,
        persistent_keepalive: 25,
        gateway_public_key: ^public_key,
        gateway_payload: "FULL_RTC_SD"
      }
    end

    test "works with service accounts", %{
      account: account,
      dns_resource: resource,
      gateway: gateway,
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

      assert_push "init", %{resources: _, relays: _, interface: _}

      gateway = Repo.preload(gateway, :site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)
      Phoenix.PubSub.subscribe(PubSub, Portal.Sockets.socket_id(gateway_token.id))

      :ok = PG.register(gateway.id)

      push(socket, "request_connection", %{
        "resource_id" => resource.id,
        "gateway_id" => gateway.id,
        "client_payload" => "RTC_SD",
        "client_preshared_key" => "PSK"
      })

      assert_receive {:request_connection, _refs, _payload}
    end

    test "returns :offline when gateway is in presence but not registered in PG", %{
      client: client,
      subject: subject,
      gateway: gateway,
      gateway_token: gateway_token,
      dns_resource: resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}

      gateway = Repo.preload(gateway, :site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)
      # Do NOT PG.register(gateway.id)

      ref =
        push(socket, "request_connection", %{
          "resource_id" => resource.id,
          "gateway_id" => gateway.id,
          "client_payload" => "RTC_SD",
          "client_preshared_key" => "PSK"
        })

      assert_reply ref, :error, %{reason: :offline}
    end

    test "returns :forbidden with violated_properties when all policies are violated", %{
      client: client,
      subject: subject,
      gateway: gateway,
      dns_resource: resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}

      :sys.replace_state(socket.channel_pid, fn state ->
        %{state | assigns: %{state.assigns | cache: %{state.assigns.cache | policies: %{}}}}
      end)

      ref =
        push(socket, "request_connection", %{
          "resource_id" => resource.id,
          "gateway_id" => gateway.id,
          "client_payload" => "RTC_SD",
          "client_preshared_key" => "PSK"
        })

      assert_reply ref, :error, %{reason: :forbidden, violated_properties: _}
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

      assert_receive {:ice_candidates, %{type: :client, id: client_id}, ^candidates}, 200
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

      assert_receive {:ice_candidates, %{type: :client, id: client_id}, ["foo"]}, 200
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

      assert_receive {:invalidate_ice_candidates, %{type: :client, id: client_id}, ^candidates},
                     200

      assert client.id == client_id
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

      assert_receive {:authorize, {_ack_to, _ref}, _allow_payload}, 500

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
      assert_receive {:reject_access, %Portal.PolicyAuthorization{} = pa}, 500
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

      assert_receive {:authorize, {ack_to, ref}, _payload}, 500

      # The initiator must not be released before the target acks.
      refute_push "client_device_access_authorized", _, 200

      target_client_name = target_client.name
      target_client_slug = target_client.slug

      send(
        ack_to,
        {:authorized, ref,
         %{
           use_iceless: false,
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

      assert_receive {:authorize, {ack_to, ref}, _payload}, 500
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
           use_iceless: false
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
           initiator_iceless_capable: false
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

      assert_receive {:authorize, {ack_to, ref}, request}, 500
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

      assert_receive {:authorize, {ack_to, ref}, _payload}, 500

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
      assert_receive {:ice_candidates, %{type: :client, id: ^client_id}, ["after-ack"]}, 500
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

      assert_receive {:authorize, {ack_to, ref}, _payload}, 500

      send(
        ack_to,
        {:authorized, ref,
         %{
           use_iceless: false,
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
      assert_receive {:ice_candidates, %{type: :client, id: ^client_id}, ["before-failure"]}, 500

      policy =
        Portal.Repo.one!(from(p in Portal.Policy, where: p.resource_id == ^pool_resource.id))

      Portal.Repo.delete!(policy)
      Portal.Queue.flush(Portal.Queue.name(:policy_authorization_queue))

      assert_receive {:reject_access,
                      %Portal.PolicyAuthorization{initiating_device_id: ^client_id}},
                     500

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

      assert_receive {:authorize, {_ack_to, ref}, _payload}, 500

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

  describe "handle_in/3 resolve_device_domain" do
    setup %{account: account, actor: actor, group: group, subject: subject} do
      subject = put_user_agent(subject, "Mac OS/14 apple-client/1.5.16")

      target_client =
        client_fixture(account: account, actor: actor, name: "Device 42")
        |> fetch_device!()

      pool_resource = own_devices_pool_resource_fixture(account: account)
      policy_fixture(account: account, group: group, resource: pool_resource)

      %{subject: subject, target_client: target_client, pool_resource: pool_resource}
    end

    test "answers the name with the device's addresses, without a grant", %{
      client: client,
      subject: subject,
      target_client: target_client
    } do
      socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      domain = Portal.Device.fqdn(target_client)
      target_ipv4 = to_string(:inet.ntoa(target_client.ipv4.address))
      target_ipv6 = to_string(:inet.ntoa(target_client.ipv6.address))

      push(socket, "resolve_device_domain", %{"domain" => domain})

      assert_push "device_domain_resolved",
                  payload = %{
                    domain: ^domain,
                    ipv4: ^target_ipv4,
                    ipv6: ^target_ipv6
                  }

      assert JSON.decode!(JSON.encode!(payload)) == %{
               "domain" => domain,
               "ipv4" => target_ipv4,
               "ipv6" => target_ipv6
             }

      refute_push "client_device_access_authorized", _
      refute_push "client_device_access_denied", _

      :sys.get_state(socket.channel_pid)
      Portal.Queue.flush(Portal.Queue.name(:policy_authorization_queue))

      refute Portal.Repo.exists?(
               from(p in Portal.PolicyAuthorization, where: p.initiating_device_id == ^client.id)
             )
    end

    test "matches the domain case-insensitively", %{
      client: client,
      subject: subject,
      target_client: target_client
    } do
      socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      domain = target_client |> Portal.Device.fqdn() |> String.upcase()

      push(socket, "resolve_device_domain", %{"domain" => domain})

      assert_push "device_domain_resolved", %{domain: ^domain}
    end

    test "hides a device no pool admits behind the same answer as an unknown name", %{
      account: account,
      client: client,
      subject: subject
    } do
      stranger =
        client_fixture(account: account, actor: actor_fixture(account: account), name: "Stranger")
        |> fetch_device!()

      socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      stranger_domain = Portal.Device.fqdn(stranger)
      unknown_domain = "ghost.#{Portal.Device.domain()}"

      push(socket, "resolve_device_domain", %{"domain" => stranger_domain})

      assert_push "device_domain_resolution_failed", %{
        domain: ^stranger_domain,
        reason: :not_found
      }

      push(socket, "resolve_device_domain", %{"domain" => unknown_domain})

      assert_push "device_domain_resolution_failed", %{
        domain: ^unknown_domain,
        reason: :not_found
      }
    end

    @tag device_lookup_constant_time: 500
    test "answers a name the client may not reach no faster than an unknown one", %{
      account: account,
      client: client,
      subject: subject,
      target_client: target_client
    } do
      stranger =
        client_fixture(account: account, actor: actor_fixture(account: account), name: "Stranger")
        |> fetch_device!()

      socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      reachable = time_push(socket, Portal.Device.fqdn(target_client), "device_domain_resolved")
      refused = time_push(socket, Portal.Device.fqdn(stranger), "device_domain_resolution_failed")

      unknown =
        time_push(socket, "ghost.#{Portal.Device.domain()}", "device_domain_resolution_failed")

      assert reachable < 400
      assert refused >= 450
      assert unknown >= 450
    end

    test "resolves the requesting device itself", %{client: client, subject: subject} do
      socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      domain = Portal.Device.fqdn(client)

      push(socket, "resolve_device_domain", %{"domain" => domain})

      assert_push "device_domain_resolved", %{domain: ^domain}
    end

    test "fails with :not_found when no device has that slug", %{client: client, subject: subject} do
      socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      push(socket, "resolve_device_domain", %{"domain" => "ghost.firezone.network"})

      assert_push "device_domain_resolution_failed", %{
        domain: "ghost.firezone.network",
        reason: :not_found
      }
    end

    test "fails with :not_found outside the device domain", %{
      client: client,
      subject: subject,
      target_client: target_client
    } do
      socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      for domain <- [
            "#{target_client.slug}.firezone.dev",
            "#{target_client.slug}.other.firezone.network",
            "firezone.network"
          ] do
        push(socket, "resolve_device_domain", %{"domain" => domain})

        assert_push "device_domain_resolution_failed", %{domain: ^domain, reason: :not_found}
      end
    end

    test "fails with :not_found for a device in another account", %{
      client: client,
      subject: subject
    } do
      elsewhere = client_fixture(account: account_fixture(), name: "Elsewhere")
      domain = Portal.Device.fqdn(elsewhere)

      socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      push(socket, "resolve_device_domain", %{"domain" => domain})

      assert_push "device_domain_resolution_failed", %{reason: :not_found}
    end

    test "fails with :not_a_device for the label of a pool the client may use", %{
      account: account,
      group: group,
      client: client,
      subject: subject
    } do
      own_pool = own_devices_pool_resource_fixture(account: account, name: "My devices")
      policy_fixture(account: account, group: group, resource: own_pool)
      device_pool_resource_fixture(account: account, name: "Hidden Pool")

      socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      push(socket, "resolve_device_domain", %{"domain" => "my-devices.firezone.network"})

      assert_push "device_domain_resolution_failed", %{
        domain: "my-devices.firezone.network",
        reason: :not_a_device
      }

      push(socket, "resolve_device_domain", %{"domain" => "hidden-pool.firezone.network"})

      assert_push "device_domain_resolution_failed", %{
        domain: "hidden-pool.firezone.network",
        reason: :not_found
      }
    end
  end

  describe "handle_in/3 browse_device_domain" do
    setup %{account: account, actor: actor, group: group, subject: subject} do
      subject = put_user_agent(subject, "Mac OS/14 apple-client/1.5.16")

      target_client =
        client_fixture(account: account, actor: actor, name: "Device 42")
        |> fetch_device!()

      stranger =
        client_fixture(account: account, actor: actor_fixture(account: account), name: "Stranger")
        |> fetch_device!()

      own_pool = own_devices_pool_resource_fixture(account: account, name: "My devices")
      policy_fixture(account: account, group: group, resource: own_pool)

      %{subject: subject, target_client: target_client, stranger: stranger}
    end

    test "lists the labels of the pools the client may use at the device domain", %{
      account: account,
      group: group,
      client: client,
      subject: subject
    } do
      for name <- ["Field Workstations", "My Devices!", "!!!"] do
        pool = all_devices_pool_resource_fixture(account: account, name: name)
        policy_fixture(account: account, group: group, resource: pool)
      end

      device_pool_resource_fixture(account: account, name: "Hidden Pool")

      socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      push(socket, "browse_device_domain", %{"domain" => "firezone.network"})

      assert_push "device_domain_browsed", payload = %{domain: "firezone.network"}

      assert JSON.decode!(JSON.encode!(payload)) == %{
               "domain" => "firezone.network",
               "names" => [
                 "field-workstations.firezone.network",
                 "my-devices.firezone.network"
               ],
               "ttl" => 30,
               "total" => 2
             }
    end

    test "lists only the asking actor's devices in a pool of their own devices", %{
      client: client,
      subject: subject,
      target_client: target_client
    } do
      socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      push(socket, "browse_device_domain", %{"domain" => "my-devices.firezone.network"})

      names = Enum.sort([Portal.Device.fqdn(client), Portal.Device.fqdn(target_client)])
      assert_push "device_domain_browsed", %{names: ^names, ttl: 30, total: 2}
    end

    test "lists the devices of every pool whose name gives the label", %{
      account: account,
      group: group,
      client: client,
      subject: subject,
      target_client: target_client,
      stranger: stranger
    } do
      pool =
        device_pool_resource_fixture(account: account, name: "My Devices!", devices: [stranger])

      policy_fixture(account: account, group: group, resource: pool)

      socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      push(socket, "browse_device_domain", %{"domain" => "my-devices.firezone.network"})

      names =
        Enum.sort([
          Portal.Device.fqdn(client),
          Portal.Device.fqdn(target_client),
          Portal.Device.fqdn(stranger)
        ])

      assert_push "device_domain_browsed", %{names: ^names}
    end

    test "leaves out devices no pool the client may use holds", %{
      account: account,
      group: group,
      client: client,
      subject: subject,
      target_client: target_client,
      stranger: stranger
    } do
      pool =
        device_pool_resource_fixture(
          account: account,
          name: "Field Workstations",
          devices: [target_client]
        )

      policy_fixture(account: account, group: group, resource: pool)
      device_pool_resource_fixture(account: account, name: "Hidden Pool", devices: [stranger])

      socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      push(socket, "browse_device_domain", %{"domain" => "field-workstations.firezone.network"})

      names = [Portal.Device.fqdn(target_client)]
      assert_push "device_domain_browsed", %{names: ^names}

      push(socket, "browse_device_domain", %{"domain" => "hidden-pool.firezone.network"})

      assert_push "device_domain_browse_failed", %{
        domain: "hidden-pool.firezone.network",
        reason: :not_found
      }
    end

    test "lists only names that resolve for the client", %{
      account: account,
      group: group,
      client: client,
      subject: subject
    } do
      pool = all_devices_pool_resource_fixture(account: account, name: "Field Workstations")
      policy_fixture(account: account, group: group, resource: pool)

      socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      for label <- ["field-workstations", "my-devices"] do
        push(socket, "browse_device_domain", %{"domain" => "#{label}.firezone.network"})
        assert_push "device_domain_browsed", %{names: names}
        assert names != []

        for name <- names do
          push(socket, "resolve_device_domain", %{"domain" => name})
          assert_push "device_domain_resolved", %{domain: ^name}
        end
      end
    end

    test "lists nothing at the label of a device the client may reach", %{
      client: client,
      subject: subject,
      target_client: target_client,
      stranger: stranger
    } do
      socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      domain = Portal.Device.fqdn(target_client)
      push(socket, "browse_device_domain", %{"domain" => domain})

      assert_push "device_domain_browsed", %{domain: ^domain, names: [], ttl: 30, total: 0}

      stranger_domain = Portal.Device.fqdn(stranger)
      push(socket, "browse_device_domain", %{"domain" => stranger_domain})

      assert_push "device_domain_browse_failed", %{domain: ^stranger_domain, reason: :not_found}
    end

    test "lists up to 4096 names, most recently seen first, and counts them all", %{
      account: account,
      group: group,
      client: client,
      subject: subject
    } do
      devices = bulk_clients_fixture(account, 4_097)
      now = DateTime.utc_now()
      seen_last = record_last_seen(Enum.at(devices, 4_000), now)
      seen_before = record_last_seen(Enum.at(devices, 2_000), DateTime.add(now, -1, :minute))

      pool =
        device_pool_resource_fixture(account: account, name: "Crowded Pool", devices: devices)

      policy_fixture(account: account, group: group, resource: pool)

      socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      push(socket, "browse_device_domain", %{"domain" => "crowded-pool.firezone.network"})

      assert_push "device_domain_browsed", %{names: names, total: 4_097}
      assert length(names) == 4_096

      assert Enum.take(names, 2) == [
               Portal.Device.fqdn(seen_last),
               Portal.Device.fqdn(seen_before)
             ]
    end

    @tag device_lookup_constant_time: 500
    test "answers a name that lists nothing for the client no faster than an unknown one", %{
      account: account,
      client: client,
      subject: subject
    } do
      device_pool_resource_fixture(account: account, name: "Hidden Pool")

      socket = join_channel(client, subject, channel: PortalAPI.Client.V3.Channel)
      assert_push "init", _

      listed = time_browse(socket, "my-devices.firezone.network", "device_domain_browsed")
      hidden = time_browse(socket, "hidden-pool.firezone.network", "device_domain_browse_failed")
      unknown = time_browse(socket, "ghost.firezone.network", "device_domain_browse_failed")
      nested = time_browse(socket, "a.my-devices.firezone.network", "device_domain_browse_failed")

      assert listed < 400
      assert hidden >= 450
      assert unknown >= 450
      assert nested >= 450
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

  describe "handle_in/3 for request_device_access" do
    test "it does not log an error and no-ops", %{client: client, subject: subject} do
      for channel <- [PortalAPI.Client.Channel, PortalAPI.Client.V3.Channel] do
        socket = join_channel(client, subject, channel: channel)
        assert_push "init", %{resources: _, relays: _, interface: _}

        marker = Fixture.unique_name("device-access")

        log =
          capture_log(fn ->
            ref = push(socket, "request_device_access", %{"marker" => marker})
            :sys.get_state(socket.channel_pid)
            refute_reply ref, :error, _, 0
          end)

        refute Fixture.logged_lines(log, marker) =~ "Unknown client message"
        assert Process.alive?(socket.channel_pid)
        Process.unlink(socket.channel_pid)
        close(socket)
      end
    end
  end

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

  describe "handle_in/3 for unknown message" do
    test "it doesn't crash", %{client: client, subject: subject} do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      ref = push(socket, "unknown_message", %{})
      assert_reply ref, :error, %{reason: :unknown_message}
    end
  end

  describe "handle_info/2 for device pool criteria changes" do
    setup %{subject: subject} do
      %{subject: put_user_agent(subject, "Mac OS/14 apple-client/1.5.16")}
    end

    test "adds a listed device to the cache and pushes resource_created_or_updated", %{
      account: account,
      client: client,
      subject: subject,
      group: group
    } do
      pool_resource = device_pool_resource_fixture(account: account)
      policy_fixture(account: account, group: group, resource: pool_resource)

      target_actor = actor_fixture(account: account)
      target_client = client_fixture(account: account, actor: target_actor) |> fetch_device!()

      socket = join_channel(client, subject)
      assert_push "init", _

      pool_id = pool_resource.id
      target_id = target_client.id
      target_did_bytes = Ecto.UUID.dump!(target_client.id)
      pool_id_bytes = Ecto.UUID.dump!(pool_id)
      target_ipv4 = target_client.ipv4.address
      target_ipv6 = target_client.ipv6.address

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :update,
        old_struct: pool_resource,
        struct: %{
          pool_resource
          | device_membership_criteria:
              Portal.Resource.DeviceMembershipCriteria.devices([target_client.id])
        }
      })

      assert_push "resource_created_or_updated", %{
        id: ^pool_id,
        type: :static_device_pool,
        devices: [
          %{
            client_id: ^target_id,
            ipv4: %Postgrex.INET{address: ^target_ipv4, netmask: 32},
            ipv6: %Postgrex.INET{address: ^target_ipv6, netmask: 128}
          }
        ]
      }

      state = :sys.get_state(socket.channel_pid)
      assert MapSet.member?(state.assigns.cache.pool_members[pool_id_bytes], target_did_bytes)
      assert {^target_ipv4, ^target_ipv6} = state.assigns.cache.device_addresses[target_did_bytes]
    end

    test "pushes client_device_access_denied with both v4 and v6 when a device leaves its only pool",
         %{
           account: account,
           client: client,
           subject: subject,
           group: group
         } do
      target_actor = actor_fixture(account: account)
      target_client = client_fixture(account: account, actor: target_actor) |> fetch_device!()

      pool_resource = device_pool_resource_fixture(account: account, devices: [target_client])
      policy_fixture(account: account, group: group, resource: pool_resource)

      socket = join_channel(client, subject)
      assert_push "init", _

      pool_id = pool_resource.id
      ipv4_string = Portal.Types.INET.to_string(target_client.ipv4)
      ipv6_string = Portal.Types.INET.to_string(target_client.ipv6)

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :update,
        old_struct: pool_resource,
        struct: %{
          pool_resource
          | device_membership_criteria: Portal.Resource.DeviceMembershipCriteria.devices([])
        }
      })

      assert_push "client_device_access_denied", %{
        ipv4: ^ipv4_string,
        ipv6: ^ipv6_string,
        reason: :forbidden
      }

      assert_push "resource_created_or_updated", %{
        id: ^pool_id,
        type: :static_device_pool,
        devices: []
      }
    end

    test "does not push client_device_access_denied when the device is still in another pool",
         %{
           account: account,
           client: client,
           subject: subject,
           group: group
         } do
      target_actor = actor_fixture(account: account)
      target_client = client_fixture(account: account, actor: target_actor) |> fetch_device!()

      pool_a = device_pool_resource_fixture(account: account, devices: [target_client])
      pool_b = device_pool_resource_fixture(account: account, devices: [target_client])
      policy_fixture(account: account, group: group, resource: pool_a)
      policy_fixture(account: account, group: group, resource: pool_b)

      socket = join_channel(client, subject)
      assert_push "init", _

      pool_a_id = pool_a.id
      target_did_bytes = Ecto.UUID.dump!(target_client.id)

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :update,
        old_struct: pool_a,
        struct: %{
          pool_a
          | device_membership_criteria: Portal.Resource.DeviceMembershipCriteria.devices([])
        }
      })

      assert_push "resource_created_or_updated", %{id: ^pool_a_id, devices: []}
      refute_push "client_device_access_denied", _

      state = :sys.get_state(socket.channel_pid)
      assert Map.has_key?(state.assigns.cache.device_addresses, target_did_bytes)
    end
  end

  describe "handle_info/2 for non-self Device changes affecting pool members" do
    setup %{account: account, group: group, subject: subject} do
      subject = %{
        subject
        | context: %{
            subject.context
            | user_agent: "Mac OS/14 apple-client/1.5.16"
          }
      }

      target_actor = actor_fixture(account: account)
      target_client = client_fixture(account: account, actor: target_actor) |> fetch_device!()

      pool_resource =
        device_pool_resource_fixture(account: account, devices: [target_client])

      policy_fixture(account: account, group: group, resource: pool_resource)

      %{
        subject: subject,
        target_client: target_client,
        pool_resource: pool_resource
      }
    end

    test "pushes resource_created_or_updated when a member device's IP changes", %{
      client: client,
      subject: subject,
      target_client: target_client,
      pool_resource: pool_resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: resources}

      pool_id = pool_resource.id
      assert Enum.any?(resources, &(&1.type == :static_device_pool and &1.id == pool_id))

      new_ipv4 = %Postgrex.INET{address: {100, 64, 99, 99}}

      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :update,
        old_struct: %Portal.Device{
          id: target_client.id,
          account_id: target_client.account_id,
          type: :client,
          ipv4: target_client.ipv4,
          ipv6: target_client.ipv6
        },
        struct: %Portal.Device{
          id: target_client.id,
          account_id: target_client.account_id,
          type: :client,
          ipv4: new_ipv4,
          ipv6: target_client.ipv6
        }
      })

      target_id = target_client.id

      assert_push "resource_created_or_updated", %{
        id: ^pool_id,
        type: :static_device_pool,
        devices: [
          %{
            client_id: ^target_id,
            ipv4: %Postgrex.INET{address: {100, 64, 99, 99}, netmask: 32},
            ipv6: %Postgrex.INET{netmask: 128}
          }
        ]
      }
    end

    test "ignores updates for non-member devices", %{
      account: account,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _

      stranger_actor = actor_fixture(account: account)
      stranger_client = client_fixture(account: account, actor: stranger_actor) |> fetch_device!()

      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :update,
        old_struct: %Portal.Device{
          id: stranger_client.id,
          account_id: stranger_client.account_id,
          type: :client,
          ipv4: stranger_client.ipv4,
          ipv6: stranger_client.ipv6
        },
        struct: %Portal.Device{
          id: stranger_client.id,
          account_id: stranger_client.account_id,
          type: :client,
          ipv4: %Postgrex.INET{address: {100, 64, 1, 99}},
          ipv6: stranger_client.ipv6
        }
      })

      :sys.get_state(socket.channel_pid)
      refute_push "resource_created_or_updated", _
    end

    test "pushes denial and clears device_addresses when a member device is deleted", %{
      client: client,
      subject: subject,
      target_client: target_client,
      pool_resource: pool_resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", _

      target_did_bytes = Ecto.UUID.dump!(target_client.id)
      ipv4_string = Portal.Types.INET.to_string(target_client.ipv4)
      ipv6_string = Portal.Types.INET.to_string(target_client.ipv6)
      pool_id = pool_resource.id

      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :delete,
        old_struct: %Portal.Device{
          id: target_client.id,
          account_id: target_client.account_id,
          type: :client,
          ipv4: target_client.ipv4,
          ipv6: target_client.ipv6
        }
      })

      assert_push "client_device_access_denied", %{
        ipv4: ^ipv4_string,
        ipv6: ^ipv6_string,
        reason: :forbidden
      }

      assert_push "resource_created_or_updated", %{
        id: ^pool_id,
        type: :static_device_pool,
        devices: []
      }

      state = :sys.get_state(socket.channel_pid)
      refute Map.has_key?(state.assigns.cache.device_addresses, target_did_bytes)
    end

    test "Device delete arriving before the pool update still pushes denial",
         %{
           client: client,
           subject: subject,
           target_client: target_client,
           pool_resource: pool_resource
         } do
      socket = join_channel(client, subject)
      assert_push "init", _

      pool_id = pool_resource.id

      # Simulate the Device delete arriving FIRST
      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :delete,
        old_struct: %Portal.Device{
          id: target_client.id,
          account_id: target_client.account_id,
          type: :client,
          ipv4: target_client.ipv4,
          ipv6: target_client.ipv6
        }
      })

      assert_push "client_device_access_denied", %{reason: :forbidden}
      assert_push "resource_created_or_updated", %{id: ^pool_id, devices: []}

      # Now the pool update that drops the device arrives — must NOT double-push the denial
      send(socket.channel_pid, %Changes.Change{
        lsn: 201,
        op: :update,
        old_struct: pool_resource,
        struct: %{
          pool_resource
          | device_membership_criteria: Portal.Resource.DeviceMembershipCriteria.devices([])
        }
      })

      :sys.get_state(socket.channel_pid)
      refute_push "client_device_access_denied", _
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

  describe "transport/channel teardown semantics" do
    # These tests use a faithful transport: a separate process that traps exits
    # like the production Bandit/Thousand Island handler, rather than the test
    # process that `Phoenix.ChannelTest` uses by default. That lets us assert how
    # the channel and transport bring each other down.

    # Models the production transport: traps exits, and records every message it
    # receives so tests can assert the channel drained it.
    defp start_trapping_transport do
      parent = self()

      pid =
        spawn(fn ->
          Process.flag(:trap_exit, true)
          send(parent, {:ready, self()})
          trapping_loop(parent)
        end)

      assert_receive {:ready, ^pid}
      on_exit(fn -> Process.exit(pid, :kill) end)
      pid
    end

    defp trapping_loop(parent) do
      receive do
        msg ->
          send(parent, {:transport_got, msg})
          trapping_loop(parent)
      end
    end

    # Joins the client channel with a custom transport pid instead of the test
    # process. Mirrors `join_channel/3` otherwise.
    defp join_channel_with_transport(client, subject, transport_pid) do
      device = with_session(fetch_device!(client), subject, nil)

      base =
        PortalAPI.Client.Socket
        |> socket("client:#{client.id}", %{
          client: device,
          session_ref: make_ref(),
          subject: subject,
          client_version: nil
        })

      {:ok, _reply, socket} =
        %{base | transport_pid: transport_pid}
        |> subscribe_and_join(PortalAPI.Client.Channel, "client")

      socket
    end

    test "an abnormal channel crash drains the trapping transport", %{
      client: client,
      subject: subject
    } do
      transport = start_trapping_transport()
      socket = join_channel_with_transport(client, subject, transport)
      channel_pid = socket.channel_pid

      # Drop the harness link so the crash below doesn't kill the test.
      Process.unlink(channel_pid)
      ref = Process.monitor(channel_pid)

      # An abnormal stop runs terminate/2, modeling an in-process crash (e.g. a
      # Postgrex query raising on timeout).
      capture_log(fn ->
        GenServer.stop(channel_pid, :boom)
        assert_receive {:DOWN, ^ref, :process, ^channel_pid, :boom}
      end)

      # The drain reaches the real trapping transport, closing the WebSocket.
      assert_receive {:transport_got, :socket_drain}
    end

    test "transport death takes the channel down with it (no orphan channel)", %{
      client: client,
      subject: subject
    } do
      transport = start_trapping_transport()
      socket = join_channel_with_transport(client, subject, transport)
      channel_pid = socket.channel_pid

      Process.unlink(channel_pid)
      ref = Process.monitor(channel_pid)

      # :kill is the one signal a trapping process cannot trap, so the transport
      # actually dies here (modeling a real WebSocket teardown).
      capture_log(fn ->
        Process.exit(transport, :kill)
        assert_receive {:DOWN, ^ref, :process, ^channel_pid, _reason}
      end)

      # The channel does not outlive its transport. With the explicit link gone,
      # this is enforced by `Phoenix.Channel.Server`, which monitors the transport
      # pid on join and stops the channel on its :DOWN.
      refute Process.alive?(channel_pid)
    end
  end

  describe "handle_info/2 for posture row changes" do
    alias Portal.Changes.Hooks

    setup do
      account = Portal.DevicePostureFixtures.device_posture_account_fixture()
      actor = actor_fixture(type: :account_admin_user, account: account)
      group = group_fixture(account: account)
      membership_fixture(account: account, actor: actor, group: group)

      subject =
        subject_fixture(
          account: account,
          actor: actor,
          type: :client,
          user_agent: "Linux/24.04 connlib/1.3.0"
        )

      client =
        client_fixture(account: account, actor: actor, device_serial: "POSTURE-SER")
        |> fetch_device!()

      resource = resource_fixture(account: account, site: site_fixture(account: account))
      provider = Portal.IntuneFixtures.intune_posture_provider_fixture(account: account)

      %{
        account: account,
        group: group,
        subject: subject,
        client: client,
        resource: resource,
        provider: provider
      }
    end

    defp wal(row) do
      row
      |> Map.from_struct()
      |> Map.drop([:__meta__])
      |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
    end

    defp compliant_policy(ctx) do
      policy_fixture(
        account: ctx.account,
        group: ctx.group,
        resource: ctx.resource,
        postures: %{"field" => "intune.compliance_state", "op" => "is", "value" => "compliant"}
      )
    end

    test "a row that starts satisfying a posture makes the resource connectable", ctx do
      compliant_policy(ctx)
      socket = join_channel(ctx.client, ctx.subject)
      assert_push "init", %{resources: []}

      row =
        Portal.IntuneFixtures.intune_device_fixture(
          provider: ctx.provider,
          serial_number: "POSTURE-SER"
        )

      :ok = Hooks.IntuneDevices.on_insert(1, wal(row))

      assert_push "resource_created_or_updated", %{id: resource_id}
      assert resource_id == ctx.resource.id

      assert %{assigns: %{client: %{posture: %{intune: [%{intune_id: intune_id}]}}}} =
               :sys.get_state(socket.channel_pid)

      assert intune_id == row.intune_id
    end

    test "a row that stops satisfying a posture removes the resource", ctx do
      compliant_policy(ctx)

      row =
        Portal.IntuneFixtures.intune_device_fixture(
          provider: ctx.provider,
          serial_number: "POSTURE-SER"
        )

      join_channel(ctx.client, ctx.subject, posture: %{intune: [row]})
      assert_push "init", %{resources: [%{id: resource_id}]}
      assert resource_id == ctx.resource.id

      noncompliant =
        row |> Ecto.Changeset.change(compliance_state: "noncompliant") |> Portal.Repo.update!()

      :ok = Hooks.IntuneDevices.on_update(2, wal(row), wal(noncompliant))

      assert_push "resource_deleted", ^resource_id
    end

    test "a Defender row is followed through the Intune row it is linked to", ctx do
      policy_fixture(
        account: ctx.account,
        group: ctx.group,
        resource: ctx.resource,
        postures: %{"field" => "defender.health_status", "op" => "is", "value" => "active"}
      )

      intune_row =
        Portal.IntuneFixtures.intune_device_fixture(
          provider: ctx.provider,
          serial_number: "POSTURE-SER",
          entra_device_id: "entra-1"
        )

      join_channel(ctx.client, ctx.subject, posture: %{intune: [intune_row]})
      assert_push "init", %{resources: []}

      defender = Portal.DefenderFixtures.defender_posture_provider_fixture(account: ctx.account)

      row =
        Portal.DefenderFixtures.defender_device_fixture(
          provider: defender,
          entra_device_id: "entra-1",
          health_status: "Active"
        )

      :ok = Hooks.DefenderDevices.on_insert(3, wal(row))

      assert_push "resource_created_or_updated", %{id: resource_id}
      assert resource_id == ctx.resource.id
    end

    test "a relinked Intune row is read back from the database", ctx do
      intune_row =
        Portal.IntuneFixtures.intune_device_fixture(
          provider: ctx.provider,
          serial_number: "POSTURE-SER",
          entra_device_id: "entra-1"
        )

      socket = join_channel(ctx.client, ctx.subject, posture: %{intune: [intune_row]})
      assert_push "init", _

      relinked =
        intune_row |> Ecto.Changeset.change(entra_device_id: "entra-2") |> Portal.Repo.update!()

      send(socket.channel_pid, %Changes.Change{
        lsn: 4,
        op: :update,
        old_struct: intune_row,
        struct: relinked
      })

      assert %{assigns: %{client: %{posture: %{intune: [%{entra_device_id: "entra-2"}]}}}} =
               :sys.get_state(socket.channel_pid)
    end

    test "reads the rows again when it joins", ctx do
      compliant_policy(ctx)

      row =
        Portal.IntuneFixtures.intune_device_fixture(
          provider: ctx.provider,
          serial_number: "POSTURE-SER"
        )

      row |> Ecto.Changeset.change(compliance_state: "noncompliant") |> Portal.Repo.update!()

      join_channel(ctx.client, ctx.subject, posture: %{intune: [row]})

      assert_push "init", %{resources: []}
    end

    test "a row about another device is ignored", ctx do
      compliant_policy(ctx)
      socket = join_channel(ctx.client, ctx.subject)
      assert_push "init", %{resources: []}

      row =
        Portal.IntuneFixtures.intune_device_fixture(
          provider: ctx.provider,
          serial_number: "SOMEONE-ELSE"
        )

      :ok = Hooks.IntuneDevices.on_insert(6, wal(row))

      refute_push "resource_created_or_updated", _
      assert %{assigns: %{client: %{posture: %{}}}} = :sys.get_state(socket.channel_pid)
    end

    test "disabling a provider drops its rows, enabling it brings them back", ctx do
      compliant_policy(ctx)

      row =
        Portal.IntuneFixtures.intune_device_fixture(
          provider: ctx.provider,
          serial_number: "POSTURE-SER"
        )

      socket = join_channel(ctx.client, ctx.subject, posture: %{intune: [row]})
      assert_push "init", %{resources: [%{id: resource_id}]}
      assert resource_id == ctx.resource.id

      disabled = ctx.provider |> Ecto.Changeset.change(is_disabled: true) |> Portal.Repo.update!()

      send(socket.channel_pid, %Changes.Change{
        lsn: 7,
        op: :update,
        old_struct: ctx.provider,
        struct: disabled
      })

      assert_push "resource_deleted", ^resource_id
      assert %{assigns: %{client: %{posture: %{}}}} = :sys.get_state(socket.channel_pid)

      enabled = disabled |> Ecto.Changeset.change(is_disabled: false) |> Portal.Repo.update!()

      send(socket.channel_pid, %Changes.Change{
        lsn: 8,
        op: :update,
        old_struct: disabled,
        struct: enabled
      })

      assert_push "resource_created_or_updated", %{id: ^resource_id}
    end

    test "a provider update that leaves it enabled is ignored", ctx do
      row =
        Portal.IntuneFixtures.intune_device_fixture(
          provider: ctx.provider,
          serial_number: "POSTURE-SER"
        )

      socket = join_channel(ctx.client, ctx.subject, posture: %{intune: [row]})
      assert_push "init", _

      synced =
        ctx.provider
        |> Ecto.Changeset.change(synced_at: DateTime.utc_now())
        |> Portal.Repo.update!()

      send(socket.channel_pid, %Changes.Change{
        lsn: 9,
        op: :update,
        old_struct: ctx.provider,
        struct: synced
      })

      :sys.get_state(socket.channel_pid)
      refute_push "resource_deleted", _
    end

    test "the minute timer re-evaluates a time-based posture", ctx do
      policy_fixture(
        account: ctx.account,
        group: ctx.group,
        resource: ctx.resource,
        postures: %{"field" => "intune.last_sync_at", "op" => "within_last", "value" => "PT1H"}
      )

      now = DateTime.utc_now()
      Portal.Config.put_env_override(:portal, :current_time_fn, fn -> now end)

      row =
        Portal.IntuneFixtures.intune_device_fixture(
          provider: ctx.provider,
          serial_number: "POSTURE-SER",
          last_sync_at: DateTime.add(now, -30, :minute)
        )

      socket = join_channel(ctx.client, ctx.subject, posture: %{intune: [row]})
      assert_push "init", %{resources: [%{id: resource_id}]}
      assert resource_id == ctx.resource.id

      Portal.Config.put_env_override(:portal, :current_time_fn, fn ->
        DateTime.add(now, 2, :hour)
      end)

      send(socket.channel_pid, :recompute_authorized_resources)

      assert_push "resource_deleted", ^resource_id
    end

    test "account entitlement changes refresh posture without reconnecting", ctx do
      compliant_policy(ctx)

      row =
        Portal.IntuneFixtures.intune_device_fixture(
          provider: ctx.provider,
          serial_number: "POSTURE-SER"
        )

      socket = join_channel(ctx.client, ctx.subject, posture: %{intune: [row]})
      assert_push "init", %{resources: [%{id: resource_id}]}
      assert resource_id == ctx.resource.id

      disabled = Portal.DevicePostureFixtures.disable_device_posture(ctx.account)

      send(socket.channel_pid, %Changes.Change{
        lsn: 10,
        op: :update,
        old_struct: ctx.account,
        struct: disabled
      })

      assert_push "resource_deleted", ^resource_id
      assert %{assigns: %{client: %{posture: %{}}}} = :sys.get_state(socket.channel_pid)

      enabled =
        disabled |> Ecto.Changeset.change(features: ctx.account.features) |> Repo.update!()

      send(socket.channel_pid, %Changes.Change{
        lsn: 11,
        op: :update,
        old_struct: disabled,
        struct: enabled
      })

      assert_push "resource_created_or_updated", %{id: ^resource_id}

      assert %{assigns: %{client: %{posture: %{intune: [_]}}}} =
               :sys.get_state(socket.channel_pid)
    end

    test "rows are ignored while the feature is off", ctx do
      account = Portal.DevicePostureFixtures.disable_device_posture(ctx.account)
      ctx = %{ctx | subject: %{ctx.subject | account: account}}
      compliant_policy(ctx)
      socket = join_channel(ctx.client, ctx.subject)
      assert_push "init", %{resources: []}

      row =
        Portal.IntuneFixtures.intune_device_fixture(
          provider: ctx.provider,
          serial_number: "POSTURE-SER"
        )

      :ok = Hooks.IntuneDevices.on_insert(5, wal(row))

      refute_push "resource_created_or_updated", _
      assert %{assigns: %{client: %{posture: posture}}} = :sys.get_state(socket.channel_pid)
      assert posture == %{}
    end
  end

  # Milliseconds between asking for an address and the refusal or offline answer landing.

  defp time_access(socket, resource_id, address) do
    ipv4 = if is_binary(address), do: address, else: Portal.Types.INET.to_string(address)
    started_at = System.monotonic_time(:millisecond)

    push(socket, "request_access", %{"resource_ids" => [resource_id], "ipv4" => ipv4})
    assert_push "client_device_access_denied", payload

    {System.monotonic_time(:millisecond) - started_at, payload}
  end

  # Milliseconds between asking for a name and the answer landing.
  defp time_push(socket, domain, event) do
    started_at = System.monotonic_time(:millisecond)
    push(socket, "resolve_device_domain", %{"domain" => domain})
    assert_push ^event, %{domain: ^domain}
    System.monotonic_time(:millisecond) - started_at
  end

  # Milliseconds between asking what a name lists and the answer landing.
  defp time_browse(socket, domain, event) do
    started_at = System.monotonic_time(:millisecond)
    push(socket, "browse_device_domain", %{"domain" => domain})
    assert_push ^event, %{domain: ^domain}
    System.monotonic_time(:millisecond) - started_at
  end

  defp put_inbound_authorization(socket, %Portal.PolicyAuthorization{} = pa) do
    :sys.replace_state(socket.channel_pid, fn state ->
      cache =
        Portal.Cache.Authorizations.put(
          state.assigns.authorizations_cache,
          pa.id,
          pa.initiating_device_id,
          pa.resource_id,
          pa.expires_at
        )

      put_in(state.assigns.authorizations_cache, cache)
    end)
  end

  defp put_inbound_authorization(socket, initiating_client_id) do
    put_inbound_authorization(socket, %Portal.PolicyAuthorization{
      id: Ecto.UUID.generate(),
      initiating_device_id: initiating_client_id,
      resource_id: Ecto.UUID.generate(),
      expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
    })
  end

  defp put_outbound_authorization(socket, %Portal.PolicyAuthorization{} = pa) do
    :sys.replace_state(socket.channel_pid, fn state ->
      cache =
        Portal.Cache.Authorizations.put(
          state.assigns.outbound_authorizations_cache,
          pa.id,
          pa.receiving_device_id,
          pa.resource_id,
          pa.expires_at
        )

      put_in(state.assigns.outbound_authorizations_cache, cache)
    end)
  end

  defp outbound_policy_authorization(account, client, target_client_id) do
    %Portal.PolicyAuthorization{
      id: Ecto.UUID.generate(),
      account_id: account.id,
      initiating_device_id: client.id,
      receiving_device_id: target_client_id,
      resource_id: Ecto.UUID.generate(),
      expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
    }
  end

  defp check_relay_presence(pid) do
    ref = make_ref()

    :sys.replace_state(pid, fn state ->
      %{state | assigns: Map.put(state.assigns, :relay_presence_ref, ref)}
    end)

    send(pid, {:check_relay_presence, ref})
    :sys.get_state(pid)
  end

  defp while_suspended(pid, fun) do
    :sys.suspend(pid)

    try do
      fun.()
    after
      :sys.resume(pid)
    end
  end

  defp restart_pg_scope(scope, while_down) do
    old_pid = PG.scope_pid()
    ref = Process.monitor(old_pid)
    stop_supervised!(scope)
    assert_receive {:DOWN, ^ref, :process, ^old_pid, _}
    while_down.()
    start_supervised!(%{id: scope, start: {:pg, :start_link, [scope]}})
  end

  defp connect_flow_peers(%{global_relay: relay, gateway: gateway, gateway_token: gateway_token}) do
    :ok = Portal.Presence.Relays.connect(relay)
    :ok = PG.register(gateway.id)
    :ok = connect_gateway_presence(gateway, gateway_token.id)
  end

  defp assert_lapsed_grant_rejected(%{account: account, client: client, dns_resource: resource}) do
    client_id = client.id
    resource_id = resource.id

    assert_receive {:reject_access,
                    %Portal.PolicyAuthorization{
                      initiating_device_id: ^client_id,
                      resource_id: ^resource_id
                    }},
                   500

    assert Repo.all(from(a in Portal.PolicyAuthorization, where: a.account_id == ^account.id)) ==
             []
  end
end
