defmodule PortalAPI.Sockets.ConnectionTest do
  use PortalAPI.ChannelCase, async: true
  import ExUnit.CaptureLog
  import Portal.AccountFixtures
  import Portal.ActorFixtures
  import Portal.DeviceFixtures
  import Portal.GroupFixtures
  import Portal.MembershipFixtures
  import Portal.PolicyFixtures
  import Portal.ResourceFixtures
  import Portal.SiteFixtures
  import Portal.TokenFixtures

  alias Portal.{PG, Presence}
  alias PortalAPI.WebSocketClient

  # Serves the API endpoint over a real listener. The connection process takes the test process
  # as its caller, for the sandbox, the config overrides and the test queues.
  defmodule EndpointPlug do
    def init(opts), do: opts

    def call(conn, owner) do
      Process.put(:"$callers", [owner])
      PortalAPI.Endpoint.call(conn, PortalAPI.Endpoint.init([]))
    end
  end

  setup do
    for queue <- [:client_session_queue, :gateway_session_queue, :policy_authorization_queue] do
      Portal.Config.put_env_override(queue,
        name: {:via, Registry, {Portal.Test.QueueRegistry, {self(), queue}}}
      )
    end

    for opts <- [
          PortalAPI.Client.Socket.client_session_queue_opts(),
          PortalAPI.Gateway.Socket.gateway_session_queue_opts(),
          PortalAPI.Client.Protocol.policy_authorization_queue_opts()
        ] do
      start_supervised!(
        {Portal.Queue, Keyword.merge(opts, callers: [self()], flush_on_terminate: false)}
      )
    end

    server =
      start_supervised!(
        {Bandit, plug: {EndpointPlug, self()}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)

    account = account_fixture()
    actor = actor_fixture(type: :account_admin_user, account: account)
    group = group_fixture(account: account)
    membership_fixture(account: account, actor: actor, group: group)
    site = site_fixture(account: account)

    %{port: port, account: account, actor: actor, group: group, site: site}
  end

  # Counts only the connections of the calling test, which the plug marks with `$callers`.
  def count_socket(event, measurements, metadata, owner) do
    if Process.get(:"$callers") == [owner] do
      Portal.Telemetry.handle_socket_metric(event, measurements, metadata, %{})
    end
  end

  describe "socket gauge" do
    test "counts a plain WebSocket from its upgrade until it closes", ctx do
      # `Portal.Telemetry` owns this table, and it does not run in the test environment.
      :portal_socket_counts = :ets.new(:portal_socket_counts, [:named_table, :public])

      id = "socket-gauge-#{inspect(self())}"
      events = [[:bandit, :request, :stop], [:bandit, :websocket, :stop]]
      :ok = :telemetry.attach_many(id, events, &__MODULE__.count_socket/4, self())
      on_exit(fn -> :telemetry.detach(id) end)

      key = {"client", "5", false}
      {ws, firezone_id} = connect_client(ctx)
      {:ok, _init} = WebSocketClient.recv_message(ws, "init")

      assert [{^key, 1}] = :ets.lookup(:portal_socket_counts, key)

      [pid] = PG.members(client_id(firezone_id))
      WebSocketClient.close(ws)
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}

      assert [{^key, 0}] = :ets.lookup(:portal_socket_counts, key)
    end
  end

  describe "/client/v5" do
    test "sends init as a bare event and tracks the client's presence", ctx do
      {ws, firezone_id} = connect_client(ctx)

      assert {:ok, %{"interface" => _interface}} = WebSocketClient.recv_message(ws, "init")

      client_id = client_id(firezone_id)
      [pid] = PG.members(client_id)
      assert pid in PortalAPI.Client.V5.Socket.connections()
      assert client_id in Presence.Devices.online_ids(ctx.account.id)

      WebSocketClient.close(ws)
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
      refute client_id in Presence.Devices.online_ids(ctx.account.id)
    end

    test "sends metrics_config after init, as on /client/v4", ctx do
      {ws, _firezone_id} = connect_client(ctx)
      {:ok, _init} = WebSocketClient.recv_message(ws, "init")

      assert {:ok, %{"patterns" => []}} = WebSocketClient.recv_message(ws, "metrics_config")
    end

    test "refuses messages that only older clients send", ctx do
      {ws, _firezone_id} = connect_client(ctx)
      {:ok, _init} = WebSocketClient.recv_message(ws, "init")

      log =
        capture_log(fn ->
          :ok =
            WebSocketClient.send_message(ws, "prepare_connection", %{
              "resource_id" => Ecto.UUID.generate()
            })

          :ok = WebSocketClient.send_ping(ws, "after")
          assert WebSocketClient.recv_control(ws) == {:pong, "after"}
        end)

      assert log =~ "Unknown client message"
    end

    test "sends WebSocket pings", ctx do
      {ws, firezone_id} = connect_client(ctx)
      {:ok, _init} = WebSocketClient.recv_message(ws, "init")
      [pid] = PG.members(client_id(firezone_id))

      send(pid, :socket_ping)

      assert WebSocketClient.recv_control(ws) == {:ping, ""}
    end

    test "answers WebSocket pings", ctx do
      {ws, _firezone_id} = connect_client(ctx)
      {:ok, _init} = WebSocketClient.recv_message(ws, "init")

      :ok = WebSocketClient.send_ping(ws, "keepalive")

      assert WebSocketClient.recv_control(ws) == {:pong, "keepalive"}
    end

    test "refuses an invalid token with problem details", ctx do
      assert {:error, 401, headers, body} =
               WebSocketClient.connect(
                 ctx.port,
                 "/client/v5/websocket?" <> URI.encode_query(client_params()),
                 [
                   {"x-authorization", "Bearer invalid-#{System.unique_integer([:positive])}"}
                 ]
               )

      assert {"content-type", "application/problem+json" <> _} =
               List.keyfind(headers, "content-type", 0)

      assert %{"code" => "invalid_token"} = JSON.decode!(body)
    end

    test "closes with 1007 on a text frame that is not a message", ctx do
      {ws, _firezone_id} = connect_client(ctx)
      {:ok, _init} = WebSocketClient.recv_message(ws, "init")

      :ok = WebSocketClient.send_text(ws, ~s({"topic":"client","event":"phx_join"}))

      assert WebSocketClient.recv_control(ws) == {:close, 1007}
    end

    test "closes with 1003 on a binary frame", ctx do
      {ws, _firezone_id} = connect_client(ctx)
      {:ok, _init} = WebSocketClient.recv_message(ws, "init")

      :ok = WebSocketClient.send_binary(ws, <<1, 2, 3>>)

      assert WebSocketClient.recv_control(ws) == {:close, 1003}
    end

    test "closes with 4001 when the token expires", ctx do
      {ws, firezone_id} = connect_client(ctx)
      {:ok, _init} = WebSocketClient.recv_message(ws, "init")
      PG.deliver(client_id(firezone_id), :disconnect)

      assert WebSocketClient.recv(ws) |> skip_messages(ws) == {:close, 4001, "token_expired"}
    end

    test "closes with 4002 when the certificate is revoked", ctx do
      {ws, firezone_id} = connect_client(ctx)
      {:ok, _init} = WebSocketClient.recv_message(ws, "init")
      [pid] = PG.members(client_id(firezone_id))

      send(pid, {:socket_close, "certificate_revoked"})

      assert WebSocketClient.recv_control(ws) == {:close, 4002, "certificate_revoked"}
    end

    test "closes with 4003 when a newer connection replaces it", ctx do
      {ws, firezone_id} = connect_client(ctx)
      {:ok, _init} = WebSocketClient.recv_message(ws, "init")
      [pid] = PG.members(client_id(firezone_id))

      send(pid, {:superseded, {System.os_time() + 1_000_000_000, self()}})

      assert WebSocketClient.recv_control(ws) == {:close, 4003, "replaced"}
    end

    test "closes with 1012 when the node drains", ctx do
      {ws, firezone_id} = connect_client(ctx)
      {:ok, _init} = WebSocketClient.recv_message(ws, "init")
      [pid] = PG.members(client_id(firezone_id))

      send(pid, :drain)

      assert WebSocketClient.recv_control(ws) == {:close, 1012}
    end
  end

  describe "/gateway/v4" do
    test "sends init and replaces an earlier connection of the same gateway", ctx do
      gateway_token = gateway_token_fixture(account: ctx.account, site: ctx.site)
      params = gateway_params()

      {:ok, ws} = connect_gateway(ctx, gateway_token, params)
      assert {:ok, %{"interface" => _interface}} = WebSocketClient.recv_message(ws, "init")

      gateway = Repo.get_by!(Portal.Device, firezone_id: params["external_id"], type: :gateway)
      [pid] = PG.members(gateway.id)
      assert pid in PortalAPI.Gateway.V4.Socket.connections()

      {:ok, new_ws} = connect_gateway(ctx, gateway_token, params)
      {:ok, _init} = WebSocketClient.recv_message(new_ws, "init")

      assert WebSocketClient.recv(ws) |> skip_messages(ws) == {:close, 4003, "replaced"}
    end

    test "authorizes a client on /client/v5", ctx do
      resource =
        cidr_resource_fixture(account: ctx.account, site: ctx.site, address: "10.0.0.0/24")

      policy_fixture(account: ctx.account, group: ctx.group, resource: resource)

      gateway_token = gateway_token_fixture(account: ctx.account, site: ctx.site)
      {:ok, gateway_ws} = connect_gateway(ctx, gateway_token, gateway_params())
      {:ok, _init} = WebSocketClient.recv_message(gateway_ws, "init")

      {client_ws, _firezone_id} = connect_client(ctx)
      {:ok, _init} = WebSocketClient.recv_message(client_ws, "init")

      :ok =
        WebSocketClient.send_message(client_ws, "request_access", %{
          "resource_ids" => [resource.id],
          "connected_gateway_ids" => []
        })

      assert {:ok, %{"ref" => ref, "resource" => %{"id" => resource_id}}} =
               WebSocketClient.recv_message(gateway_ws, "create_authorization")

      assert resource_id == resource.id

      :ok = WebSocketClient.send_message(gateway_ws, "authorization_created", %{"ref" => ref})

      assert {:ok, %{"resource_id" => ^resource_id}} =
               WebSocketClient.recv_message(client_ws, "authorization_created")
    end
  end

  describe "preshared keys" do
    setup ctx do
      resource =
        cidr_resource_fixture(account: ctx.account, site: ctx.site, address: "10.0.0.0/24")

      policy_fixture(account: ctx.account, group: ctx.group, resource: resource)

      %{resource: resource}
    end

    test "are derived by a client on /client/v6 and a gateway on /gateway/v5", ctx do
      client = key_pairs()
      gateway = key_pairs()

      {gateway_ws, client_ws} =
        connect_pair(ctx, {"/client/v6", client}, {"/gateway/v5", gateway})

      create_authorization = request_access(ctx, client_ws, gateway_ws, client)

      assert create_authorization["client"]["psk_public_key"] == client.psk_public_key
      refute Map.has_key?(create_authorization["client"], "preshared_key")
      assert %{"username" => _, "password" => _} = create_authorization["client_ice_credentials"]
      assert %{"username" => _, "password" => _} = create_authorization["gateway_ice_credentials"]

      authorization_created = ack(gateway_ws, client_ws, create_authorization, gateway)

      assert authorization_created["gateway_psk_public_key"] == gateway.psk_public_key
      refute Map.has_key?(authorization_created, "preshared_key")

      assert authorization_created["client_ice_credentials"] ==
               create_authorization["client_ice_credentials"]

      assert authorization_created["gateway_ice_credentials"] ==
               create_authorization["gateway_ice_credentials"]
    end

    test "are derived by a client on /client/v6 with the stand-in of a gateway on /gateway/v4",
         ctx do
      client = key_pairs()
      gateway = key_pairs()

      {gateway_ws, client_ws} =
        connect_pair(ctx, {"/client/v6", client}, {"/gateway/v4", gateway})

      create_authorization = request_access(ctx, client_ws, gateway_ws, client)
      refute Map.has_key?(create_authorization["client"], "psk_public_key")

      authorization_created = ack(gateway_ws, client_ws, create_authorization, nil)
      refute Map.has_key?(authorization_created, "preshared_key")

      assert {:ok, create_authorization["client"]["preshared_key"]} ==
               Portal.Crypto.device_psk(
                 client.psk_secret,
                 client.public_key,
                 gateway.public_key,
                 authorization_created["gateway_psk_public_key"]
               )
    end

    test "are bound to the key a gateway on /gateway/v4 connected with, not the one presence has",
         ctx do
      client = key_pairs()
      gateway = key_pairs()

      {gateway_ws, client_ws} =
        connect_pair(ctx, {"/client/v6", client}, {"/gateway/v4", gateway})

      # The presence of a gateway that reconnected with a new key can still hold its old one.
      [gateway_id] = Presence.Devices.online_ids(ctx.account.id, :gateway)
      [gateway_pid] = PG.members(gateway_id)
      stale_public_key = generate_public_key()

      {:ok, _ref} =
        Portal.Presence.update(
          gateway_pid,
          Presence.Devices.Account.topic(ctx.account.id),
          gateway_id,
          &%{&1 | public_key: stale_public_key}
        )

      create_authorization = request_access(ctx, client_ws, gateway_ws, client)
      authorization_created = ack(gateway_ws, client_ws, create_authorization, nil)

      assert authorization_created["gateway_public_key"] == gateway.public_key

      assert {:ok, create_authorization["client"]["preshared_key"]} ==
               Portal.Crypto.device_psk(
                 client.psk_secret,
                 client.public_key,
                 authorization_created["gateway_public_key"],
                 authorization_created["gateway_psk_public_key"]
               )
    end

    test "are derived by a gateway on /gateway/v5 with the stand-in of a client on /client/v5",
         ctx do
      client = key_pairs()
      gateway = key_pairs()

      {gateway_ws, client_ws} =
        connect_pair(ctx, {"/client/v5", client}, {"/gateway/v5", gateway})

      create_authorization = request_access(ctx, client_ws, gateway_ws, nil)
      refute Map.has_key?(create_authorization["client"], "preshared_key")

      authorization_created = ack(gateway_ws, client_ws, create_authorization, gateway)
      refute Map.has_key?(authorization_created, "gateway_psk_public_key")

      assert {:ok, authorization_created["preshared_key"]} ==
               Portal.Crypto.device_psk(
                 gateway.psk_secret,
                 gateway.public_key,
                 client.public_key,
                 create_authorization["client"]["psk_public_key"]
               )
    end

    test "come from the portal for a client on /client/v5 and a gateway on /gateway/v4", ctx do
      client = key_pairs()
      gateway = key_pairs()

      {gateway_ws, client_ws} =
        connect_pair(ctx, {"/client/v5", client}, {"/gateway/v4", gateway})

      create_authorization = request_access(ctx, client_ws, gateway_ws, nil)
      refute Map.has_key?(create_authorization["client"], "psk_public_key")

      authorization_created = ack(gateway_ws, client_ws, create_authorization, nil)
      refute Map.has_key?(authorization_created, "gateway_psk_public_key")

      assert authorization_created["preshared_key"] ==
               create_authorization["client"]["preshared_key"]
    end

    defp key_pairs do
      {public_key, _secret} = :crypto.generate_key(:ecdh, :x25519)
      {psk_public_key, psk_secret} = :crypto.generate_key(:ecdh, :x25519)

      %{
        public_key: Base.encode64(public_key),
        psk_public_key: Base.encode64(psk_public_key),
        psk_secret: psk_secret
      }
    end

    defp connect_pair(ctx, {client_path, client}, {gateway_path, gateway}) do
      gateway_token = gateway_token_fixture(account: ctx.account, site: ctx.site)
      gateway_params = %{gateway_params() | "public_key" => gateway.public_key}
      {:ok, gateway_ws} = connect_gateway(ctx, gateway_token, gateway_params, gateway_path)
      {:ok, _init} = WebSocketClient.recv_message(gateway_ws, "init")

      {client_ws, _firezone_id} = connect_client(ctx, client_path, client.public_key)
      {:ok, _init} = WebSocketClient.recv_message(client_ws, "init")

      {gateway_ws, client_ws}
    end

    defp request_access(ctx, client_ws, gateway_ws, client) do
      payload = %{"resource_ids" => [ctx.resource.id], "connected_gateway_ids" => []}

      payload =
        if client, do: Map.put(payload, "psk_public_key", client.psk_public_key), else: payload

      :ok = WebSocketClient.send_message(client_ws, "request_access", payload)

      {:ok, create_authorization} =
        WebSocketClient.recv_message(gateway_ws, "create_authorization")

      create_authorization
    end

    defp ack(gateway_ws, client_ws, create_authorization, gateway) do
      payload = %{"ref" => create_authorization["ref"]}

      payload =
        if gateway, do: Map.put(payload, "psk_public_key", gateway.psk_public_key), else: payload

      :ok = WebSocketClient.send_message(gateway_ws, "authorization_created", payload)

      {:ok, authorization_created} =
        WebSocketClient.recv_message(client_ws, "authorization_created")

      authorization_created
    end
  end

  describe "/relay/v2" do
    test "joins with the stamp secret from its header and tracks the relay's presence", ctx do
      stamp_secret = Ecto.UUID.generate()

      {:ok, ws} = connect_relay(ctx, [{"x-stamp-secret", stamp_secret}])

      assert {:ok, %{"account_ids" => _account_ids}} = WebSocketClient.recv_message(ws, "init")

      relay_id = Portal.Relay.generate_id(stamp_secret)
      assert %{metas: [_meta]} = Map.fetch!(Presence.Relays.list(), relay_id)
    end

    test "closes when its token is deleted", ctx do
      token = relay_token_fixture()
      {:ok, ws} = connect_relay(ctx, token, [{"x-stamp-secret", "secret"}])
      {:ok, _init} = WebSocketClient.recv_message(ws, "init")

      topic = Portal.Sockets.socket_id(token.id)
      Portal.PubSub.broadcast(topic, %Phoenix.Socket.Broadcast{topic: topic, event: "disconnect"})

      assert WebSocketClient.recv_control(ws) == {:close, 1000}
    end

    test "refuses a connection without a stamp secret", ctx do
      assert {:error, 400, _headers, body} = connect_relay(ctx, [])
      assert %{"code" => "invalid_stamp_secret"} = JSON.decode!(body)
    end
  end

  # Fails on a `disconnect` message, which a plain connection never sends.
  defp skip_messages({:message, "disconnect", _payload}, _ws),
    do: flunk("got a disconnect message")

  defp skip_messages({:message, _event, _payload}, ws),
    do: ws |> WebSocketClient.recv() |> skip_messages(ws)

  defp skip_messages(frame, _ws), do: frame

  defp connect_relay(ctx, token \\ relay_token_fixture(), headers) do
    token = encode_relay_token(token)

    WebSocketClient.connect(
      ctx.port,
      "/relay/v2/websocket?" <> URI.encode_query(%{"ipv4" => "100.64.1.1"}),
      [{"x-authorization", "Bearer #{token}"}, {"user-agent", "Linux/6.8 relay/1.5.0"} | headers]
    )
  end

  defp connect_client(ctx, path \\ "/client/v5", public_key \\ generate_public_key()) do
    token = client_token_fixture(account: ctx.account, actor: ctx.actor) |> encode_token()
    params = %{client_params() | "public_key" => public_key}

    {:ok, ws} =
      WebSocketClient.connect(ctx.port, path <> "/websocket?" <> URI.encode_query(params), [
        {"x-authorization", "Bearer #{token}"},
        {"user-agent", "Mac OS/15.0 connlib/1.5.0"}
      ])

    {ws, params["external_id"]}
  end

  defp connect_gateway(ctx, gateway_token, params, path \\ "/gateway/v4") do
    WebSocketClient.connect(ctx.port, path <> "/websocket?" <> URI.encode_query(params), [
      {"x-authorization", "Bearer #{encode_gateway_token(gateway_token)}"},
      {"user-agent", "Linux/6.8 connlib/1.5.0"}
    ])
  end

  defp client_id(firezone_id) do
    Repo.get_by!(Portal.Device, firezone_id: firezone_id, type: :client).id
  end

  defp client_params do
    %{
      "external_id" => "client_#{System.unique_integer([:positive])}",
      "public_key" => generate_public_key()
    }
  end

  defp gateway_params do
    %{
      "external_id" => "gateway_#{System.unique_integer([:positive])}",
      "public_key" => generate_public_key()
    }
  end
end
