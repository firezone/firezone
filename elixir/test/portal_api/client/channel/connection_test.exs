defmodule PortalAPI.Client.Channel.ConnectionTest do
  use PortalAPI.Client.ChannelCase, async: true

  describe "handle_in/3 prepare_connection" do
    test "returns error when resource is not found", %{client: client, subject: subject} do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      ref = push(socket, "prepare_connection", %{"resource_id" => Ecto.UUID.generate()})
      assert_reply ref, :error, %{reason: :not_found}
    end

    test "returns error when all gateways are offline", %{
      client: client,
      subject: subject,
      dns_resource: resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      ref = push(socket, "prepare_connection", %{"resource_id" => resource.id})
      assert_reply ref, :error, %{reason: :offline}
    end

    test "returns error when client has no policy allowing access to resource", %{
      account: account,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      resource = resource_fixture(account: account)

      gateway = gateway_fixture(account: account) |> Repo.preload(:site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      attrs = %{
        "resource_id" => resource.id
      }

      ref = push(socket, "prepare_connection", attrs)
      assert_reply ref, :error, %{reason: :not_found}
    end

    test "returns error when all gateways connected to the resource are offline", %{
      account: account,
      client: client,
      subject: subject,
      dns_resource: resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      gateway = gateway_fixture(account: account) |> Repo.preload(:site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      ref = push(socket, "prepare_connection", %{"resource_id" => resource.id})
      assert_reply ref, :error, %{reason: :offline}
    end

    test "returns online gateway connected to the resource", %{
      account: account,
      client: client,
      subject: subject,
      dns_resource: resource,
      gateway: gateway,
      global_relay: global_relay
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      :ok = Portal.Presence.Relays.connect(global_relay)

      gateway = Repo.preload(gateway, :site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      ref = push(socket, "prepare_connection", %{"resource_id" => resource.id})
      resource_id = resource.id

      assert_reply ref, :ok, %{
        gateway_id: gateway_id,
        gateway_remote_ip: gateway_last_seen_remote_ip,
        resource_id: ^resource_id,
        site_id: site_id
      }

      assert gateway_id == gateway.id
      assert site_id == gateway.site.id
      assert %Postgrex.INET{address: address} = gateway_last_seen_remote_ip
      assert address == {100, 64, 0, 1}
    end

    test "does not return gateways that do not support the resource", %{
      account: account,
      client: client,
      subject: subject,
      dns_resource: dns_resource,
      internet_resource: internet_resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      gateway = gateway_fixture(account: account) |> Repo.preload(:site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      ref = push(socket, "prepare_connection", %{"resource_id" => dns_resource.id})
      assert_reply ref, :error, %{reason: :offline}

      ref = push(socket, "prepare_connection", %{"resource_id" => internet_resource.id})
      assert_reply ref, :error, %{reason: :offline}
    end

    test "returns gateway that support the DNS resource address syntax", %{
      account: account,
      client: client,
      subject: subject,
      group: group,
      membership: membership,
      global_relay: global_relay
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      :ok = Portal.Presence.Relays.connect(global_relay)

      site = site_fixture(account: account)

      gateway =
        gateway_fixture(
          account: account,
          site: site,
          last_seen_user_agent: "iOS/12.5 (iPhone) connlib/1.1.0",
          last_seen_version: "1.1.0"
        )
        |> Repo.preload(:site)

      resource =
        dns_resource_fixture(
          address: "foo.*.example.com",
          account: account,
          site: site
        )

      policy =
        policy_fixture(
          account: account,
          group: group,
          resource: resource
        )

      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      ref = push(socket, "prepare_connection", %{"resource_id" => resource.id})
      resource_id = resource.id

      assert_reply ref, :error, %{reason: :not_found}

      gateway =
        gateway_fixture(
          account: account,
          site: site,
          last_seen_user_agent: "iOS/12.5 (iPhone) connlib/1.2.0",
          last_seen_version: "1.2.0"
        )
        |> Repo.preload(:site)

      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)
      :ok = PG.register(gateway.id)

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: resource
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: 101,
        op: :insert,
        struct: policy
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: 102,
        op: :insert,
        struct: membership
      })

      ref = push(socket, "prepare_connection", %{"resource_id" => resource.id})

      assert_reply ref, :ok, %{
        gateway_id: gateway_id,
        gateway_remote_ip: gateway_last_seen_remote_ip,
        resource_id: ^resource_id
      }

      assert gateway_id == gateway.id
      assert %Postgrex.INET{address: address} = gateway_last_seen_remote_ip
      assert address == {100, 64, 0, 1}
    end

    test "returns gateway that support Internet resources", %{
      account: account,
      client: client,
      subject: subject,
      internet_site: internet_site,
      internet_resource: resource,
      global_relay: global_relay
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}

      account =
        update_account(account,
          features: %{
            internet_resource: true
          }
        )

      :ok = Portal.Presence.Relays.connect(global_relay)

      gateway =
        gateway_fixture(
          account: account,
          site: internet_site,
          last_seen_user_agent: "iOS/12.5 connlib/1.2.0",
          last_seen_version: "1.2.0"
        )
        |> Repo.preload(:site)

      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      ref = push(socket, "prepare_connection", %{"resource_id" => resource.id})
      resource_id = resource.id

      assert_reply ref, :error, %{reason: :version_mismatch}

      gateway =
        gateway_fixture(
          account: account,
          site: internet_site,
          last_seen_user_agent: "iOS/12.5 connlib/1.3.0",
          last_seen_version: "1.3.0"
        )
        |> Repo.preload(:site)

      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      ref = push(socket, "prepare_connection", %{"resource_id" => resource.id})

      assert_reply ref, :ok, %{
        gateway_id: gateway_id,
        gateway_remote_ip: gateway_last_seen_remote_ip,
        resource_id: ^resource_id
      }

      assert gateway_id == gateway.id
      assert %Postgrex.INET{address: address} = gateway_last_seen_remote_ip
      assert address == {100, 64, 0, 1}
    end

    test "works with service accounts", %{
      account: account,
      dns_resource: resource,
      gateway: gateway,
      global_relay: global_relay,
      group: group
    } do
      actor = actor_fixture(type: :service_account, account: account)
      client = client_fixture(account: account, actor: actor) |> fetch_device!()
      membership_fixture(account: account, actor: actor, group: group)

      identity = identity_fixture(account: account, actor: actor)
      subject = subject_fixture(account: account, actor: actor, identity: identity)

      {:ok, _reply, socket} =
        PortalAPI.Client.Socket
        |> socket("client:#{client.id}", %{
          client: with_session(client, subject, nil),
          session_ref: make_ref(),
          subject: subject,
          client_version: nil
        })
        |> subscribe_and_join(PortalAPI.Client.Channel, "client")

      assert_push "init", %{resources: _, relays: _, interface: _}

      :ok =
        Portal.Presence.Relays.connect(global_relay)

      gateway = Repo.preload(gateway, :site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      ref = push(socket, "prepare_connection", %{"resource_id" => resource.id})

      assert_reply ref, :ok, %{}
    end

    test "selects compatible gateway versions", %{
      account: account,
      site: site,
      dns_resource: resource,
      subject: subject,
      client: client,
      global_relay: global_relay
    } do
      :ok =
        Portal.Presence.Relays.connect(global_relay)

      client_version = "1.2.55"

      gateway =
        gateway_fixture(
          account: account,
          site: site,
          last_seen_user_agent: "Linux/24.04 connlib/1.0.412",
          last_seen_version: "1.0.412"
        )
        |> Repo.preload(:site)

      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      {:ok, _reply, socket} =
        PortalAPI.Client.Socket
        |> socket("client:#{client.id}", %{
          client: with_session(client, subject, client_version),
          session_ref: make_ref(),
          subject: subject,
          client_version: client_version
        })
        |> subscribe_and_join(PortalAPI.Client.Channel, "client")

      assert_push "init", %{resources: _, relays: _, interface: _}

      ref = push(socket, "prepare_connection", %{"resource_id" => resource.id})

      assert_reply ref, :error, %{reason: :version_mismatch}

      gateway =
        gateway_fixture(
          account: account,
          site: site,
          last_seen_user_agent: "Linux/24.04 connlib/1.1.11",
          last_seen_version: "1.1.11"
        )
        |> Repo.preload(:site)

      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      ref = push(socket, "prepare_connection", %{"resource_id" => resource.id})

      assert_reply ref, :ok, %{}
    end

    test "returns :forbidden with violated_properties when all policies are violated", %{
      client: client,
      subject: subject,
      dns_resource: resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}

      :sys.replace_state(socket.channel_pid, fn state ->
        %{state | assigns: %{state.assigns | cache: %{state.assigns.cache | policies: %{}}}}
      end)

      ref = push(socket, "prepare_connection", %{"resource_id" => resource.id})
      assert_reply ref, :error, %{reason: :forbidden, violated_properties: _}
    end
  end

  describe "handle_in/3 reuse_connection" do
    test "returns error when resource is not found", %{
      client: client,
      subject: subject,
      gateway: gateway
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}

      attrs = %{
        "resource_id" => Ecto.UUID.generate(),
        "gateway_id" => gateway.id,
        "payload" => "DNS_Q"
      }

      ref = push(socket, "reuse_connection", attrs)
      assert_reply ref, :error, %{reason: :not_found}
    end

    test "returns error when gateway is not found", %{
      client: client,
      subject: subject,
      dns_resource: resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}

      attrs = %{
        "resource_id" => resource.id,
        "gateway_id" => Ecto.UUID.generate(),
        "payload" => "DNS_Q"
      }

      ref = push(socket, "reuse_connection", attrs)
      assert_reply ref, :error, %{reason: :offline}
    end

    test "returns offline when gateway is not connected to resource", %{
      account: account,
      client: client,
      subject: subject,
      dns_resource: resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      gateway = gateway_fixture(account: account) |> Repo.preload(:site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      attrs = %{
        "resource_id" => resource.id,
        "gateway_id" => gateway.id,
        "payload" => "DNS_Q"
      }

      ref = push(socket, "reuse_connection", attrs)
      assert_reply ref, :error, %{reason: :offline}
    end

    test "returns :not_found when resource is not in connectable_resources", %{
      account: account,
      client: client,
      group: group,
      membership: membership,
      site: site,
      gateway: gateway,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}

      resource =
        resource_fixture(
          account: account,
          site: site
        )

      policy =
        policy_fixture(
          account: account,
          group: group,
          resource: resource,
          conditions: [
            %{
              property: :remote_ip_location_region,
              operator: :is_not_in,
              values: [subject.context.remote_ip_location_region]
            }
          ]
        )

      attrs = %{
        "resource_id" => resource.id,
        "gateway_id" => gateway.id,
        "payload" => "DNS_Q"
      }

      gateway = Repo.preload(gateway, :site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)
      :ok = PG.register(gateway.id)

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: resource
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: policy
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: membership
      })

      # Synchronize: ensure all change messages are processed before pushing
      # :sys.get_state is synchronous and forces the GenServer to drain its mailbox
      :sys.get_state(socket.channel_pid)

      ref = push(socket, "reuse_connection", attrs)

      assert_reply ref,
                   :error,
                   %{
                     reason: :not_found
                   },
                   1_000
    end

    test "returns error when client has no policy allowing access to resource", %{
      account: account,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      resource = resource_fixture(account: account)

      gateway = gateway_fixture(account: account) |> Repo.preload(:site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      attrs = %{
        "resource_id" => resource.id,
        "gateway_id" => gateway.id,
        "payload" => "DNS_Q"
      }

      ref = push(socket, "reuse_connection", attrs)
      assert_reply ref, :error, %{reason: :not_found}
    end

    test "returns error when gateway is offline", %{
      client: client,
      subject: subject,
      dns_resource: resource,
      gateway: gateway
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}

      attrs = %{
        "resource_id" => resource.id,
        "gateway_id" => gateway.id,
        "payload" => "DNS_Q"
      }

      ref = push(socket, "reuse_connection", attrs)
      assert_reply ref, :error, %{reason: :offline}
    end

    test "broadcasts allow_access to the gateways and then returns connect message", %{
      account: account,
      dns_resource: resource,
      dns_resource_policy: policy,
      membership: membership,
      gateway: gateway,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      public_key = gateway.public_key
      resource_id = resource.id
      client_id = client.id

      gateway = Repo.preload(gateway, :site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)
      :ok = PG.register(gateway.id)

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: resource
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: 101,
        op: :insert,
        struct: policy
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: 102,
        op: :insert,
        struct: membership
      })

      # Synchronize: ensure all change messages are processed before pushing
      :sys.get_state(socket.channel_pid)

      attrs = %{
        "resource_id" => resource.id,
        "gateway_id" => gateway.id,
        "payload" => "DNS_Q"
      }

      ref = push(socket, "reuse_connection", attrs)

      assert_receive {:allow_access, {channel_pid, socket_ref}, payload}

      assert %{
               resource: recv_resource,
               client_id: recv_client_id,
               client_ipv4: _client_ipv4,
               client_ipv6: _client_ipv6,
               authorization_expires_at: authorization_expires_at,
               client_payload: "DNS_Q"
             } = payload

      assert recv_resource.id == Ecto.UUID.dump!(resource_id)
      assert recv_client_id == client_id
      assert authorization_expires_at == socket.assigns.subject.expires_at

      send(
        channel_pid,
        {:connect, socket_ref, Ecto.UUID.dump!(resource.id), gateway.public_key, "DNS_RPL"}
      )

      assert_reply ref, :ok, %{
        resource_id: ^resource_id,
        persistent_keepalive: 25,
        gateway_public_key: ^public_key,
        gateway_payload: "DNS_RPL"
      }
    end

    test "works with service accounts", %{
      account: account,
      dns_resource: resource,
      dns_resource_policy: policy,
      membership: membership,
      gateway: gateway,
      group: group
    } do
      actor = actor_fixture(type: :service_account, account: account)
      client = client_fixture(account: account, actor: actor) |> fetch_device!()
      membership_fixture(account: account, actor: actor, group: group)

      identity = identity_fixture(account: account, actor: actor)
      subject = subject_fixture(account: account, actor: actor, identity: identity)

      {:ok, _reply, socket} =
        PortalAPI.Client.Socket
        |> socket("client:#{client.id}", %{
          client: with_session(client, subject, nil),
          session_ref: make_ref(),
          subject: subject,
          client_version: nil
        })
        |> subscribe_and_join(PortalAPI.Client.Channel, "client")

      assert_push "init", %{resources: _, relays: _, interface: _}

      gateway = Repo.preload(gateway, :site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)
      Phoenix.PubSub.subscribe(PubSub, Portal.Sockets.socket_id(gateway_token.id))

      :ok = PG.register(gateway.id)

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: resource
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: policy
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: System.unique_integer([:positive, :monotonic]),
        op: :insert,
        struct: membership
      })

      # Synchronize: ensure all change messages are processed before pushing
      :sys.get_state(socket.channel_pid)

      push(socket, "reuse_connection", %{
        "resource_id" => resource.id,
        "gateway_id" => gateway.id,
        "payload" => "DNS_Q"
      })

      assert_receive {:allow_access, _refs, _payload}
    end

    test "returns :offline when gateway is in presence but not registered in PG", %{
      client: client,
      subject: subject,
      gateway: gateway,
      gateway_token: gateway_token,
      dns_resource: resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}

      gateway = Repo.preload(gateway, :site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)
      # Do NOT PG.register(gateway.id)

      ref =
        push(socket, "reuse_connection", %{
          "resource_id" => resource.id,
          "gateway_id" => gateway.id,
          "payload" => "DNS_Q"
        })

      assert_reply ref, :error, %{reason: :offline}
    end

    test "returns :forbidden with violated_properties when all policies are violated", %{
      client: client,
      subject: subject,
      gateway: gateway,
      dns_resource: resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}

      :sys.replace_state(socket.channel_pid, fn state ->
        %{state | assigns: %{state.assigns | cache: %{state.assigns.cache | policies: %{}}}}
      end)

      ref =
        push(socket, "reuse_connection", %{
          "resource_id" => resource.id,
          "gateway_id" => gateway.id,
          "payload" => "DNS_Q"
        })

      assert_reply ref, :error, %{reason: :forbidden, violated_properties: _}
    end
  end

  describe "handle_in/3 request_connection" do
    test "returns error when resource is not found", %{
      client: client,
      subject: subject,
      gateway: gateway
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}

      attrs = %{
        "resource_id" => Ecto.UUID.generate(),
        "gateway_id" => gateway.id,
        "client_payload" => "RTC_SD",
        "client_preshared_key" => "PSK"
      }

      ref = push(socket, "request_connection", attrs)
      assert_reply ref, :error, %{reason: :not_found}
    end

    test "returns error when gateway is not found", %{
      client: client,
      subject: subject,
      dns_resource: resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}

      attrs = %{
        "resource_id" => resource.id,
        "gateway_id" => Ecto.UUID.generate(),
        "client_payload" => "RTC_SD",
        "client_preshared_key" => "PSK"
      }

      ref = push(socket, "request_connection", attrs)
      assert_reply ref, :error, %{reason: :offline}
    end

    test "returns offline when gateway is not connected to resource", %{
      account: account,
      client: client,
      subject: subject,
      dns_resource: resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      gateway = gateway_fixture(account: account) |> Repo.preload(:site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      attrs = %{
        "resource_id" => resource.id,
        "gateway_id" => gateway.id,
        "client_payload" => "RTC_SD",
        "client_preshared_key" => "PSK"
      }

      ref = push(socket, "request_connection", attrs)
      assert_reply ref, :error, %{reason: :offline}
    end

    test "returns error when client has no policy allowing access to resource", %{
      account: account,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      resource = resource_fixture(account: account)

      gateway = gateway_fixture(account: account) |> Repo.preload(:site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      attrs = %{
        "resource_id" => resource.id,
        "gateway_id" => gateway.id,
        "client_payload" => "RTC_SD",
        "client_preshared_key" => "PSK"
      }

      ref = push(socket, "request_connection", attrs)
      assert_reply ref, :error, %{reason: :not_found}
    end

    test "returns not_found when resource is not in connectable_resources", %{
      account: account,
      client: client,
      group: group,
      membership: membership,
      site: site,
      gateway: gateway,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}

      resource =
        resource_fixture(
          account: account,
          site: site
        )

      policy =
        policy_fixture(
          account: account,
          group: group,
          resource: resource,
          conditions: [
            %{
              property: :remote_ip_location_region,
              operator: :is_not_in,
              values: [subject.context.remote_ip_location_region]
            }
          ]
        )

      attrs = %{
        "resource_id" => resource.id,
        "gateway_id" => gateway.id,
        "client_payload" => "RTC_SD",
        "client_preshared_key" => "PSK"
      }

      gateway = Repo.preload(gateway, :site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)

      :ok = PG.register(gateway.id)

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: resource
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: 101,
        op: :insert,
        struct: policy
      })

      send(socket.channel_pid, %Changes.Change{
        lsn: 102,
        op: :insert,
        struct: membership
      })

      # Synchronize: ensure all change messages are processed before pushing
      :sys.get_state(socket.channel_pid)

      ref = push(socket, "request_connection", attrs)

      assert_reply ref, :error, %{
        reason: :not_found
      }
    end

    test "returns error when gateway is offline", %{
      client: client,
      subject: subject,
      dns_resource: resource,
      gateway: gateway
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}

      attrs = %{
        "resource_id" => resource.id,
        "gateway_id" => gateway.id,
        "client_payload" => "RTC_SD",
        "client_preshared_key" => "PSK"
      }

      ref = push(socket, "request_connection", attrs)
      assert_reply ref, :error, %{reason: :offline}
    end

    test "broadcasts request_connection to the gateways and then returns connect message", %{
      account: account,
      dns_resource: resource,
      gateway: gateway,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}
      public_key = gateway.public_key
      resource_id = resource.id

      gateway = Repo.preload(gateway, :site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)
      PubSub.subscribe(Portal.Sockets.socket_id(gateway_token.id))

      :ok = PG.register(gateway.id)

      attrs = %{
        "resource_id" => resource.id,
        "gateway_id" => gateway.id,
        "client_payload" => "RTC_SD",
        "client_preshared_key" => "PSK"
      }

      ref = push(socket, "request_connection", attrs)

      assert_receive {:request_connection, {channel_pid, socket_ref}, payload}

      assert %{
               resource: recv_resource,
               client: recv_client,
               authorization_expires_at: authorization_expires_at
             } = payload

      assert recv_client.peer.preshared_key == "PSK"
      assert recv_client.payload == "RTC_SD"
      assert recv_resource.id == Ecto.UUID.dump!(resource_id)

      assert authorization_expires_at == socket.assigns.subject.expires_at

      send(
        channel_pid,
        {:connect, socket_ref, Ecto.UUID.dump!(resource.id), gateway.public_key, "FULL_RTC_SD"}
      )

      assert_reply ref, :ok, %{
        resource_id: ^resource_id,
        persistent_keepalive: 25,
        gateway_public_key: ^public_key,
        gateway_payload: "FULL_RTC_SD"
      }
    end

    test "works with service accounts", %{
      account: account,
      dns_resource: resource,
      gateway: gateway,
      group: group
    } do
      actor = actor_fixture(type: :service_account, account: account)
      client = client_fixture(account: account, actor: actor) |> fetch_device!()
      membership_fixture(account: account, actor: actor, group: group)

      identity = identity_fixture(account: account, actor: actor)
      subject = subject_fixture(account: account, actor: actor, identity: identity)

      {:ok, _reply, socket} =
        PortalAPI.Client.Socket
        |> socket("client:#{client.id}", %{
          client: with_session(client, subject, nil),
          session_ref: make_ref(),
          subject: subject,
          client_version: nil
        })
        |> subscribe_and_join(PortalAPI.Client.Channel, "client")

      assert_push "init", %{resources: _, relays: _, interface: _}

      gateway = Repo.preload(gateway, :site)
      gateway_token = gateway_token_fixture(account: account, site: gateway.site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)
      Phoenix.PubSub.subscribe(PubSub, Portal.Sockets.socket_id(gateway_token.id))

      :ok = PG.register(gateway.id)

      push(socket, "request_connection", %{
        "resource_id" => resource.id,
        "gateway_id" => gateway.id,
        "client_payload" => "RTC_SD",
        "client_preshared_key" => "PSK"
      })

      assert_receive {:request_connection, _refs, _payload}
    end

    test "returns :offline when gateway is in presence but not registered in PG", %{
      client: client,
      subject: subject,
      gateway: gateway,
      gateway_token: gateway_token,
      dns_resource: resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}

      gateway = Repo.preload(gateway, :site)
      :ok = connect_gateway_presence(gateway, gateway_token.id)
      # Do NOT PG.register(gateway.id)

      ref =
        push(socket, "request_connection", %{
          "resource_id" => resource.id,
          "gateway_id" => gateway.id,
          "client_payload" => "RTC_SD",
          "client_preshared_key" => "PSK"
        })

      assert_reply ref, :error, %{reason: :offline}
    end

    test "returns :forbidden with violated_properties when all policies are violated", %{
      client: client,
      subject: subject,
      gateway: gateway,
      dns_resource: resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: _, relays: _, interface: _}

      :sys.replace_state(socket.channel_pid, fn state ->
        %{state | assigns: %{state.assigns | cache: %{state.assigns.cache | policies: %{}}}}
      end)

      ref =
        push(socket, "request_connection", %{
          "resource_id" => resource.id,
          "gateway_id" => gateway.id,
          "client_payload" => "RTC_SD",
          "client_preshared_key" => "PSK"
        })

      assert_reply ref, :error, %{reason: :forbidden, violated_properties: _}
    end
  end

  describe "handle_in/3 for request_device_access" do
    test "it does not log an error and no-ops", %{client: client, subject: subject} do
      for channel <- [PortalAPI.Client.Channel, PortalAPI.Client.V3.Channel] do
        socket = join_channel(client, subject, channel: channel)
        assert_push "init", %{resources: _, relays: _, interface: _}

        marker = Fixture.unique_name("device-access")

        log =
          capture_log(fn ->
            ref = push(socket, "request_device_access", %{"marker" => marker})
            :sys.get_state(socket.channel_pid)
            refute_reply ref, :error, _, 0
          end)

        refute Fixture.logged_lines(log, marker) =~ "Unknown client message"
        assert Process.alive?(socket.channel_pid)
        Process.unlink(socket.channel_pid)
        close(socket)
      end
    end
  end
end
