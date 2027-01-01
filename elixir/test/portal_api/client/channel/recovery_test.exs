defmodule PortalAPI.Client.Channel.RecoveryTest do
  use PortalAPI.Client.ChannelCase, async: true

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

  describe "handle_in/3 for unknown message" do
    test "it doesn't crash", %{client: client, subject: subject} do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      ref = push(socket, "unknown_message", %{})
      assert_reply ref, :error, %{reason: :unknown_message}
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
end
