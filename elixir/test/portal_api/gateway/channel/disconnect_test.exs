defmodule PortalAPI.Gateway.Channel.DisconnectTest do
  use PortalAPI.Gateway.ChannelCase, async: true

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
end
