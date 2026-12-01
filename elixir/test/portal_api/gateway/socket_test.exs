defmodule PortalAPI.Gateway.SocketTest do
  use PortalAPI.ChannelCase, async: true
  import Ecto.Query
  import PortalAPI.Gateway.Socket, except: [connect: 3]
  import Portal.AccountFixtures
  import Portal.SiteFixtures
  import Portal.DeviceFixtures
  import Portal.TokenFixtures
  import Portal.SubjectFixtures
  import Portal.PolicyAuthorizationFixtures
  alias PortalAPI.Gateway.Socket

  @connlib_version "1.3.0"

  describe "connect/3" do
    test "new legacy Gateways share the registration bucket with provisioned Gateways" do
      Portal.Config.put_env_override(:portal, PortalAPI.Sockets.RateLimit,
        refill_rate: 100_000,
        capacity: 100_000
      )

      account = account_fixture(limits: %{users_count: 6, connected_devices_per_actor: 3})
      site = site_fixture(account: account)
      subject = subject_fixture(account: account, actor: %{type: :api_client, account: account})

      assert {:ok, provisioned, _single_owner, single_token} =
               Portal.Devices.provision_gateway(site, "precreated", subject)

      token = gateway_token_fixture(account: account, site: site) |> encode_gateway_token()
      attrs = connect_attrs(token: token)
      info = build_connect_info(token: token)
      assert {:ok, first} = connect(Socket, attrs, connect_info: info)
      for _ <- 1..54, do: assert(:ok == Portal.Devices.RegistrationRateLimit.check(account))
      assert {:error, {:rate_limit, _}} = Portal.Devices.RegistrationRateLimit.check(account)

      rotated = Map.put(attrs, "public_key", generate_public_key())
      assert {:ok, existing} = connect(Socket, rotated, connect_info: info)
      assert existing.assigns.gateway.id == first.assigns.gateway.id

      assert {:error, {:rate_limit, _}} =
               connect(Socket, Map.put(attrs, "external_id", Ecto.UUID.generate()),
                 connect_info: info
               )

      assert {:ok, existing} =
               connect(Socket, connect_attrs(token: single_token),
                 connect_info: build_connect_info(token: single_token)
               )

      assert existing.assigns.gateway.id == provisioned.id
      assert {:error, {:rate_limit, _}} = Portal.Devices.provision_gateway(site, "blocked", subject)
      assert Repo.aggregate(Portal.Device, :count, :id) == 2
    end

    test "returns error when token is missing" do
      connect_info = build_connect_info()
      assert connect(Socket, %{}, connect_info: connect_info) == {:error, :missing_token}
    end

    test "accepts token from x-authorization header" do
      token = gateway_token_fixture()
      encrypted_secret = encode_gateway_token(token)

      # Attrs without token param, but with other required fields. The legacy
      # firezone_id wire name must keep working.
      attrs =
        valid_gateway_attrs()
        |> Map.take([:firezone_id, :public_key])
        |> then(fn attrs ->
          %{"firezone_id" => attrs.firezone_id, "public_key" => attrs.public_key}
        end)

      connect_info = build_connect_info(token: encrypted_secret)

      assert {:ok, socket} = connect(Socket, attrs, connect_info: connect_info)
      assert gateway = Map.fetch!(socket.assigns, :gateway)
      assert gateway.firezone_id == attrs["firezone_id"]
    end

    test "accepts external_id as the public parameter name" do
      token = gateway_token_fixture()
      encrypted_secret = encode_gateway_token(token)

      attrs =
        valid_gateway_attrs()
        |> Map.take([:firezone_id, :public_key])
        |> then(fn attrs ->
          %{
            "external_id" => attrs.firezone_id,
            "public_key" => attrs.public_key
          }
        end)

      connect_info = build_connect_info(token: encrypted_secret)

      assert {:ok, socket} = connect(Socket, attrs, connect_info: connect_info)
      assert gateway = Map.fetch!(socket.assigns, :gateway)
      assert gateway.firezone_id == attrs["external_id"]
    end

    test "x-authorization header takes precedence over token param" do
      account = account_fixture()
      site = site_fixture(account: account)

      # Create two tokens for the same site
      token1 = gateway_token_fixture(account: account, site: site)
      encrypted_secret1 = encode_gateway_token(token1)

      token2 = gateway_token_fixture(account: account, site: site)
      encrypted_secret2 = encode_gateway_token(token2)

      # Use token1 in header, token2 in params
      attrs = connect_attrs(token: encrypted_secret2)
      connect_info = build_connect_info(token: encrypted_secret1)

      assert {:ok, socket} = connect(Socket, attrs, connect_info: connect_info)
      # Should use the header token (token1)
      assert socket.assigns.token_id == token1.id
    end

    test "assigns a subject for the token's legacy Gateway actor" do
      account = account_fixture()
      token = gateway_token_fixture(account: account, site: site_fixture(account: account))
      connect_info = build_connect_info(token: encode_gateway_token(token))

      attrs = connect_attrs(token: encode_gateway_token(token))
      assert {:ok, socket} = connect(Socket, attrs, connect_info: connect_info)

      assert %Portal.Authentication.Subject{
               actor: %Portal.Actor{type: :legacy_gateway} = actor,
               account: %Portal.Account{id: account_id},
               credential: %Portal.Authentication.Credential.GatewayToken{id: token_id},
               expires_at: nil,
               context: %Portal.Authentication.Context{type: :gateway}
             } = socket.assigns.subject

      assert actor.id == token.actor_id
      assert account_id == account.id
      assert token_id == token.id
    end

    test "creates a new gateway" do
      token = gateway_token_fixture()
      encrypted_secret = encode_gateway_token(token)

      attrs =
        connect_attrs(
          token: encrypted_secret,
          name: "reported-name",
          device_serial: "reported-serial",
          device_uuid: "reported-uuid",
          identifier_for_vendor: "mobile-only-ifv",
          firebase_installation_id: "mobile-only-firebase-id"
        )

      connect_info =
        build_connect_info(user_agent: "iOS/12.7 (iPhone) connlib/#{@connlib_version}")

      assert {:ok, socket} = connect(Socket, attrs, connect_info: connect_info)
      assert gateway = Map.fetch!(socket.assigns, :gateway)

      assert gateway.firezone_id == attrs["external_id"]
      assert gateway.name == "reported-name"
      assert gateway.device_serial == "reported-serial"
      assert gateway.device_uuid == "reported-uuid"
      assert is_nil(gateway.identifier_for_vendor)
      assert is_nil(gateway.firebase_installation_id)

      persisted = Portal.Repo.get_by!(Portal.Device, account_id: gateway.account_id, id: gateway.id)
      assert socket.assigns.site.id == token.site_id
      assert persisted.name == "reported-name"
      assert persisted.device_serial == "reported-serial"
      assert persisted.device_uuid == "reported-uuid"
      assert is_nil(persisted.identifier_for_vendor)
      assert is_nil(persisted.firebase_installation_id)

      assert Portal.Repo.get_by(Portal.SiteDevice,
               account_id: gateway.account_id,
               site_id: token.site_id,
               device_id: gateway.id
             )

      assert is_reference(Map.fetch!(socket.assigns, :session_ref))
      assert gateway.public_key == attrs["public_key"]
      assert gateway.last_seen_user_agent == connect_info.user_agent
      assert gateway.last_seen_remote_ip_location_region == "Ukraine"
      assert gateway.last_seen_remote_ip_location_city == "Kyiv"
      assert gateway.last_seen_remote_ip_location_lat == 50.4333
      assert gateway.last_seen_remote_ip_location_lon == 30.5167
      assert gateway.last_seen_version == @connlib_version
      assert gateway.last_seen_at
    end

    test "uses region code to put default coordinates" do
      token = gateway_token_fixture()
      encrypted_secret = encode_gateway_token(token)

      attrs = connect_attrs(token: encrypted_secret)
      connect_info = build_connect_info(x_headers: [{"x-geo-location-region", "UA"}])

      assert {:ok, socket} = connect(Socket, attrs, connect_info: connect_info)
      assert gateway = Map.fetch!(socket.assigns, :gateway)
      assert gateway.last_seen_remote_ip_location_region == "UA"
      assert gateway.last_seen_remote_ip_location_city == nil
      assert gateway.last_seen_remote_ip_location_lat == 49.0
      assert gateway.last_seen_remote_ip_location_lon == 32.0
    end

    test "propagates trace context" do
      token = gateway_token_fixture()
      encrypted_secret = encode_gateway_token(token)
      attrs = connect_attrs(token: encrypted_secret)

      span_ctx = OpenTelemetry.Tracer.start_span("test")
      OpenTelemetry.Tracer.set_current_span(span_ctx)

      trace_context_headers = [
        {"traceparent", "00-a1bf53221e0be8000000000000000002-f316927eb144aa62-01"}
      ]

      base_connect_info = build_connect_info()
      connect_info = %{base_connect_info | trace_context_headers: trace_context_headers}

      assert {:ok, _socket} = connect(Socket, attrs, connect_info: connect_info)
      assert span_ctx != OpenTelemetry.Tracer.current_span_ctx()
    end

    test "reuses existing gateway on reconnect" do
      account = account_fixture()
      site = site_fixture(account: account)
      gateway = gateway_fixture(account: account, site: site)
      token = gateway_token_fixture(account: account, site: site)
      encrypted_secret = encode_gateway_token(token)

      attrs = connect_attrs(token: encrypted_secret, external_id: gateway.firezone_id)
      connect_info = build_connect_info()

      assert {:ok, socket} = connect(Socket, attrs, connect_info: connect_info)
      assert socket.assigns.gateway.id == gateway.id

      connected_gateway = socket.assigns.gateway
      assert is_reference(socket.assigns.session_ref)
      assert connected_gateway.token_id == token.id
      assert connected_gateway.last_seen_remote_ip_location_region == "Ukraine"
      assert connected_gateway.last_seen_remote_ip_location_city == "Kyiv"
      assert connected_gateway.last_seen_remote_ip_location_lat == 50.4333
      assert connected_gateway.last_seen_remote_ip_location_lon == 30.5167
    end

    test "updates an existing multi-owner gateway's hardware metadata without changing its name" do
      account = account_fixture()
      site = site_fixture(account: account)

      gateway =
        gateway_fixture(
          account: account,
          site: site,
          name: "old-name",
          device_serial: "old-serial",
          device_uuid: "old-uuid"
        )

      token = gateway_token_fixture(account: account, site: site)

      attrs =
        connect_attrs(
          token: encode_gateway_token(token),
          external_id: gateway.firezone_id,
          name: "new-name",
          device_serial: "new-serial",
          device_uuid: "new-uuid"
        )

      assert {:ok, socket} = connect(Socket, attrs, connect_info: build_connect_info())
      assert socket.assigns.gateway.id == gateway.id
      assert socket.assigns.gateway.name == "old-name"
      assert socket.assigns.gateway.device_serial == "new-serial"
      assert socket.assigns.gateway.device_uuid == "new-uuid"

      persisted = Portal.Repo.get_by!(Portal.Device, account_id: account.id, id: gateway.id)
      assert persisted.name == "old-name"
      assert persisted.device_serial == "new-serial"
      assert persisted.device_uuid == "new-uuid"
    end

    test "preserves ipv4 and ipv6 addresses on reconnection" do
      account = account_fixture()
      site = site_fixture(account: account)

      # Create existing gateway with specific IPs
      existing_gateway = gateway_fixture(account: account, site: site)

      existing_device =
        Portal.Repo.get_by!(Portal.Device,
          id: existing_gateway.id,
          account_id: existing_gateway.account_id
        )

      original_ipv4 = existing_device.ipv4
      original_ipv6 = existing_device.ipv6

      # Create a new token for same site
      token = gateway_token_fixture(account: account, site: site)
      encrypted_secret = encode_gateway_token(token)

      attrs = connect_attrs(token: encrypted_secret, external_id: existing_gateway.firezone_id)
      connect_info = build_connect_info()

      # Reconnect
      assert {:ok, socket} = connect(Socket, attrs, connect_info: connect_info)
      assert gateway = socket.assigns.gateway

      # Verify IPs are preserved
      assert gateway.ipv4 == original_ipv4
      assert gateway.ipv6 == original_ipv6
    end

    test "returns error when token is invalid" do
      attrs = connect_attrs(token: "foo")
      connect_info = build_connect_info()
      assert connect(Socket, attrs, connect_info: connect_info) == {:error, :invalid_token}
    end

    test "refuses a gateway of a disabled account without creating it" do
      account = disabled_account_fixture()
      site = site_fixture(account: account)
      token = gateway_token_fixture(account: account, site: site) |> encode_gateway_token()

      assert connect(Socket, connect_attrs(token: token), connect_info: build_connect_info(token: token)) ==
               {:error, :invalid_token}

      assert Repo.aggregate(Portal.Device, :count, :id) == 0
    end

    test "connects a gateway with a single-owner token" do
      account = account_fixture()
      site = site_fixture(account: account)
      gateway = gateway_fixture(account: account, site: site)
      token = gateway_token_fixture(gateway: gateway)
      encrypted_secret = encode_gateway_token(token)

      attrs = connect_attrs(token: encrypted_secret)
      connect_info = build_connect_info()

      assert {:ok, socket} = connect(Socket, attrs, connect_info: connect_info)

      # The token identifies the gateway directly; the reported external_id
      # is ignored for identification
      assert socket.assigns.gateway.id == gateway.id
      assert socket.assigns.site.id == site.id
      assert socket.assigns.gateway.token_id == token.id
    end

    test "takes a single-owner gateway's site from its assignment" do
      account = account_fixture()
      gateway = gateway_fixture(account: account)
      other_site = site_fixture(account: account)

      Portal.Repo.update_all(
        from(sd in Portal.SiteDevice, where: sd.account_id == ^account.id and sd.device_id == ^gateway.id),
        set: [site_id: other_site.id]
      )

      token = gateway_token_fixture(gateway: gateway)
      attrs = connect_attrs(token: encode_gateway_token(token))

      assert {:ok, socket} = connect(Socket, attrs, connect_info: build_connect_info())
      assert socket.assigns.site.id == other_site.id
    end

    test "single-owner connect persists the reported firezone_id when blank" do
      account = account_fixture()
      site = site_fixture(account: account)
      gateway = gateway_fixture(account: account, site: site)

      gateway =
        gateway
        |> Ecto.Changeset.change(firezone_id: nil)
        |> Portal.Repo.update!()

      token = gateway_token_fixture(gateway: gateway)

      attrs = connect_attrs(token: encode_gateway_token(token), external_id: "reported-id")

      assert {:ok, socket} = connect(Socket, attrs, connect_info: build_connect_info())
      assert socket.assigns.gateway.firezone_id == "reported-id"
    end

    test "single-owner connect updates the reported firezone_id and hardware metadata without changing its name" do
      account = account_fixture()
      site = site_fixture(account: account)

      gateway =
        gateway_fixture(
          account: account,
          site: site,
          name: "old-name",
          device_serial: "old-serial",
          device_uuid: "old-uuid"
        )

      token = gateway_token_fixture(gateway: gateway)

      attrs =
        connect_attrs(
          token: encode_gateway_token(token),
          external_id: "different-id",
          name: "new-name",
          device_serial: "new-serial",
          device_uuid: "new-uuid"
        )

      assert {:ok, socket} = connect(Socket, attrs, connect_info: build_connect_info())
      assert socket.assigns.gateway.firezone_id == "different-id"
      assert socket.assigns.gateway.name == "old-name"
      assert socket.assigns.gateway.device_serial == "new-serial"
      assert socket.assigns.gateway.device_uuid == "new-uuid"

      persisted = Portal.Repo.get_by!(Portal.Device, account_id: account.id, id: gateway.id)
      assert persisted.firezone_id == "different-id"
      assert persisted.name == "old-name"
      assert persisted.device_serial == "new-serial"
      assert persisted.device_uuid == "new-uuid"
    end

    test "single-owner connect preserves metadata the gateway omits" do
      account = account_fixture()
      site = site_fixture(account: account)

      gateway =
        gateway_fixture(
          account: account,
          site: site,
          name: "stored-name",
          device_serial: "stored-serial",
          device_uuid: "stored-uuid"
        )

      token = gateway_token_fixture(gateway: gateway)
      attrs = connect_attrs(token: encode_gateway_token(token), external_id: gateway.firezone_id)

      assert {:ok, socket} = connect(Socket, attrs, connect_info: build_connect_info())
      assert socket.assigns.gateway.name == "stored-name"
      assert socket.assigns.gateway.device_serial == "stored-serial"
      assert socket.assigns.gateway.device_uuid == "stored-uuid"
    end

    test "single-owner connect keeps the firezone_id when none is reported" do
      account = account_fixture()
      site = site_fixture(account: account)
      gateway = gateway_fixture(account: account, site: site)
      token = gateway_token_fixture(gateway: gateway)

      attrs =
        connect_attrs(token: encode_gateway_token(token))
        |> Map.drop(["external_id", "firezone_id"])

      assert {:ok, socket} = connect(Socket, attrs, connect_info: build_connect_info())
      assert socket.assigns.gateway.firezone_id == gateway.firezone_id
    end

    test "single-owner connect keeps its firezone_id when another gateway in the site holds the reported one" do
      account = account_fixture()
      site = site_fixture(account: account)
      holder = gateway_fixture(account: account, site: site)
      gateway = gateway_fixture(account: account, site: site)
      token = gateway_token_fixture(gateway: gateway)

      attrs = connect_attrs(token: encode_gateway_token(token), external_id: holder.firezone_id)

      assert {:ok, socket} = connect(Socket, attrs, connect_info: build_connect_info())
      assert socket.assigns.gateway.id == gateway.id
      assert Repo.get_by!(Portal.Device, id: gateway.id).firezone_id == gateway.firezone_id

      site_token = gateway_token_fixture(account: account, site: site)
      attrs = connect_attrs(token: encode_gateway_token(site_token), external_id: holder.firezone_id)

      assert {:ok, socket} = connect(Socket, attrs, connect_info: build_connect_info())
      assert socket.assigns.gateway.id == holder.id
    end

    test "single-owner connect keeps its firezone_id when a gateway in another site holds the reported one" do
      account = account_fixture()
      other_gateway = gateway_fixture(account: account)
      gateway = gateway_fixture(account: account)
      token = gateway_token_fixture(gateway: gateway)

      attrs =
        connect_attrs(token: encode_gateway_token(token), external_id: other_gateway.firezone_id)

      assert {:ok, socket} = connect(Socket, attrs, connect_info: build_connect_info())
      assert socket.assigns.gateway.id == gateway.id
      assert Repo.get_by!(Portal.Device, id: gateway.id).firezone_id == gateway.firezone_id
    end

    test "site-token connect moves an offline gateway from another site" do
      account = account_fixture()
      old_site = site_fixture(account: account)
      new_site = site_fixture(account: account)
      gateway = gateway_fixture(account: account, site: old_site)
      authorization = policy_authorization_fixture(account: account, gateway: gateway, site: old_site)
      token = gateway_token_fixture(account: account, site: new_site)
      attrs = connect_attrs(token: encode_gateway_token(token), external_id: gateway.firezone_id)

      assert {:ok, socket} = connect(Socket, attrs, connect_info: build_connect_info())
      assert socket.assigns.gateway.id == gateway.id
      assert socket.assigns.site.id == new_site.id

      assert [%Portal.SiteDevice{site_id: site_id}] =
               Repo.all(from(sd in Portal.SiteDevice, where: sd.device_id == ^gateway.id))

      assert site_id == new_site.id
      refute Repo.get_by(Portal.PolicyAuthorization, id: authorization.id)
    end

    test "site-token connect refuses an online gateway in another site" do
      account = account_fixture()
      old_site = site_fixture(account: account)
      gateway = gateway_fixture(account: account, site: old_site)
      token = gateway_token_fixture(account: account, site: site_fixture(account: account))
      attrs = connect_attrs(token: encode_gateway_token(token), external_id: gateway.firezone_id)

      :ok = Portal.PG.join(gateway.id)

      assert {:error, :conflict} = connect(Socket, attrs, connect_info: build_connect_info())

      assert [%Portal.SiteDevice{site_id: site_id}] =
               Repo.all(from(sd in Portal.SiteDevice, where: sd.device_id == ^gateway.id))

      assert site_id == old_site.id
    end

    test "site-token connect picks the oldest gateway when two in the site share a firezone_id" do
      account = account_fixture()
      site = site_fixture(account: account)
      oldest = gateway_fixture(account: account, site: site)
      newest = gateway_fixture(account: account, site: site)

      Repo.update_all(
        from(d in "devices", where: d.id == type(^newest.id, Ecto.UUID)),
        set: [firezone_id_exempt: true]
      )

      newest
      |> Ecto.Changeset.change(
        firezone_id: oldest.firezone_id,
        inserted_at: DateTime.add(oldest.inserted_at, 1, :second)
      )
      |> Repo.update!()

      token = gateway_token_fixture(account: account, site: site)
      attrs = connect_attrs(token: encode_gateway_token(token), external_id: oldest.firezone_id)

      assert {:ok, socket} = connect(Socket, attrs, connect_info: build_connect_info())
      assert socket.assigns.gateway.id == oldest.id
    end

    test "site-token connect keeps exempt gateways sharing a firezone_id across sites apart" do
      account = account_fixture()
      site_a = site_fixture(account: account)
      site_b = site_fixture(account: account)
      gateway_a = gateway_fixture(account: account, site: site_a)
      gateway_b = gateway_fixture(account: account, site: site_b)

      Repo.update_all(
        from(d in "devices", where: d.id == type(^gateway_b.id, Ecto.UUID)),
        set: [firezone_id_exempt: true]
      )

      gateway_b
      |> Ecto.Changeset.change(firezone_id: gateway_a.firezone_id)
      |> Repo.update!()

      token_a = gateway_token_fixture(account: account, site: site_a)
      attrs_a = connect_attrs(token: encode_gateway_token(token_a), external_id: gateway_a.firezone_id)
      assert {:ok, socket_a} = connect(Socket, attrs_a, connect_info: build_connect_info())
      assert socket_a.assigns.gateway.id == gateway_a.id

      :ok = Portal.PG.join(gateway_a.id)

      token_b = gateway_token_fixture(account: account, site: site_b)
      attrs_b = connect_attrs(token: encode_gateway_token(token_b), external_id: gateway_a.firezone_id)
      assert {:ok, socket_b} = connect(Socket, attrs_b, connect_info: build_connect_info())
      assert socket_b.assigns.gateway.id == gateway_b.id
      assert socket_b.assigns.site.id == site_b.id

      assert [%Portal.SiteDevice{site_id: site_a_id}] =
               Repo.all(from(sd in Portal.SiteDevice, where: sd.device_id == ^gateway_a.id))

      assert [%Portal.SiteDevice{site_id: site_b_id}] =
               Repo.all(from(sd in Portal.SiteDevice, where: sd.device_id == ^gateway_b.id))

      assert {site_a_id, site_b_id} == {site_a.id, site_b.id}
    end

    test "site-token connect creates one gateway and one site assignment" do
      account = account_fixture()
      site = site_fixture(account: account)
      token = gateway_token_fixture(account: account, site: site)
      attrs = connect_attrs(token: encode_gateway_token(token), external_id: "new-host")

      assert {:ok, first} = connect(Socket, attrs, connect_info: build_connect_info())
      assert {:ok, second} = connect(Socket, attrs, connect_info: build_connect_info())
      assert first.assigns.gateway.id == second.assigns.gateway.id
      assert second.assigns.site.id == site.id

      assert [%Portal.SiteDevice{site_id: site_id}] =
               Repo.all(
                 from(sd in Portal.SiteDevice,
                   where: sd.account_id == ^account.id and sd.device_id == ^first.assigns.gateway.id
                 )
               )

      assert site_id == site.id
    end

    test "rejects a single-owner token whose gateway has no site" do
      account = account_fixture()
      gateway = gateway_fixture(account: account)
      token = gateway_token_fixture(gateway: gateway)

      Repo.delete_all(
        from(sd in Portal.SiteDevice, where: sd.account_id == ^account.id and sd.device_id == ^gateway.id)
      )

      attrs = connect_attrs(token: encode_gateway_token(token))

      assert {:error, _reason} = connect(Socket, attrs, connect_info: build_connect_info())
      assert Repo.get_by(Portal.Device, id: gateway.id)
    end

    test "rejects a single-owner token rotated past the grace period" do
      gateway = gateway_fixture()

      token =
        gateway_token_fixture(
          gateway: gateway,
          rotated_at: DateTime.add(DateTime.utc_now(), -5, :hour)
        )

      attrs = connect_attrs(token: encode_gateway_token(token))

      assert {:error, :invalid_token} =
               connect(Socket, attrs, connect_info: build_connect_info())
    end

    test "accepts a single-owner token rotated within the grace period" do
      gateway = gateway_fixture()
      token = gateway_token_fixture(gateway: gateway, rotated_at: DateTime.utc_now())

      attrs = connect_attrs(token: encode_gateway_token(token))

      assert {:ok, socket} = connect(Socket, attrs, connect_info: build_connect_info())
      assert socket.assigns.gateway.id == gateway.id
    end

    test "rejects a single-owner token whose gateway was deleted" do
      gateway = gateway_fixture()
      token = gateway_token_fixture(gateway: gateway)
      encrypted_secret = encode_gateway_token(token)

      Portal.Repo.delete!(gateway)

      attrs = connect_attrs(token: encrypted_secret)

      assert {:error, :invalid_token} =
               connect(Socket, attrs, connect_info: build_connect_info())
    end

    test "rejects connection when the gateway is already connected" do
      account = account_fixture()
      site = site_fixture(account: account)
      gateway = gateway_fixture(account: account, site: site)
      token = gateway_token_fixture(gateway: gateway)

      # Simulate a live channel holding the gateway id
      :ok = Portal.PG.join(gateway.id)

      attrs = connect_attrs(token: encode_gateway_token(token))

      assert {:error, :conflict} = connect(Socket, attrs, connect_info: build_connect_info())
    end

    test "rejects reconnect for an already-connected multi-owner gateway" do
      account = account_fixture()
      site = site_fixture(account: account)
      gateway = gateway_fixture(account: account, site: site)
      token = gateway_token_fixture(account: account, site: site)

      :ok = Portal.PG.join(gateway.id)

      attrs = connect_attrs(token: encode_gateway_token(token), external_id: gateway.firezone_id)

      assert {:error, :conflict} = connect(Socket, attrs, connect_info: build_connect_info())
    end

    test "connecting with the replacement token deletes the rotated one" do
      gateway = gateway_fixture()
      rotated = gateway_token_fixture(gateway: gateway, rotated_at: DateTime.utc_now())
      active = gateway_token_fixture(gateway: gateway)

      attrs = connect_attrs(token: encode_gateway_token(active))

      assert {:ok, _socket} = connect(Socket, attrs, connect_info: build_connect_info())

      refute Portal.Repo.get_by(Portal.DeviceToken,
               account_id: rotated.account_id,
               id: rotated.id
             )
    end

    test "rate limits repeated connection attempts from same IP and token" do
      token = gateway_token_fixture()
      encrypted_secret = encode_gateway_token(token)

      attrs = connect_attrs(token: encrypted_secret)

      # Use a unique IP for this test to avoid interference with other tests
      ip = unique_ip()
      connect_info = build_connect_info(ip: ip, token: encrypted_secret)

      # First connection should succeed
      assert {:ok, _socket} = connect(Socket, attrs, connect_info: connect_info)

      # Subsequent connections with same IP and token should be rate limited.
      # The rate limiter uses a 1 token/second bucket, so we try multiple times
      # to ensure we hit the rate limit even if we cross a second boundary.
      rate_limited =
        Enum.any?(1..3, fn _ ->
          connect(Socket, attrs, connect_info: connect_info) == {:error, :rate_limit}
        end)

      assert rate_limited, "Expected at least one connection attempt to be rate limited"
    end

    test "uses socket rate limit config overrides for repeated connection attempts" do
      Portal.Config.put_env_override(:portal, PortalAPI.Sockets.RateLimit,
        refill_rate: 1,
        capacity: 3
      )

      token = gateway_token_fixture()
      encrypted_secret = encode_gateway_token(token)

      attrs = connect_attrs(token: encrypted_secret)
      ip = unique_ip()
      connect_info = build_connect_info(ip: ip, token: encrypted_secret)

      # All 3 connections should succeed, proving capacity=3 is applied
      assert {:ok, _socket} = connect(Socket, attrs, connect_info: connect_info)
      assert {:ok, _socket} = connect(Socket, attrs, connect_info: connect_info)
      assert {:ok, _socket} = connect(Socket, attrs, connect_info: connect_info)

      # Subsequent connections should be rate limited. Use Enum.any? to avoid
      # flakiness from crossing second boundaries with the slow (1/s) refill rate.
      rate_limited =
        Enum.any?(1..3, fn _ ->
          connect(Socket, attrs, connect_info: connect_info) == {:error, :rate_limit}
        end)

      assert rate_limited, "Expected at least one connection attempt to be rate limited"
    end

    test "allows connections from different IPs with same token" do
      token = gateway_token_fixture()
      encrypted_secret = encode_gateway_token(token)

      attrs = connect_attrs(token: encrypted_secret)

      ip1 = unique_ip()
      ip2 = unique_ip()

      connect_info_1 = build_connect_info(ip: ip1, token: encrypted_secret)
      connect_info_2 = build_connect_info(ip: ip2, token: encrypted_secret)

      # Both connections from different IPs should succeed
      assert {:ok, _socket} = connect(Socket, attrs, connect_info: connect_info_1)
      assert {:ok, _socket} = connect(Socket, attrs, connect_info: connect_info_2)
    end

    test "allows connections from same IP with different tokens" do
      account = account_fixture()
      site = site_fixture(account: account)

      token1 = gateway_token_fixture(account: account, site: site)
      encrypted_secret1 = encode_gateway_token(token1)

      token2 = gateway_token_fixture(account: account, site: site)
      encrypted_secret2 = encode_gateway_token(token2)

      ip = unique_ip()

      attrs1 = connect_attrs(token: encrypted_secret1)
      attrs2 = connect_attrs(token: encrypted_secret2)

      connect_info_1 = build_connect_info(ip: ip, token: encrypted_secret1)
      connect_info_2 = build_connect_info(ip: ip, token: encrypted_secret2)

      # Both connections with different tokens should succeed
      assert {:ok, _socket} = connect(Socket, attrs1, connect_info: connect_info_1)
      assert {:ok, _socket} = connect(Socket, attrs2, connect_info: connect_info_2)
    end
  end

  describe "connect/3 device key" do
    setup do
      Portal.Config.put_env_override(:portal, :mtls_external_url, "https://mtls.firezone.test/")
      account = account_fixture()
      site = site_fixture(account: account)
      token = gateway_token_fixture(account: account, site: site) |> encode_gateway_token()
      %{account: account, site: site, token: token, key: Portal.DeviceCAFixtures.device_key()}
    end

    test "finds the gateway by its key", %{account: account, site: site, key: key, token: token} do
      assert {:ok, socket} = key_connect(account, key, token, external_id: "fz-1")
      gateway = Repo.get_by!(Portal.Device, id: socket.assigns.gateway.id)
      assert gateway.key_hash == key.key_hash
      assert socket.assigns.site.id == site.id

      assert {:ok, again} = key_connect(account, key, token, external_id: "fz-2")
      assert again.assigns.gateway.id == gateway.id
    end

    test "claims the site's gateway with the reported firezone_id and no key", %{
      account: account,
      site: site,
      key: key,
      token: token
    } do
      existing = gateway_fixture(account: account, site: site, firezone_id: "fz-1")

      assert {:ok, socket} = key_connect(account, key, token, external_id: "fz-1")
      assert socket.assigns.gateway.id == existing.id
      assert Repo.get_by!(Portal.Device, id: existing.id).key_hash == key.key_hash
    end

    test "never moves a gateway of another site", %{account: account, key: key, token: token} do
      other_site = site_fixture(account: account)
      other = gateway_fixture(account: account, site: other_site, firezone_id: "fz-1")

      assert {:ok, socket} = key_connect(account, key, token, external_id: "fz-1")
      refute socket.assigns.gateway.id == other.id
      assert is_nil(Repo.get_by!(Portal.Device, id: other.id).key_hash)

      other_token = gateway_token_fixture(account: account, site: other_site) |> encode_gateway_token()
      assert key_connect(account, key, other_token, external_id: "fz-1") == {:error, :device_key_conflict}
    end

    test "a connect without the key never finds a gateway with a key", %{account: account, key: key, token: token} do
      attrs = connect_attrs(external_id: "fz-1")
      assert {:ok, keyed} = connect(Socket, attrs, connect_info: key_connect_info(account, key, token))
      assert {:ok, unkeyed} = connect(Socket, attrs, connect_info: build_connect_info(token: token))

      refute unkeyed.assigns.gateway.id == keyed.assigns.gateway.id
      assert is_nil(unkeyed.assigns.gateway.key_hash)
    end

    test "a newer connection with the key replaces the first", %{account: account, key: key, token: token} do
      assert {:ok, socket} = key_connect(account, key, token, external_id: "fz-1")
      :ok = Portal.PG.join(socket.assigns.gateway.id)

      assert {:ok, next} = key_connect(account, key, token, external_id: "fz-1")
      assert next.assigns.gateway.id == socket.assigns.gateway.id
    end

    test "does not claim a gateway that is connected without a key", %{
      account: account,
      site: site,
      key: key,
      token: token
    } do
      existing = gateway_fixture(account: account, site: site, firezone_id: "fz-1")
      :ok = Portal.PG.join(existing.id)

      assert key_connect(account, key, token, external_id: "fz-1") == {:error, :conflict}
      assert is_nil(Repo.get_by!(Portal.Device, id: existing.id).key_hash)
    end

    test "a token for one gateway does not bind a key while it is connected without one", %{
      account: account,
      site: site,
      key: key
    } do
      gateway = gateway_fixture(account: account, site: site)
      token = gateway_token_fixture(gateway: gateway) |> encode_gateway_token()
      :ok = Portal.PG.join(gateway.id)

      assert key_connect(account, key, token) == {:error, :conflict}
      assert is_nil(Repo.get_by!(Portal.Device, id: gateway.id).key_hash)
    end

    test "a new key with the firezone_id of a keyed gateway gets a new gateway", %{
      account: account,
      key: key,
      token: token
    } do
      assert {:ok, first} = key_connect(account, key, token, external_id: "fz-1")

      next_key = Portal.DeviceCAFixtures.device_key()
      assert {:ok, next} = key_connect(account, next_key, token, external_id: "fz-1")

      refute next.assigns.gateway.id == first.assigns.gateway.id
      assert Repo.get_by!(Portal.Device, id: first.assigns.gateway.id).key_hash == key.key_hash
    end

    test "refuses a certificate from another CA on the mTLS host", %{account: account, key: key, token: token} do
      certificate = Portal.DeviceCAFixtures.device_certificate(account_fixture(), key)

      info = fn ->
        build_connect_info(token: token, host: "mtls.firezone.test", client_cert: certificate)
      end

      assert connect(Socket, connect_attrs([]), connect_info: info.()) == {:error, :device_untrusted}
      assert {:ok, _ca} = Portal.DeviceCA.ensure(account.id)
      assert connect(Socket, connect_attrs([]), connect_info: info.()) == {:error, :device_untrusted}
    end

    test "refuses a certificate from an earlier CA of the account", %{account: account, key: key, token: token} do
      info = key_connect_info(account, key, token)
      Portal.DeviceCertificateAuthority |> Repo.get_by!(account_id: account.id) |> Repo.delete!()
      {:ok, _ca} = Portal.DeviceCA.ensure(account.id)

      assert connect(Socket, connect_attrs([]), connect_info: info) == {:error, :device_certificate_invalid}
    end

    test "a token for one gateway binds the key to that gateway", %{account: account, site: site, key: key} do
      gateway = gateway_fixture(account: account, site: site)
      token = gateway_token_fixture(gateway: gateway) |> encode_gateway_token()

      assert {:ok, socket} = key_connect(account, key, token)
      assert socket.assigns.gateway.id == gateway.id
      assert socket.assigns.site.id == site.id
      assert Repo.get_by!(Portal.Device, id: gateway.id).key_hash == key.key_hash

      assert {:ok, _socket} = key_connect(account, key, token)

      assert connect(Socket, connect_attrs([]), connect_info: build_connect_info(token: token)) ==
               {:error, :device_certificate_required}

      assert key_connect(account, Portal.DeviceCAFixtures.device_key(), token) ==
               {:error, :device_key_conflict}
    end

    test "a token for one gateway refuses the key of another gateway", %{
      account: account,
      site: site,
      key: key,
      token: token
    } do
      assert {:ok, _socket} = key_connect(account, key, token)
      gateway = gateway_fixture(account: account, site: site)
      bound_token = gateway_token_fixture(gateway: gateway) |> encode_gateway_token()

      assert key_connect(account, key, bound_token) == {:error, :device_key_conflict}
      assert is_nil(Repo.get_by!(Portal.Device, id: gateway.id).key_hash)
    end
  end

  describe "connect/3 enrollment limit" do
    setup do
      Portal.Config.put_env_override(:portal, PortalAPI.Sockets.RateLimit,
        refill_rate: 100_000,
        capacity: 100_000
      )

      account = account_fixture()
      site = site_fixture(account: account)
      token = gateway_token_fixture(account: account, site: site, enrollment_limit: 1)
      %{account: account, site: site, token: token, encoded: encode_gateway_token(token)}
    end

    test "refuses a new gateway at the limit and keeps the enrolled one", %{token: token, encoded: encoded} do
      info = build_connect_info(token: encoded)
      attrs = connect_attrs(external_id: "fz-1")
      assert {:ok, first} = connect(Socket, attrs, connect_info: info)
      assert Repo.get_by!(Portal.Device, id: first.assigns.gateway.id).enrolled_token_id == token.id

      assert connect(Socket, connect_attrs(external_id: "fz-2"), connect_info: info) ==
               {:error, :enrollment_limit_reached}

      assert {:ok, again} = connect(Socket, attrs, connect_info: info)
      assert again.assigns.gateway.id == first.assigns.gateway.id
    end

    test "deleting a gateway frees its place", %{encoded: encoded} do
      info = build_connect_info(token: encoded)
      assert {:ok, first} = connect(Socket, connect_attrs(external_id: "fz-1"), connect_info: info)
      Repo.delete!(first.assigns.gateway)

      assert {:ok, _socket} = connect(Socket, connect_attrs(external_id: "fz-2"), connect_info: info)
    end

    test "claiming a gateway that already exists takes no place", %{account: account, site: site, encoded: encoded} do
      Portal.Config.put_env_override(:portal, :mtls_external_url, "https://mtls.firezone.test/")
      existing = gateway_fixture(account: account, site: site, firezone_id: "fz-1")
      assert {:ok, claimed} = key_connect(account, Portal.DeviceCAFixtures.device_key(), encoded, external_id: "fz-1")
      assert claimed.assigns.gateway.id == existing.id

      assert {:ok, _socket} = key_connect(account, Portal.DeviceCAFixtures.device_key(), encoded, external_id: "fz-2")

      assert key_connect(account, Portal.DeviceCAFixtures.device_key(), encoded, external_id: "fz-3") ==
               {:error, :enrollment_limit_reached}
    end
  end

  describe "id/1" do
    test "creates a channel for a gateway" do
      subject = subject_fixture(type: :client)
      socket = socket(PortalAPI.Gateway.Socket, "", %{token_id: subject.credential.id})

      assert id(socket) == "socket:#{subject.credential.id}"
    end
  end

  defp key_connect(account, key, token, attrs \\ []) do
    connect(Socket, connect_attrs(attrs), connect_info: key_connect_info(account, key, token))
  end

  defp key_connect_info(account, key, token) do
    build_connect_info(
      token: token,
      host: "mtls.firezone.test",
      client_cert: Portal.DeviceCAFixtures.device_certificate(account, key)
    )
  end

  defp connect_attrs(attrs) do
    valid_gateway_attrs()
    |> then(fn attrs -> %{external_id: attrs.firezone_id, public_key: attrs.public_key} end)
    |> Map.merge(Enum.into(attrs, %{}))
    |> Enum.into(%{}, fn {k, v} -> {to_string(k), v} end)
  end
end
