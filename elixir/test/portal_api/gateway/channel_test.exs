defmodule PortalAPI.Gateway.ChannelTest do
  use PortalAPI.ChannelCase, async: true
  alias Portal.Cache
  alias Portal.Changes
  alias Portal.PG
  alias Portal.Replication.Decoder.Messages.Begin
  import Portal.Cache.Cacheable, only: [to_cache: 1]
  import Portal.SchemaHelpers, only: [struct_from_params: 2]
  import ExUnit.CaptureLog

  @test_user_agent "macOS/14.0 apple-client/1.3.0"

  import Portal.AccountFixtures
  import Portal.ActorFixtures
  import Portal.DeviceFixtures
  import Portal.GroupFixtures
  import Portal.MembershipFixtures
  import Portal.MetricsFixtures
  import Portal.PolicyAuthorizationFixtures
  import Portal.PolicyFixtures
  import Portal.RelayFixtures
  import Portal.ResourceFixtures
  import Portal.SiteFixtures
  import Portal.SubjectFixtures
  import Portal.TokenFixtures

  defp join_channel(gateway, site, token, opts \\ []) do
    device = with_session(fetch_device!(gateway), token, opts)
    channel = Keyword.get(opts, :channel, PortalAPI.Gateway.Channel)

    socket_module =
      case channel do
        PortalAPI.Gateway.V3.Channel -> PortalAPI.Gateway.V3.Socket
        PortalAPI.Gateway.V2.Channel -> PortalAPI.Gateway.V2.Socket
        PortalAPI.Gateway.Channel -> PortalAPI.Gateway.Socket
      end

    {:ok, _reply, socket} =
      socket_module
      |> socket("gateway:#{gateway.id}", %{
        token_id: token.id,
        gateway: device,
        site: site,
        previous_public_key: Keyword.get(opts, :previous_public_key),
        session_ref: Keyword.get_lazy(opts, :session_ref, fn -> make_ref() end),
        opentelemetry_ctx: OpenTelemetry.Ctx.new(),
        opentelemetry_span_ctx: OpenTelemetry.Tracer.start_span("test")
      })
      |> subscribe_and_join(channel, "gateway")

    socket
  end

  # The `:authorize` request of a client that derives preshared keys.
  defp derived_psk_request(
         account,
         actor,
         group,
         client,
         subject,
         resource,
         gateway,
         psk_public_key
       ) do
    policy_authorization =
      policy_authorization_fixture(
        account: account,
        actor: actor,
        client: client,
        resource: resource,
        gateway: gateway,
        group: group
      )

    %{
      initiator: %{
        id: client.id,
        name: client.name,
        slug: client.slug,
        public_key: generate_public_key(),
        ipv4: client.ipv4,
        ipv6: client.ipv6,
        user_agent: @test_user_agent
      },
      subject: PortalAPI.Gateway.Views.Subject.render(subject),
      resource: to_cache(resource),
      policy_authorization_id: policy_authorization.id,
      expires_at: DateTime.add(DateTime.utc_now(), 30, :second),
      initiator_derives_psk: true,
      psk_public_key: psk_public_key,
      preshared_key: nil,
      ice_credentials: %{
        initiator: %{username: "A", password: "B"},
        receiver: %{username: "C", password: "D"}
      },
      responder_token: "TOKEN",
      initiator_iceless_capable: false
    }
  end

  # Joins the gateway channel with a custom transport pid instead of the test
  # process, so the channel's `Process.link(transport_pid)` targets our fake
  # trapping transport. Mirrors `join_channel/4` otherwise.
  defp join_channel_with_transport(gateway, site, token, transport_pid) do
    device = with_session(fetch_device!(gateway), token, [])

    base =
      PortalAPI.Gateway.Socket
      |> socket("gateway:#{gateway.id}", %{
        token_id: token.id,
        gateway: device,
        site: site,
        session_ref: make_ref(),
        opentelemetry_ctx: OpenTelemetry.Ctx.new(),
        opentelemetry_span_ctx: OpenTelemetry.Tracer.start_span("test")
      })

    {:ok, _reply, socket} =
      %{base | transport_pid: transport_pid}
      |> subscribe_and_join(PortalAPI.Gateway.Channel, "gateway")

    socket
  end

  # Models the production transport: traps exits, and records every message it
  # receives so tests can assert the channel drained it.
  defp start_trapping_transport do
    parent = self()

    pid =
      spawn(fn ->
        Process.flag(:trap_exit, true)
        send(parent, {:ready, self()})
        trapping_transport_loop(parent)
      end)

    assert_receive {:ready, ^pid}
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  defp trapping_transport_loop(parent) do
    receive do
      msg ->
        send(parent, {:transport_got, msg})
        trapping_transport_loop(parent)
    end
  end

  # Mirrors Socket.connect's apply_session: the connection snapshot lives on
  # the Device struct.
  defp with_session(gateway, token, opts) do
    %{
      gateway
      | token_id: token.id,
        last_seen_user_agent: "Firezone-Gateway/1.3.0",
        last_seen_version: Keyword.get(opts, :version, gateway.last_seen_version || "1.3.0"),
        last_seen_at: DateTime.utc_now()
    }
  end

  # Mirrors what Portal.Changes.Hooks.Devices builds from a WAL row: the
  # latest-session columns still hold what the last flush persisted, and virtual
  # fields and associations are not in the row at all.
  defp broadcast_struct(gateway) do
    Portal.SchemaHelpers.struct_from_params(
      Portal.Device,
      Map.from_struct(%{gateway | public_key: nil, token_id: nil, last_seen_version: nil})
    )
  end

  defp initiator(client, public_key, user_agent) do
    client
    |> Map.take([
      :id,
      :name,
      :slug,
      :ipv4,
      :ipv6,
      :device_serial,
      :device_uuid,
      :firebase_installation_id,
      :identifier_for_vendor
    ])
    |> Map.merge(%{public_key: public_key, user_agent: user_agent})
  end

  defp send_authorize(socket, client, subject, resource, policy_authorization_id) do
    expires_at = DateTime.add(DateTime.utc_now(), 30, :second)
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
         policy_authorization_id: policy_authorization_id,
         expires_at: expires_at,
         ice_credentials: ice_credentials,
         preshared_key: preshared_key,
         initiator_iceless_capable: false,
         responder_token: nil
       }}
    )

    %{
      expires_at: expires_at,
      preshared_key: preshared_key,
      public_key: public_key,
      ice_credentials: ice_credentials
    }
  end

  setup do
    start_supervised!(
      {Portal.Queue,
       Keyword.merge(PortalAPI.Gateway.Socket.gateway_session_queue_opts(),
         callers: [self()],
         flush_on_terminate: false
       )}
    )

    account = account_fixture()
    actor = actor_fixture(type: :account_admin_user, account: account)
    group = group_fixture(account: account)
    membership = membership_fixture(account: account, actor: actor, group: group)

    subject = subject_fixture(account: account, actor: actor, type: :client)
    client_record = client_fixture(account: account, actor: actor)
    client = fetch_device!(client_record)

    site = site_fixture(account: account)
    gateway_record = gateway_fixture(account: account, site: site)
    gateway = fetch_device!(gateway_record)

    resource =
      dns_resource_fixture(
        account: account,
        site: site
      )

    policy = policy_fixture(account: account, group: group, resource: resource)

    token = gateway_token_fixture(site: site, account: account)

    relay = relay_fixture()
    global_relay = relay_fixture()

    %{
      account: account,
      actor: actor,
      group: group,
      membership: membership,
      subject: subject,
      client: client,
      site: site,
      gateway: gateway,
      resource: resource,
      policy: policy,
      relay: relay,
      global_relay: global_relay,
      token: token
    }
  end

  describe "public_key_changed" do
    test "tells the clients of a gateway that joins with a new key", %{
      account: account,
      client: client,
      gateway: gateway,
      site: site,
      token: token
    } do
      policy_authorization_fixture(account: account, client: client, gateway: gateway)
      :ok = PG.join(client.id)

      join_channel(gateway, site, token, previous_public_key: generate_public_key())
      assert_push "init", _init_payload

      gateway_id = gateway.id
      public_key = gateway.public_key
      assert_receive {:public_key_changed, :gateway, ^gateway_id, ^public_key}
    end

    test "pushes the new key of a client", %{
      client: client,
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token, version: "1.6.5")
      assert_push "init", _init_payload
      public_key = generate_public_key()

      send(socket.channel_pid, {:public_key_changed, :client, client.id, public_key})

      assert_push "public_key_changed", payload
      assert payload == %{client_id: client.id, public_key: public_key}
    end

    test "pushes nothing to gateways that do not understand it", %{
      client: client,
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token, version: "1.6.4")
      assert_push "init", _init_payload

      send(
        socket.channel_pid,
        {:public_key_changed, :client, client.id, generate_public_key()}
      )

      refute_push "public_key_changed", _payload
    end
  end

  describe "join/3" do
    test "applies a change that commits while it loads its state", %{
      account: account,
      actor: actor,
      client: client,
      resource: resource,
      gateway: gateway,
      site: site,
      token: token,
      group: group
    } do
      pa =
        policy_authorization_fixture(
          account: account,
          actor: actor,
          client: client,
          resource: resource,
          gateway: gateway,
          group: group
        )

      after_query("policy_authorizations", gateway.id, fn ->
        Repo.delete!(pa)

        :ok =
          Changes.Hooks.PolicyAuthorizations.on_delete(1, %{
            "id" => pa.id,
            "account_id" => account.id,
            "initiating_device_id" => client.id,
            "receiving_device_id" => gateway.id,
            "resource_id" => resource.id
          })
      end)

      join_channel(gateway, site, token)
      assert_push "init", %{authorizations: [_authorization]}

      assert_push "reject_access", %{client_id: client_id, resource_id: resource_id}
      assert client_id == client.id
      assert resource_id == resource.id
    end

    test "tracks presence after join", %{
      account: account,
      gateway: gateway,
      site: site,
      token: token
    } do
      join_channel(gateway, site, token)
      assert_push "init", _init_payload

      presence = Portal.Presence.Devices.Account.list(account.id)

      assert %{metas: [%{online_at: online_at, phx_ref: _ref}]} = Map.fetch!(presence, gateway.id)
      assert is_number(online_at)
    end

    test "tracks presence in its site when the gateway's site is not loaded", %{
      account: account,
      gateway: gateway,
      site: site,
      token: token
    } do
      unloaded = Portal.Repo.get_by!(Portal.Device, account_id: account.id, id: gateway.id)

      join_channel(unloaded, site, token)
      assert_push "init", _init_payload

      assert %{metas: [%{site_ids: site_ids}]} =
               Map.fetch!(Portal.Presence.Devices.Account.list(account.id), gateway.id)

      assert site_ids == [site.id]

      assert {:ok, _gateway} =
               Portal.Presence.Devices.fetch_gateway(account.id, gateway.id, site.id)
    end

    test "after_join enqueues the session and a flush persists it", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      session_ref = make_ref()
      socket = join_channel(gateway, site, token, session_ref: session_ref)
      assert_push "init", _init_payload

      Portal.Queue.flush(:gateway_session_queue)

      persisted =
        Portal.Repo.get_by!(Portal.Device, id: gateway.id, account_id: gateway.account_id)

      assert persisted.token_id == token.id
      assert persisted.public_key == socket.assigns.gateway.public_key
      assert persisted.last_seen_user_agent == socket.assigns.gateway.last_seen_user_agent
      assert persisted.last_seen_version == socket.assigns.gateway.last_seen_version
      assert persisted.last_seen_at
    end

    test "a session the flush cannot write stays unconfirmed without a disconnect", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      session_ref = make_ref()
      gateway = %{gateway | last_seen_remote_ip_location_city: <<0xFF>>}
      socket = join_channel(gateway, site, token, session_ref: session_ref)
      assert_push "init", _init_payload

      log = capture_log(fn -> Portal.Queue.flush(:gateway_session_queue) end)
      assert log =~ "Queue gateway session on_flush crashed (1 entries)"

      assert {^session_ref, _timer_ref} =
               :sys.get_state(socket.channel_pid).assigns.session_durability

      refute_push "disconnect", _payload
      refute Portal.Repo.get_by(Portal.SessionLog, account_id: gateway.account_id)
    end

    test "an entry the database rejects does not end the other sessions in the batch", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      session_ref = make_ref()
      socket = join_channel(gateway, site, token, session_ref: session_ref)
      assert_push "init", _init_payload

      other = gateway_fixture()

      rejected = %{
        session_ref: make_ref(),
        account_id: other.account_id,
        device_id: other.id,
        token_id: nil,
        device_serial: <<0>>
      }

      queue = :gateway_session_queue
      Portal.Queue.enqueue(queue, rejected, metadata: %{timestamp: DateTime.utc_now()})

      log = capture_log(fn -> Portal.Queue.flush(queue) end)
      assert log =~ "on_flush crashed (1 entries)"

      refute :sys.get_state(socket.channel_pid).assigns.session_durability
      refute_push "disconnect", _payload

      assert Portal.Repo.get_by!(Portal.SessionLog, account_id: gateway.account_id)
      refute Portal.Repo.get_by(Portal.SessionLog, account_id: other.account_id)
    end

    test "session_durability timer is cancelled by the queue's confirm message", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      session_ref = make_ref()
      socket = join_channel(gateway, site, token, session_ref: session_ref)
      assert_push "init", _init_payload

      assert {^session_ref, _timer_ref} =
               :sys.get_state(socket.channel_pid).assigns.session_durability

      Portal.Queue.flush(:gateway_session_queue)

      refute :sys.get_state(socket.channel_pid).assigns.session_durability
    end

    # These tests inject a separate trapping process as the transport, because
    # `Phoenix.ChannelTest` otherwise makes the test process the transport and
    # links the channel to it.

    test "an abnormal channel crash drains the trapping transport", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      transport = start_trapping_transport()
      socket = join_channel_with_transport(gateway, site, token, transport)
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
      gateway: gateway,
      site: site,
      token: token
    } do
      transport = start_trapping_transport()
      socket = join_channel_with_transport(gateway, site, token, transport)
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

    test "a graceful channel stop does NOT drain the transport", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      transport = start_trapping_transport()
      socket = join_channel_with_transport(gateway, site, token, transport)
      channel_pid = socket.channel_pid

      Process.unlink(channel_pid)
      ref = Process.monitor(channel_pid)

      # A :shutdown stop already sends phx_close, which connlib treats as a clean
      # reconnect, so terminate/2 must NOT additionally drain the transport.
      GenServer.stop(channel_pid, :shutdown)
      assert_receive {:DOWN, ^ref, :process, ^channel_pid, :shutdown}

      refute_receive {:transport_got, :socket_drain}
    end

    test "disables flow log uploads in init when the flow logs API URL is unset", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      Portal.Config.put_env_override(:portal, :flow_logs_api_url, nil)

      join_channel(gateway, site, token)

      assert_push "init", %{flow_logs: flow_logs}
      assert flow_logs == %{api_url: "", upload_interval_secs: 0, upload_batch_size: 0}
    end

    test "sends init message after join", %{
      account: account,
      gateway: gateway,
      site: site,
      token: token
    } do
      join_channel(gateway, site, token)

      assert_push "init", %{
        account_slug: account_slug,
        interface: interface,
        relays: relays,
        flow_logs: %{
          api_url: "https://flow-api.firezone.dev/",
          upload_interval_secs: 60,
          upload_batch_size: 1000
        },
        config: %{
          ipv4_masquerade_enabled: true,
          ipv6_masquerade_enabled: true
        }
      }

      assert account_slug == account.slug
      assert relays == []

      assert interface == %{
               ipv4: gateway.ipv4,
               ipv6: gateway.ipv6
             }
    end

    test "sends no metrics config on older channels", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      metrics_rule_fixture()
      socket = join_channel(gateway, site, token, channel: PortalAPI.Gateway.V2.Channel)

      assert_push "init", init
      refute Map.has_key?(init, :metrics)
      refute_push "metrics_config", _payload

      send(socket.channel_pid, :refresh_metrics_token)
      refute_push "metrics_config", _payload
    end

    test "sends no metrics token without an ingest URL", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      metrics_rule_fixture()
      socket = join_channel(gateway, site, token, channel: PortalAPI.Gateway.V3.Channel)
      assert_push "init", _init_payload
      assert_push "metrics_config", %{endpoint: nil, token: nil, patterns: []}

      send(socket.channel_pid, :refresh_metrics_token)
      assert_push "metrics_config", %{endpoint: nil, token: nil, patterns: []}
    end

    test "sends no metrics token while no rule matches the gateway", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      Portal.Config.put_env_override(
        :portal,
        :otlp_metrics_ingest_url,
        "https://otlp.example.com/v1/metrics"
      )

      metrics_rule_fixture(match: %{"device_type" => "client"})
      socket = join_channel(gateway, site, token, channel: PortalAPI.Gateway.V3.Channel)
      assert_push "init", init
      refute Map.has_key?(init, :metrics)
      assert_push "metrics_config", %{token: nil, export_interval_secs: 60, patterns: []}

      send(socket.channel_pid, :refresh_metrics_token)
      assert_push "metrics_config", %{token: nil, patterns: []}
    end

    test "sends a metrics token after init and refreshes it", %{
      account: account,
      gateway: gateway,
      site: site,
      token: token
    } do
      Portal.Config.put_env_override(
        :portal,
        :otlp_metrics_ingest_url,
        "https://otlp.example.com/v1/metrics"
      )

      metrics_rule_fixture(match: %{"account_id" => account.id}, patterns: ["b"])
      socket = join_channel(gateway, site, token, channel: PortalAPI.Gateway.V3.Channel)

      assert_push "init", _init_payload

      assert_push "metrics_config", %{
        endpoint: "https://otlp.example.com/v1/metrics",
        export_interval_secs: 60,
        patterns: ["b"],
        token: metrics_token
      }

      claims = JOSE.JWT.peek_payload(metrics_token).fields
      assert claims["account_id"] == account.id
      assert claims["account_slug"] == account.slug
      assert claims["device_id"] == gateway.id
      assert claims["device_type"] == "gateway"
      assert claims["device_version"] == fetch_device!(gateway).last_seen_version
      assert claims["metrics"] == ["b"]

      plan = account |> Portal.Billing.plan_type() |> Atom.to_string()
      metrics_rule_fixture(match: %{"plan" => plan}, patterns: ["a"])
      send(socket.channel_pid, :refresh_metrics_token)

      assert_push "metrics_config", %{patterns: ["a", "b"], token: metrics_token}
      assert JOSE.JWT.peek_payload(metrics_token).fields["metrics"] == ["a", "b"]
    end

    test "labels the gateway only while a rule targets it", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      Portal.Config.put_env_override(
        :portal,
        :otlp_metrics_ingest_url,
        "https://otlp.example.com/v1/metrics"
      )

      metrics_rule_fixture(match: %{"device_type" => "gateway"}, export_interval_secs: 30)
      socket = join_channel(gateway, site, token, channel: PortalAPI.Gateway.V3.Channel)

      assert_push "init", _init_payload

      assert_push "metrics_config", %{
        export_interval_secs: 30,
        patterns: ["*"],
        token: metrics_token
      }

      refute Map.has_key?(JOSE.JWT.peek_payload(metrics_token).fields, "label_devices")

      metrics_rule_fixture(match: %{"device_id" => gateway.id}, patterns: ["a"])
      send(socket.channel_pid, :refresh_metrics_token)

      assert_push "metrics_config", %{patterns: ["*", "a"], token: metrics_token}
      claims = JOSE.JWT.peek_payload(metrics_token).fields
      assert claims["label_devices"] == true
      refute Map.has_key?(claims, "actor_id")
    end

    test "pushes the metrics config when a rule that matched or matches the gateway changes", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      Portal.Config.put_env_override(
        :portal,
        :otlp_metrics_ingest_url,
        "https://otlp.example.com/v1/metrics"
      )

      socket = join_channel(gateway, site, token, channel: PortalAPI.Gateway.V3.Channel)
      assert_push "init", _init_payload
      assert_push "metrics_config", %{token: nil}

      other = metrics_rule_fixture(match: %{"device_type" => "client"})
      lsn = System.unique_integer([:positive, :monotonic])
      send(socket.channel_pid, %Changes.Change{lsn: lsn, op: :insert, struct: other})
      refute_push "metrics_config", _payload

      rule = metrics_rule_fixture(match: %{"device_id" => gateway.id}, patterns: ["a"])
      lsn = System.unique_integer([:positive, :monotonic])
      send(socket.channel_pid, %Changes.Change{lsn: lsn, op: :insert, struct: rule})

      assert_push "metrics_config", %{token: metrics_token, patterns: ["a"]}
      assert JOSE.JWT.peek_payload(metrics_token).fields["metrics"] == ["a"]

      Repo.delete!(rule)
      lsn = System.unique_integer([:positive, :monotonic])
      send(socket.channel_pid, %Changes.Change{lsn: lsn, op: :delete, old_struct: rule})

      assert_push "metrics_config", %{token: nil, patterns: []}

      send(socket.channel_pid, %Changes.Change{lsn: lsn, op: :delete, old_struct: rule})
      refute_push "metrics_config", _payload
    end

    test "init includes inbound authorizations from the hydrated cache", %{
      account: account,
      actor: actor,
      client: client,
      resource: resource,
      gateway: gateway,
      site: site,
      token: token,
      group: group
    } do
      pa =
        policy_authorization_fixture(
          account: account,
          actor: actor,
          client: client,
          resource: resource,
          gateway: gateway,
          group: group
        )

      join_channel(gateway, site, token)

      client_id = client.id
      resource_id = resource.id
      expires_at = DateTime.to_unix(pa.expires_at, :second)

      assert_push "init", %{authorizations: [authorization]}

      assert authorization == %{
               client_id: client_id,
               resource_id: resource_id,
               expires_at: expires_at
             }
    end
  end

  describe "revoke_pair_access/3" do
    test "pushes reject_access and clears cached entries for the pair", %{
      gateway: gateway,
      site: site,
      token: token,
      client: client,
      resource: resource
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _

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

      PortalAPI.Gateway.Protocol.revoke_pair_access(gateway.id, client.id, resource.id)
      :sys.get_state(socket.channel_pid)

      assert_push "reject_access", %{client_id: client_id, resource_id: resource_id}
      assert client_id == client.id
      assert resource_id == resource.id

      refute Map.has_key?(
               :sys.get_state(socket.channel_pid).assigns.authorizations_cache,
               {Ecto.UUID.dump!(client.id), Ecto.UUID.dump!(resource.id)}
             )
    end

    test "pushes reject_access even when the pair is not cached", %{
      gateway: gateway,
      site: site,
      token: token,
      client: client,
      resource: resource
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _

      PortalAPI.Gateway.Protocol.revoke_pair_access(gateway.id, client.id, resource.id)
      :sys.get_state(socket.channel_pid)

      assert_push "reject_access", %{client_id: client_id, resource_id: resource_id}
      assert client_id == client.id
      assert resource_id == resource.id
      assert Process.alive?(socket.channel_pid)
    end
  end

  describe "handle_info/2 pg scope crash" do
    test "registers exactly once per key on join", %{
      gateway: gateway,
      site: site,
      token: token,
      pg_scope: scope
    } do
      join_channel(gateway, site, token)
      assert_push "init", _init_payload

      assert [_] = :pg.get_members(scope, gateway.id)
      assert [_] = :pg.get_members(scope, token.id)
    end

    test "re-registers with the pg scope after it crashes", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      join_channel(gateway, site, token)
      assert_push "init", _init_payload

      assert :ok = PG.deliver(gateway.id, :ping)

      # Kill the pg scope — the supervisor restarts it, wiping all group memberships
      old_pid = PG.scope_pid()
      ref = Process.monitor(old_pid)
      Process.exit(old_pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^old_pid, :killed}

      # Channel receives the same :DOWN and re-joins the restarted scope.
      wait_for(fn ->
        assert :ok = PG.deliver(gateway.id, :ping)
      end)
    end

    test "retries re-registration when the scope is still restarting", %{
      gateway: gateway,
      site: site,
      token: token,
      pg_scope: scope
    } do
      join_channel(gateway, site, token)
      assert_push "init", _init_payload

      assert :ok = PG.deliver(gateway.id, :ping)

      # Stop the scope completely so it stays down (no supervisor restarts it)
      old_pid = PG.scope_pid()
      ref = Process.monitor(old_pid)
      stop_supervised!(scope)
      assert_receive {:DOWN, ^ref, :process, ^old_pid, _}

      # Channel's :DOWN handler fires — scope is nil, schedules :reregister_pg_scope retry
      # Delivery fails while scope is down
      assert {:error, :not_found} = PG.deliver(gateway.id, :ping)

      # Start a fresh scope under the same name so the retry succeeds
      start_supervised!(%{id: scope, start: {:pg, :start_link, [scope]}})

      wait_for(fn ->
        assert :ok = PG.deliver(gateway.id, :ping)
      end)
    end

    test "disconnects on re-registration when the token no longer exists", %{
      gateway: gateway,
      site: site,
      token: token,
      pg_scope: scope
    } do
      Process.flag(:trap_exit, true)
      join_channel(gateway, site, token)
      assert_push "init", _init_payload

      old_pid = PG.scope_pid()
      ref = Process.monitor(old_pid)
      stop_supervised!(scope)
      assert_receive {:DOWN, ^ref, :process, ^old_pid, _}

      Repo.delete!(token)

      start_supervised!(%{id: scope, start: {:pg, :start_link, [scope]}})

      assert_push "disconnect", %{reason: "token_expired"}, 1000
      assert_receive :socket_drain
      assert_receive {:EXIT, _pid, :shutdown}
    end

    test "ignores :register when already registered to the current scope", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _

      # Send :register while already registered — scope pid matches, noop
      send(socket.channel_pid, :register)
      :sys.get_state(socket.channel_pid)

      assert :ok = PG.deliver(gateway.id, :ping)
    end

    test "retries :register when pg scope is not yet running", %{
      gateway: gateway,
      site: site,
      token: token,
      pg_scope: scope
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _

      # Stop the scope so PG.scope_pid() returns nil
      old_pid = PG.scope_pid()
      ref = Process.monitor(old_pid)
      stop_supervised!(scope)
      assert_receive {:DOWN, ^ref, :process, ^old_pid, _}

      # Send :register while scope is nil — triggers nil path (log + retry in 50ms)
      send(socket.channel_pid, :register)
      :sys.get_state(socket.channel_pid)

      # Start a fresh scope so the scheduled retry can succeed
      start_supervised!(%{id: scope, start: {:pg, :start_link, [scope]}})

      wait_for(fn ->
        assert :ok = PG.deliver(gateway.id, :ping)
      end)
    end
  end

  describe "handle_info/2 :reject_access" do
    # The internal `:reject_access` message carries a synthetic
    # `%Portal.PolicyAuthorization{}` so the handler can evict the cached
    # authorization by id (same path as the CDC delete handler) and push
    # `reject_access` for the pair when the authorization was still active.

    test "pushes reject_access and removes the cached authorization",
         %{
           gateway: gateway,
           site: site,
           token: token,
           client: client,
           resource: resource,
           account: account
         } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _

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

      policy_authorization = %Portal.PolicyAuthorization{
        id: pa_id,
        account_id: account.id,
        initiating_device_id: client.id,
        receiving_device_id: gateway.id,
        resource_id: resource.id,
        expires_at: expires_at
      }

      send(socket.channel_pid, {:reject_access, policy_authorization})
      :sys.get_state(socket.channel_pid)

      assert_push "reject_access", %{client_id: client_id, resource_id: resource_id}
      assert client_id == client.id
      assert resource_id == resource.id

      refute Map.has_key?(
               :sys.get_state(socket.channel_pid).assigns.authorizations_cache,
               Ecto.UUID.dump!(pa_id)
             ),
             "expected the deleted authorization to be removed from the cache"
    end

    test "ignores a delete for an authorization superseded by a newer one for the same pair",
         %{
           gateway: gateway,
           site: site,
           token: token,
           client: client,
           resource: resource,
           account: account
         } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _

      # A newer authorization (current_pa_id) supersedes an older one for the
      # same pair — last-one-wins, mirroring the data plane. A late delete of the
      # superseded authorization must NOT tear down the active flow.
      old_pa_id = Ecto.UUID.generate()
      current_pa_id = Ecto.UUID.generate()
      expires_at = DateTime.utc_now() |> DateTime.add(3600, :second)

      :sys.replace_state(socket.channel_pid, fn state ->
        cache =
          state.assigns.authorizations_cache
          |> Cache.Authorizations.put(
            old_pa_id,
            client.id,
            resource.id,
            expires_at
          )
          |> Cache.Authorizations.put(
            current_pa_id,
            client.id,
            resource.id,
            expires_at
          )

        put_in(state.assigns.authorizations_cache, cache)
      end)

      policy_authorization = %Portal.PolicyAuthorization{
        id: old_pa_id,
        account_id: account.id,
        initiating_device_id: client.id,
        receiving_device_id: gateway.id,
        resource_id: resource.id,
        expires_at: expires_at
      }

      send(socket.channel_pid, {:reject_access, policy_authorization})
      :sys.get_state(socket.channel_pid)

      refute_push "reject_access", _

      key = {Ecto.UUID.dump!(client.id), Ecto.UUID.dump!(resource.id)}

      assert {pa_id_bytes, _exp} =
               :sys.get_state(socket.channel_pid).assigns.authorizations_cache[key]

      assert pa_id_bytes == Ecto.UUID.dump!(current_pa_id)
    end

    test "does not reject when the deleted authorization is already expired (reaper)",
         %{
           gateway: gateway,
           site: site,
           token: token,
           client: client,
           resource: resource,
           account: account
         } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _

      pa_id = Ecto.UUID.generate()
      expired = DateTime.utc_now() |> DateTime.add(-60, :second)

      :sys.replace_state(socket.channel_pid, fn state ->
        cache =
          Cache.Authorizations.put(
            state.assigns.authorizations_cache,
            pa_id,
            client.id,
            resource.id,
            expired
          )

        put_in(state.assigns.authorizations_cache, cache)
      end)

      policy_authorization = %Portal.PolicyAuthorization{
        id: pa_id,
        account_id: account.id,
        initiating_device_id: client.id,
        receiving_device_id: gateway.id,
        resource_id: resource.id,
        expires_at: expired
      }

      send(socket.channel_pid, {:reject_access, policy_authorization})
      :sys.get_state(socket.channel_pid)

      refute_push "reject_access", _

      refute Map.has_key?(
               :sys.get_state(socket.channel_pid).assigns.authorizations_cache,
               Ecto.UUID.dump!(pa_id)
             )
    end

    test "when the authz is not in the cache, no push and no crash",
         %{
           gateway: gateway,
           site: site,
           token: token,
           client: client,
           resource: resource,
           account: account
         } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _

      # No cache pre-population — the channel cache is empty for this pair.
      policy_authorization = %Portal.PolicyAuthorization{
        id: Ecto.UUID.generate(),
        account_id: account.id,
        initiating_device_id: client.id,
        receiving_device_id: gateway.id,
        resource_id: resource.id,
        expires_at: DateTime.utc_now() |> DateTime.add(3600, :second)
      }

      send(socket.channel_pid, {:reject_access, policy_authorization})
      :sys.get_state(socket.channel_pid)

      refute_push "reject_access", _
      assert Process.alive?(socket.channel_pid)
    end
  end

  describe "authz durability timer" do
    # When a cached authz isn't acknowledged within the timeout by either
    # `:confirm_authz_durability` (queue flush success) or `:reject_access` (queue
    # flush failure), the receiver fail-closes: runs the same eviction path
    # used for `:reject_access`. Guards against scenarios where the queue's
    # `on_failed` never fires (node crash, OOM, hard kill, netsplit) and
    # avoids leaving a phantom authz cached on the receiver until the next
    # gateway reconnect.

    test "arms an authz durability timer when the allow message carries a policy_authorization",
         %{
           account: account,
           gateway: gateway,
           site: site,
           token: token,
           client: client,
           resource: resource,
           subject: subject
         } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _

      pa = %Portal.PolicyAuthorization{
        id: Ecto.UUID.generate(),
        account_id: account.id,
        initiating_device_id: client.id,
        receiving_device_id: gateway.id,
        resource_id: resource.id,
        policy_id: Ecto.UUID.generate(),
        expires_at: DateTime.utc_now() |> DateTime.add(3600, :second)
      }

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
           policy_authorization_id: pa.id,
           expires_at: pa.expires_at,
           ice_credentials: ice_credentials,
           preshared_key: preshared_key,
           policy_authorization: pa,
           initiator_iceless_capable: false,
           responder_token: nil
         }}
      )

      assert_push "authorize_flow", _

      state = :sys.get_state(socket.channel_pid)
      assert Map.has_key?(state.assigns.authz_durability, pa.id)
    end

    test "on :confirm_authz_durability, cancels the timer so no revoke fires",
         %{gateway: gateway, site: site, token: token, client: client, resource: resource} do
      socket = join_channel(gateway, site, token)
      assert_push "init", _

      pa = %Portal.PolicyAuthorization{
        id: Ecto.UUID.generate(),
        account_id: gateway.account_id,
        initiating_device_id: client.id,
        receiving_device_id: gateway.id,
        resource_id: resource.id,
        expires_at: DateTime.utc_now() |> DateTime.add(3600, :second)
      }

      # Manually seed a pending timer for this authz_id so we can observe
      # the cancellation without waiting 15s.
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

      # No revoke push should have fired (and won't, since the timer was
      # cancelled before its 15s deadline).
      refute_push "reject_access", _
    end

    test "on :reject_access, cancels the authz durability timer AND runs revoke",
         %{gateway: gateway, site: site, token: token, client: client, resource: resource} do
      socket = join_channel(gateway, site, token)
      assert_push "init", _

      pa = %Portal.PolicyAuthorization{
        id: Ecto.UUID.generate(),
        account_id: gateway.account_id,
        initiating_device_id: client.id,
        receiving_device_id: gateway.id,
        resource_id: resource.id,
        expires_at: DateTime.utc_now() |> DateTime.add(3600, :second)
      }

      generation = make_ref()

      :sys.replace_state(socket.channel_pid, fn state ->
        cache =
          Cache.Authorizations.put(
            state.assigns.authorizations_cache,
            pa.id,
            client.id,
            resource.id,
            pa.expires_at
          )

        ref =
          Process.send_after(
            socket.channel_pid,
            {:authz_durability_timeout, pa, generation},
            :timer.seconds(15)
          )

        state
        |> put_in([Access.key!(:assigns), :authorizations_cache], cache)
        |> put_in([Access.key!(:assigns), :authz_durability], %{pa.id => {generation, ref}})
      end)

      send(socket.channel_pid, {:reject_access, pa})
      :sys.get_state(socket.channel_pid)

      # Reject fired, AND the authz durability timer is no longer pending.
      assert_push "reject_access", _
      state = :sys.get_state(socket.channel_pid)
      refute Map.has_key?(state.assigns.authz_durability, pa.id)
    end

    test "timer expiry fires :authz_durability_timeout which runs the same eviction as reject_access",
         %{gateway: gateway, site: site, token: token, client: client, resource: resource} do
      socket = join_channel(gateway, site, token)
      assert_push "init", _

      pa = %Portal.PolicyAuthorization{
        id: Ecto.UUID.generate(),
        account_id: gateway.account_id,
        initiating_device_id: client.id,
        receiving_device_id: gateway.id,
        resource_id: resource.id,
        expires_at: DateTime.utc_now() |> DateTime.add(3600, :second)
      }

      generation = make_ref()

      :sys.replace_state(socket.channel_pid, fn state ->
        cache =
          Cache.Authorizations.put(
            state.assigns.authorizations_cache,
            pa.id,
            client.id,
            resource.id,
            pa.expires_at
          )

        # The handler validates the message's generation against
        # authz_durability — seed both so the synthesized message matches
        # the current entry.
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

      # Synthesize the timer firing directly (avoids waiting for the real
      # timer). The generation in the message matches pending → handler acts.
      send(socket.channel_pid, {:authz_durability_timeout, pa, generation})
      :sys.get_state(socket.channel_pid)

      assert_push "reject_access", %{client_id: client_id, resource_id: resource_id}
      assert client_id == client.id
      assert resource_id == resource.id

      # Cache entry for the pair is gone.
      refute Map.has_key?(
               :sys.get_state(socket.channel_pid).assigns.authorizations_cache,
               {Ecto.UUID.dump!(client.id), Ecto.UUID.dump!(resource.id)}
             )
    end

    test "stale :authz_durability_timeout arriving after :confirm_authz_durability is ignored",
         %{gateway: gateway, site: site, token: token, client: client, resource: resource} do
      # The race we're guarding against: the timer fires (its message lands
      # in the mailbox), and `:confirm_authz_durability` arrives right after.
      # `Process.cancel_timer/1` can't take back a message already delivered,
      # so the stale `:authz_durability_timeout` would otherwise evict a valid authz.
      # The generation token in the message must NOT match the current entry
      # in `authz_durability` after the confirm-driven cancellation, so
      # the handler ignores it.
      socket = join_channel(gateway, site, token)
      assert_push "init", _

      pa = %Portal.PolicyAuthorization{
        id: Ecto.UUID.generate(),
        account_id: gateway.account_id,
        initiating_device_id: client.id,
        receiving_device_id: gateway.id,
        resource_id: resource.id,
        expires_at: DateTime.utc_now() |> DateTime.add(3600, :second)
      }

      stale_generation = make_ref()

      :sys.replace_state(socket.channel_pid, fn state ->
        cache =
          Cache.Authorizations.put(
            state.assigns.authorizations_cache,
            pa.id,
            client.id,
            resource.id,
            pa.expires_at
          )

        # `authz_durability` is empty — simulating the case where the
        # confirm/reject already came in and cleared the entry, but the
        # stale timer message is still in our mailbox.
        state
        |> put_in([Access.key!(:assigns), :authorizations_cache], cache)
        |> put_in([Access.key!(:assigns), :authz_durability], %{})
      end)

      send(socket.channel_pid, {:authz_durability_timeout, pa, stale_generation})
      :sys.get_state(socket.channel_pid)

      # Must NOT have pushed reject — the message was stale.
      refute_push "reject_access", _

      # Cache entry for the pair must still be present.
      assert Map.has_key?(
               :sys.get_state(socket.channel_pid).assigns.authorizations_cache,
               {Ecto.UUID.dump!(client.id), Ecto.UUID.dump!(resource.id)}
             )
    end
  end

  describe "handle_info/2 presence shard crash" do
    test "re-tracks presence when it receives :DOWN from a monitored presence pid", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      assert Portal.Presence.Devices.Account.list(gateway.account_id)
             |> Map.has_key?(gateway.id)

      # Simulate a Presence shard crash by sending a :DOWN for one of the
      # monitored presence pids. We can't kill real shards in async tests
      # because they're shared across all tests.
      channel_state = :sys.get_state(socket.channel_pid)
      [{shard_pid, _ref} | _] = channel_state.assigns.presence_monitors
      send(socket.channel_pid, {:DOWN, make_ref(), :process, shard_pid, :killed})
      :sys.get_state(socket.channel_pid)

      assert Portal.Presence.Devices.Account.list(gateway.account_id)
             |> Map.has_key?(gateway.id)
    end

    test "retries tracking when Presence supervisor name is temporarily unregistered", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token)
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

        assert Portal.Presence.Devices.Account.list(gateway.account_id)
               |> Map.has_key?(gateway.id)
      end)
    end

    test "re-tracks presence when already tracked (idempotent)", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      # Send :track_presence while already tracked — should not crash
      send(socket.channel_pid, :track_presence)
      :sys.get_state(socket.channel_pid)

      assert Portal.Presence.Devices.Account.list(gateway.account_id)
             |> Map.has_key?(gateway.id)
    end
  end

  describe "handle_info/2 :disconnect" do
    test "pushes disconnect event and closes the channel", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      Process.flag(:trap_exit, true)
      join_channel(gateway, site, token)

      assert_push "init", _init_payload

      PG.deliver(gateway.id, :disconnect)

      assert_push "disconnect", %{reason: "token_expired"}
      assert_receive {:EXIT, _pid, :shutdown}
    end

    test "an exempt gateway in another site with the same firezone_id stays connected", %{
      account: account,
      gateway: gateway,
      site: site,
      token: token
    } do
      other_site = site_fixture(account: account)
      other = gateway_fixture(account: account, site: other_site)

      Repo.query!(
        "UPDATE devices SET firezone_id_exempt = true, firezone_id = $1 WHERE id = $2",
        [
          gateway.firezone_id,
          Ecto.UUID.dump!(other.id)
        ]
      )

      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      join_channel(other, other_site, gateway_token_fixture(account: account, site: other_site))
      assert_push "init", _init_payload

      refute_push "disconnect", _payload
      assert Process.alive?(socket.channel_pid)
    end

    test "the newest connection replaces the earlier one", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      Process.flag(:trap_exit, true)

      socket1 = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      socket2 = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      channel1 = socket1.channel_pid
      assert_push "disconnect", %{reason: "replaced"}
      assert_receive {:EXIT, ^channel1, :shutdown}

      assert Process.alive?(socket2.channel_pid)
    end

    test "targeted disconnect stops the channel whose session_ref matches", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      Process.flag(:trap_exit, true)
      session_ref = make_ref()
      join_channel(gateway, site, token, session_ref: session_ref)

      assert_push "init", _init_payload

      PG.deliver(gateway.id, {:disconnect, session_ref})

      assert_push "disconnect", %{reason: "token_expired"}
      assert_receive {:EXIT, _pid, :shutdown}
    end

    test "targeted disconnect for another session is ignored", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token)

      assert_push "init", _init_payload

      PG.deliver(gateway.id, {:disconnect, make_ref()})

      :sys.get_state(socket.channel_pid)
      assert Process.alive?(socket.channel_pid)
      refute_push "disconnect", _payload
    end
  end

  describe "handle_info/2 pg group monitoring" do
    test "a gateway replaces its other connections", %{gateway: gateway, site: site, token: token} do
      :ok = PG.join(gateway.id)
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      assert_receive {:superseded, _claim}
      assert Process.alive?(socket.channel_pid)

      :ok = PG.join(gateway.id)
      refute_receive {:superseded, _claim}
    end

    test "a replaced connection tells the gateway why it closes", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      Process.flag(:trap_exit, true)
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      send(socket.channel_pid, {:superseded, {System.os_time() + 1_000_000_000, self()}})

      assert_push "disconnect", %{reason: "replaced"}
      assert_receive {:EXIT, _pid, _reason}
    end

    test "stays connected on leave notifications and self joins", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      socket = join_channel(gateway, site, token)
      assert_push "init", _init_payload

      send(socket.channel_pid, {make_ref(), :leave, gateway.id, [self()]})
      send(socket.channel_pid, {make_ref(), :join, gateway.id, [socket.channel_pid]})

      refute_push "disconnect", _payload
      assert Process.alive?(socket.channel_pid)
    end
  end

  describe "session durability fail-safe" do
    test "confirmation cancels the session durability timeout", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      session_ref = make_ref()
      socket = join_channel(gateway, site, token, session_ref: session_ref)
      assert_push "init", _

      state = :sys.get_state(socket.channel_pid)
      assert {^session_ref, _timer_ref} = state.assigns.session_durability

      send(socket.channel_pid, {:confirm_session_durability, session_ref})

      state = :sys.get_state(socket.channel_pid)
      assert state.assigns.session_durability == nil

      send(socket.channel_pid, {:session_durability_timeout, session_ref})
      refute_push "disconnect", _
    end

    test "matching session durability timeout disconnects the gateway without pushing token_expired",
         %{
           gateway: gateway,
           site: site,
           token: token
         } do
      Process.flag(:trap_exit, true)

      session_ref = make_ref()
      socket = join_channel(gateway, site, token, session_ref: session_ref)
      assert_push "init", _

      state = :sys.get_state(socket.channel_pid)
      assert {^session_ref, _timer_ref} = state.assigns.session_durability

      send(socket.channel_pid, {:session_durability_timeout, session_ref})

      assert_receive {:EXIT, _pid, :shutdown}
      refute_push "disconnect", _
    end
  end

  describe "handle_info/2 :disconnect regression — shared token" do
    test "multiple gateways sharing a token are not disconnected by each other", %{
      account: account,
      site: site,
      token: token
    } do
      Process.flag(:trap_exit, true)

      gateway1 = gateway_fixture(account: account, site: site)
      gateway2 = gateway_fixture(account: account, site: site)

      socket1 = join_channel(gateway1, site, token)
      assert_push "init", _

      socket2 = join_channel(gateway2, site, token)
      assert_push "init", _

      # Both channels should still be alive — sharing a token must not
      # cause one to evict the other (regression: PG.register on token_id
      # used to send :disconnect to all existing members)
      assert Process.alive?(socket1.channel_pid)
      assert Process.alive?(socket2.channel_pid)

      # Neither channel should have received a disconnect push
      refute_push "disconnect", _
    end
  end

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

    test "create_authorization without initiator_iceless_capable defaults to false", %{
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

      # Even with iceless-capable gateway, missing client caps → false.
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

      assert_receive {:ice_candidates, %{type: :gateway, id: gateway_id}, ^candidates},
                     200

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

      assert_receive {:invalidate_ice_candidates, %{type: :gateway, id: gateway_id}, ^candidates},
                     200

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

  # Relay presence tests (CRDT-based, no debouncing)
  describe "handle_info/3 for presence events" do
    test "subscribes to relay presence before it selects relays", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      trace_calls_after_query("policy_authorizations", gateway.id, [
        {Portal.Presence.Relays, :subscribe, 0},
        {Portal.Presence.Relays, :all_connected_relays, :_}
      ])

      connect_relay(%{lat: 37.0, lon: -120.0})
      join_channel(gateway, site, token)
      assert_push "init", %{relays: [_, _]}

      assert_receive {:trace, _pid, :call, {Portal.Presence.Relays, first_call, _args}}
      assert first_call == :subscribe
    end

    test "does not push relays_presence when the relays are unchanged", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      connect_relay(%{lat: 37.0, lon: -120.0})
      socket = join_channel(gateway, site, token)
      assert_push "init", %{relays: [_, _]}

      check_relay_presence(socket.channel_pid)

      refute_push "relays_presence", _payload
    end

    test "reports a relay disconnected after a later selection replaced it", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      Portal.Config.put_env_override(:portal, :relay_presence_debounce_ms, 10)
      relay1 = connect_relay(%{lat: 37.0, lon: -120.0})
      socket = join_channel(gateway, site, token)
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

    test "does not send disconnect when relay reconnects with same stamp secret", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      relay1 = relay_fixture(%{lat: 37.0, lon: -120.0})

      :ok = Portal.Presence.Relays.connect(relay1)

      gateway = with_session(gateway, token, [])

      {:ok, _reply, socket} =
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

      assert_push "init", %{relays: [relay_view1, relay_view2]}
      assert relay1.id == relay_view1.id
      assert relay1.id == relay_view2.id

      # Disconnect then reconnect with same stamp secret (simulating transient disconnect)
      while_suspended(socket.channel_pid, fn ->
        Portal.Presence.Relays.disconnect(relay1)
        :ok = Portal.Presence.Relays.connect(relay1)
      end)

      # Should not receive any disconnect since relay is still online with same secret
      relay_id = relay1.id

      refute_push "relays_presence",
                  %{
                    disconnected_ids: [^relay_id]
                  },
                  200
    end

    test "sends disconnect when relay reconnects with different stamp secret", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      relay1 = relay_fixture(%{lat: 37.0, lon: -120.0})

      :ok = Portal.Presence.Relays.connect(relay1)

      gateway = with_session(gateway, token, [])

      {:ok, _reply, socket} =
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

      assert_push "init", %{relays: [relay_view1, relay_view2]}
      assert relay1.id == relay_view1.id
      assert relay1.id == relay_view2.id

      # Reconnect with a different stamp secret (relay process restarted)
      new_stamp_secret = Portal.Crypto.random_token()

      relay1_reconnected = %{
        relay1
        | stamp_secret: new_stamp_secret,
          id: Portal.Relay.generate_id(new_stamp_secret)
      }

      while_suspended(socket.channel_pid, fn ->
        Portal.Presence.Relays.disconnect(relay1)
        :ok = Portal.Presence.Relays.connect(relay1_reconnected)
      end)

      # Should receive disconnect since stamp_secret changed (new ID for connected, old ID for disconnected)
      assert_push "relays_presence",
                  %{
                    connected: [relay_view1, relay_view2],
                    disconnected_ids: [relay_id]
                  }

      # The connected relay views have the NEW ID (from the new stamp_secret)
      assert relay_view1.id == relay1_reconnected.id
      assert relay_view2.id == relay1_reconnected.id
      # The disconnected ID is the OLD ID
      assert relay_id == relay1.id
    end

    test "sends disconnect when relay goes offline", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      relay1 = relay_fixture(%{lat: 37.0, lon: -120.0})

      :ok = Portal.Presence.Relays.connect(relay1)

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

      assert_push "init", %{relays: [relay_view1, relay_view2]}
      assert relay1.id == relay_view1.id
      assert relay1.id == relay_view2.id

      # Disconnect relay - should send disconnect immediately (no debouncing)
      Portal.Presence.Relays.disconnect(relay1)

      assert_push "relays_presence",
                  %{
                    connected: [],
                    disconnected_ids: [relay_id]
                  }

      assert relay_id == relay1.id
    end

    test "disconnected_ids only contains relays that are truly offline", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      # This test validates that disconnected_ids only contains relays that are
      # no longer in presence (truly offline), not relays that happen to not be
      # selected by load balancing.
      #
      # The fix uses a single presence snapshot for both:
      # 1. Determining which cached relays are now offline (disconnected_ids)
      # 2. Selecting the best relays to send to the gateway (connected)
      #
      # This ensures a relay can never appear in both lists due to CRDT
      # eventual consistency during rapid disconnect/reconnect cycles.

      relay = relay_fixture(%{lat: 37.0, lon: -120.0})

      :ok = Portal.Presence.Relays.connect(relay)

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

    test "selects closest relays by distance when gateway has location", %{
      account: account,
      site: site,
      token: token
    } do
      # Create gateway in Texas (Houston area)
      gateway =
        gateway_fixture(
          account: account,
          site: site,
          last_seen_remote_ip_location_lat: 29.69,
          last_seen_remote_ip_location_lon: -95.90
        )

      # Create relays at different distances from Texas
      # Kansas (~930km from Houston)
      relay_kansas = relay_fixture(%{lat: 38.0, lon: -97.0})

      # Mexico (~1100km from Houston)
      relay_mexico = relay_fixture(%{lat: 20.59, lon: -100.39})

      # Sydney, Australia (~13700km from Houston)
      relay_sydney = relay_fixture(%{lat: -33.87, lon: 151.21})

      # Connect all relays
      :ok = Portal.Presence.Relays.connect(relay_kansas)
      :ok = Portal.Presence.Relays.connect(relay_mexico)
      :ok = Portal.Presence.Relays.connect(relay_sydney)

      join_channel(gateway, site, token)

      # Should receive the 2 closest relays (Kansas and Mexico), not Sydney
      assert_push "init", %{relays: relays}

      relay_ids = Enum.map(relays, & &1.id) |> Enum.uniq()

      assert relay_kansas.id in relay_ids
      assert relay_mexico.id in relay_ids
      refute relay_sydney.id in relay_ids
    end

    test "selects closest relays even when multiple relays share the same location", %{
      account: account,
      site: site,
      token: token
    } do
      gateway =
        gateway_fixture(
          account: account,
          site: site,
          last_seen_remote_ip_location_lat: 29.69,
          last_seen_remote_ip_location_lon: -95.90
        )

      # 2 relays in Kansas at the SAME coordinates (~930km from Houston)
      relay_kansas_1 = relay_fixture(%{lat: 38.0, lon: -97.0})
      relay_kansas_2 = relay_fixture(%{lat: 38.0, lon: -97.0})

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
          relay_fixture(%{lat: lat, lon: lon})
        end)

      :ok = Portal.Presence.Relays.connect(relay_kansas_1)
      :ok = Portal.Presence.Relays.connect(relay_kansas_2)

      for relay <- distant_relays do
        :ok = Portal.Presence.Relays.connect(relay)
      end

      join_channel(gateway, site, token)

      assert_push "init", %{relays: relays}

      relay_ids = Enum.map(relays, & &1.id) |> Enum.uniq()
      distant_relay_ids = Enum.map(distant_relays, & &1.id)

      assert relay_kansas_1.id in relay_ids
      assert relay_kansas_2.id in relay_ids

      for distant_id <- distant_relay_ids do
        refute distant_id in relay_ids
      end
    end

    test "prefers relays with location over relays without location", %{
      account: account,
      site: site,
      token: token
    } do
      # Create gateway in Texas (Houston area)
      gateway =
        gateway_fixture(
          account: account,
          site: site,
          last_seen_remote_ip_location_lat: 29.69,
          last_seen_remote_ip_location_lon: -95.90
        )

      # Create relays with location
      relay_with_location_1 = relay_fixture(%{lat: 38.0, lon: -97.0})
      relay_with_location_2 = relay_fixture(%{lat: 20.59, lon: -100.39})

      # Create relay without location (nil lat/lon)
      relay_without_location = relay_fixture()

      :ok = Portal.Presence.Relays.connect(relay_with_location_1)
      :ok = Portal.Presence.Relays.connect(relay_with_location_2)
      :ok = Portal.Presence.Relays.connect(relay_without_location)

      join_channel(gateway, site, token)

      assert_push "init", %{relays: relays}

      relay_ids = Enum.map(relays, & &1.id) |> Enum.uniq()

      # Should prefer relays with location over relays without location
      assert relay_with_location_1.id in relay_ids
      assert relay_with_location_2.id in relay_ids
      refute relay_without_location.id in relay_ids
    end

    test "shuffles relays when gateway has no location", %{
      account: account,
      site: site,
      token: token
    } do
      # Create gateway without location
      gateway =
        gateway_fixture(
          account: account,
          site: site,
          last_seen_remote_ip_location_lat: nil,
          last_seen_remote_ip_location_lon: nil
        )

      relay1 = relay_fixture(%{lat: 37.0, lon: -122.0})
      relay2 = relay_fixture(%{lat: 40.0, lon: -74.0})

      :ok = Portal.Presence.Relays.connect(relay1)
      :ok = Portal.Presence.Relays.connect(relay2)

      join_channel(gateway, site, token)

      # Should still receive 2 relays (randomly selected)
      assert_push "init", %{relays: relays}

      relay_ids = Enum.map(relays, & &1.id) |> Enum.uniq()
      assert length(relay_ids) <= 2
    end

    test "defers relays with lat but nil lon", %{
      account: account,
      site: site,
      token: token
    } do
      # Create a gateway with a known location (Houston area)
      gateway =
        gateway_fixture(
          account: account,
          site: site,
          last_seen_remote_ip_location_lat: 29.69,
          last_seen_remote_ip_location_lon: -95.90
        )

      # Two relays with full coordinates — distances can be computed; these fill the 2 slots
      relay_near_1 = relay_fixture(%{lat: 38.0, lon: -97.0})
      relay_near_2 = relay_fixture(%{lat: 20.59, lon: -100.39})

      # Relay with lat set but lon nil — hits the {_, nil} -> {nil, relay} branch;
      # treated as having no location and deferred behind relays with full coords
      relay_nil_lon = relay_fixture(%{lat: 1.0, lon: nil})

      :ok = Portal.Presence.Relays.connect(relay_near_1)
      :ok = Portal.Presence.Relays.connect(relay_near_2)
      :ok = Portal.Presence.Relays.connect(relay_nil_lon)

      join_channel(gateway, site, token)

      assert_push "init", %{relays: relays}

      relay_ids = Enum.map(relays, & &1.id) |> Enum.uniq()

      # The relays with full coordinates should fill the 2 available slots
      assert relay_near_1.id in relay_ids
      assert relay_near_2.id in relay_ids
      # The relay with nil lon should be deferred (treated as no-location)
      refute relay_nil_lon.id in relay_ids
    end

    test "debounces multiple rapid presence_diff events", %{
      gateway: gateway,
      site: site,
      token: token
    } do
      # Set debounce to 50ms so the test is fast but we can still observe coalescing
      Portal.Config.put_env_override(:portal, :relay_presence_debounce_ms, 50)

      socket = join_channel(gateway, site, token)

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
  end

  defp put_authorized_client(socket, client_id) do
    :sys.replace_state(socket.channel_pid, fn state ->
      cache =
        Cache.Authorizations.put(
          state.assigns.authorizations_cache,
          Ecto.UUID.generate(),
          client_id,
          Ecto.UUID.generate(),
          DateTime.add(DateTime.utc_now(), 3600, :second)
        )

      put_in(state.assigns.authorizations_cache, cache)
    end)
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
end
