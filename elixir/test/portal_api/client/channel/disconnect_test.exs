defmodule PortalAPI.Client.Channel.DisconnectTest do
  use PortalAPI.Client.ChannelCase, async: true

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
end
