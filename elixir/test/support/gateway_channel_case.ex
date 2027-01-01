defmodule PortalAPI.Gateway.ChannelCase do
  @moduledoc """
  Sets up an account with a gateway, a client and a resource for tests of the
  gateway channel.
  """

  import ExUnit.Assertions
  import ExUnit.Callbacks
  import Phoenix.ChannelTest
  import PortalAPI.ChannelCase, only: [start_isolated_queues!: 1]
  import Portal.Cache.Cacheable, only: [to_cache: 1]
  import Portal.AccountFixtures
  import Portal.ActorFixtures
  import Portal.DeviceFixtures
  import Portal.GroupFixtures
  import Portal.MembershipFixtures
  import Portal.PolicyAuthorizationFixtures
  import Portal.PolicyFixtures
  import Portal.RelayFixtures
  import Portal.ResourceFixtures
  import Portal.SiteFixtures
  import Portal.SubjectFixtures
  import Portal.TokenFixtures

  require OpenTelemetry.Tracer

  alias Portal.Cache

  @endpoint PortalAPI.Endpoint
  @test_user_agent "macOS/14.0 apple-client/1.3.0"

  defmacro __using__(opts) do
    quote do
      use PortalAPI.ChannelCase, unquote(opts)

      alias Portal.Cache
      alias Portal.Changes
      alias Portal.PG
      alias Portal.Replication.Decoder.Messages.Begin

      import Portal.Cache.Cacheable, only: [to_cache: 1]
      import Portal.SchemaHelpers, only: [struct_from_params: 2]
      import ExUnit.CaptureLog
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

      import PortalAPI.Gateway.ChannelCase

      @test_user_agent "macOS/14.0 apple-client/1.3.0"

      setup {PortalAPI.Gateway.ChannelCase, :setup_peers}
    end
  end

  def join_channel(gateway, site, token, opts \\ []) do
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
  def derived_psk_request(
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
  def join_channel_with_transport(gateway, site, token, transport_pid) do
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
  def start_trapping_transport do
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

  def trapping_transport_loop(parent) do
    receive do
      msg ->
        send(parent, {:transport_got, msg})
        trapping_transport_loop(parent)
    end
  end

  # Mirrors Socket.connect's apply_session: the connection snapshot lives on
  # the Device struct.
  def with_session(gateway, token, opts) do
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
  def broadcast_struct(gateway) do
    Portal.SchemaHelpers.struct_from_params(
      Portal.Device,
      Map.from_struct(%{gateway | public_key: nil, token_id: nil, last_seen_version: nil})
    )
  end

  def initiator(client, public_key, user_agent) do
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

  def send_authorize(socket, client, subject, resource, policy_authorization_id) do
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

  def setup_peers(_tags) do
    start_isolated_queues!([:gateway_session_queue])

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

  def put_authorized_client(socket, client_id) do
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
end
