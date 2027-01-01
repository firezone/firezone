defmodule PortalAPI.Gateway.Channel.RecoveryTest do
  use PortalAPI.Gateway.ChannelCase, async: true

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
end
