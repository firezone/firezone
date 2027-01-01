defmodule PortalAPI.Client.Channel.ResolveDeviceDomainTest do
  use PortalAPI.Client.ChannelCase, async: true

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
end
