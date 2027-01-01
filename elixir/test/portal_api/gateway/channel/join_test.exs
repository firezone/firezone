defmodule PortalAPI.Gateway.Channel.JoinTest do
  use PortalAPI.Gateway.ChannelCase, async: true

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

      Portal.Queue.flush(Portal.Queue.name(:gateway_session_queue))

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

      log = capture_log(fn -> Portal.Queue.flush(Portal.Queue.name(:gateway_session_queue)) end)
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

      queue = Portal.Queue.name(:gateway_session_queue)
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

      Portal.Queue.flush(Portal.Queue.name(:gateway_session_queue))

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
end
