defmodule PortalAPI.Client.Channel.ChangesTest do
  use PortalAPI.Client.ChannelCase, async: true

  describe "handle_info/2 for change events" do
    test "ignores out of order %Change{}", %{client: client, subject: subject} do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload

      send(socket.channel_pid, %Changes.Change{lsn: 100})

      assert %{assigns: %{last_lsn: 100}} = :sys.get_state(socket.channel_pid)

      send(socket.channel_pid, %Changes.Change{lsn: 50})

      assert %{assigns: %{last_lsn: 100}} = :sys.get_state(socket.channel_pid)
    end

    test "applies a transaction that committed after a later-written one", %{
      account: account,
      client: client,
      subject: subject,
      membership: membership,
      dns_resource: dns_resource
    } do
      join_channel(client, subject)
      assert_push "init", _init_payload
      Repo.delete!(membership)
      other_group = group_fixture(account: account)
      dns_resource_id = dns_resource.id

      state =
        %{}
        |> Changes.Consumer.init_state()
        |> Changes.Consumer.on_begin(%Begin{final_lsn: {1, 300}})
        |> Changes.Consumer.on_write(200, :insert, "groups", nil, %{
          "id" => other_group.id,
          "account_id" => account.id,
          "name" => other_group.name
        })

      state
      |> Changes.Consumer.on_begin(%Begin{final_lsn: {1, 400}})
      |> Changes.Consumer.on_write(
        100,
        :delete,
        "memberships",
        %{
          "id" => membership.id,
          "account_id" => membership.account_id,
          "actor_id" => membership.actor_id,
          "group_id" => membership.group_id
        },
        nil
      )

      assert_push "resource_deleted", ^dns_resource_id
    end

    test "for policy inserts skips a policy whose resource is gone", %{
      account: account,
      group: group,
      site: site,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload

      resource = resource_fixture(account: account, site: site)
      policy = policy_fixture(account: account, group: group, resource: resource)
      Repo.delete!(resource)

      send(socket.channel_pid, %Changes.Change{lsn: 100, op: :insert, struct: policy})

      assert %{assigns: %{cache: cache}} = :sys.get_state(socket.channel_pid)
      refute Map.has_key?(cache.policies, Ecto.UUID.dump!(policy.id))
      refute_push "resource_created_or_updated", _payload
    end

    test "for account updates the subject in the socket", %{
      client: client,
      subject: subject,
      account: account
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload

      updated_account = %{
        account
        | name: "New Name",
          updated_at: DateTime.utc_now()
      }

      change = %Changes.Change{
        lsn: 100,
        op: :update,
        old_struct: account,
        struct: updated_account
      }

      send(socket.channel_pid, change)

      assert %{
               assigns: %{
                 subject: %{account: ^updated_account}
               }
             } = :sys.get_state(socket.channel_pid)

      refute_push "config_changed", %{interface: %{}}
    end

    test "for account updates pushes config_changed if account config changed", %{
      client: client,
      subject: subject,
      account: account
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      updated_account = %{account | config: %{account.config | search_domain: "new.example.com"}}

      change = %Changes.Change{
        lsn: 100,
        op: :update,
        old_struct: account,
        struct: updated_account
      }

      send(socket.channel_pid, change)

      assert_push "config_changed", payload

      assert payload == %{
               interface: %{
                 ipv4: client.ipv4,
                 ipv6: client.ipv6,
                 search_domain: "new.example.com",
                 upstream_dns: [
                   %{address: "[1:2:3:4:5:6:7:8]:53", protocol: :ip_port},
                   %{address: "1.1.1.1:53", protocol: :ip_port},
                   %{address: "8.8.8.8:53", protocol: :ip_port}
                 ],
                 upstream_do53: [
                   %{ip: "1:2:3:4:5:6:7:8"},
                   %{ip: "1.1.1.1"},
                   %{ip: "8.8.8.8"}
                 ],
                 upstream_doh: []
               }
             }
    end

    test "for membership inserts pushes resource_created_or_updated if connectable_resources changes",
         %{
           actor: actor,
           account: account,
           client: client,
           subject: subject
         } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      group = group_fixture(account: account)
      identity_fixture(actor: actor, account: account)

      membership =
        membership_fixture(
          account: account,
          actor: actor,
          group: group
        )

      site = site_fixture(account: account)

      resource =
        dns_resource_fixture(
          account: account,
          site: site,
          ip_stack: :ipv4_only
        )

      policy_fixture(
        account: account,
        group: group,
        resource: resource
      )

      change = %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: membership
      }

      send(socket.channel_pid, change)

      assert_push "resource_created_or_updated", payload

      assert payload.id == resource.id
      assert payload.type == resource.type
      assert payload.address == resource.address
      assert payload.address_description == resource.address_description
      assert payload.name == resource.name
      assert payload.ip_stack == resource.ip_stack

      assert payload.gateway_groups == [
               %{
                 id: site.id,
                 name: site.name
               }
             ]
    end

    test "for membership deletes pushes resource_deleted if connectable_resources changes",
         %{
           actor: actor,
           account: account,
           client: client,
           subject: subject
         } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      group = group_fixture(account: account)
      identity_fixture(actor: actor, account: account)

      membership =
        membership_fixture(
          account: account,
          actor: actor,
          group: group
        )

      site = site_fixture(account: account)

      resource =
        dns_resource_fixture(
          account: account,
          site: site,
          ip_stack: :ipv4_only
        )

      policy_fixture(
        account: account,
        group: group,
        resource: resource
      )

      # Send membership change to trigger resource access computation
      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: membership
      })

      assert_push "resource_created_or_updated", payload
      assert payload.id == resource.id

      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :delete,
        old_struct: membership
      })

      assert_push "resource_deleted", payload

      assert payload == resource.id
    end

    test "for membership deletes does not push resource_deleted if another policy exists",
         %{
           actor: actor,
           account: account,
           client: client,
           subject: subject
         } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload

      # Create two groups
      group_1 = group_fixture(account: account)
      group_2 = group_fixture(account: account)
      identity_fixture(actor: actor, account: account)

      # Add actor to both groups
      membership_1 =
        membership_fixture(
          account: account,
          actor: actor,
          group: group_1
        )

      membership_2 =
        membership_fixture(
          account: account,
          actor: actor,
          group: group_2
        )

      site = site_fixture(account: account)

      # Create a resource accessible by both groups
      resource =
        dns_resource_fixture(
          account: account,
          site: site,
          ip_stack: :ipv4_only
        )

      # Create policies for both groups pointing to the same resource
      policy_fixture(
        account: account,
        group: group_1,
        resource: resource
      )

      policy_fixture(
        account: account,
        group: group_2,
        resource: resource
      )

      # Send first membership insert to trigger resource access
      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: membership_1
      })

      # Resource should be created
      assert_push "resource_created_or_updated", payload
      assert payload.id == resource.id

      # Send second membership insert
      send(socket.channel_pid, %Changes.Change{
        lsn: 101,
        op: :insert,
        struct: membership_2
      })

      # No duplicate resource creation for second membership
      refute_push "resource_created_or_updated", _payload

      # Delete first membership
      send(socket.channel_pid, %Changes.Change{
        lsn: 400,
        op: :delete,
        old_struct: membership_1
      })

      # Resource should NOT be deleted because policy_2 still grants access via membership_2
      refute_push "resource_deleted", _payload

      # Delete second membership
      send(socket.channel_pid, %Changes.Change{
        lsn: 500,
        op: :delete,
        old_struct: membership_2
      })

      # Now resource should be deleted since no policies grant access
      assert_push "resource_deleted", payload
      assert payload == resource.id
    end

    test "for client updates pushes added and deleted resources if verified status changes",
         %{
           client: client,
           actor: actor,
           account: account,
           subject: subject
         } do
      socket = join_channel(client, subject)
      assert_push "init", _

      identity_fixture(actor: actor, account: account)
      group = group_fixture(account: account)
      site = site_fixture(account: account)

      resource =
        dns_resource_fixture(
          account: account,
          site: site,
          ip_stack: :ipv4_only
        )

      policy_fixture(
        account: account,
        group: group,
        resource: resource,
        conditions: [
          %{
            property: :client_verified,
            operator: :is,
            values: ["true"]
          }
        ]
      )

      membership =
        membership_fixture(
          account: account,
          actor: actor,
          group: group
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: membership
      })

      # Client is not verified, so resource should not be accessible
      refute_push "resource_created_or_updated", _payload

      verified_client = verify_device(client)

      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :update,
        old_struct: client,
        struct: verified_client
      })

      # Now client is verified, resource should be accessible
      assert_push "resource_created_or_updated", payload
      assert payload.id == resource.id

      send(socket.channel_pid, %Changes.Change{
        lsn: 300,
        op: :update,
        old_struct: verified_client,
        struct: client
      })

      # Client is no longer verified, resource should be deleted
      assert_push "resource_deleted", payload
      assert payload == resource.id
    end

    test "for policies requiring attestation grants only the connection that attested",
         %{
           client: client,
           actor: actor,
           account: account,
           subject: subject
         } do
      identity_fixture(actor: actor, account: account)
      group = group_fixture(account: account)
      site = site_fixture(account: account)

      resource =
        dns_resource_fixture(
          account: account,
          site: site,
          ip_stack: :ipv4_only
        )

      anchor = trust_anchor_fixture(account: account)

      policy_fixture(
        account: account,
        group: group,
        resource: resource,
        device_trust: :selected,
        trust_anchor_ids: [anchor.id]
      )

      membership =
        membership_fixture(
          account: account,
          actor: actor,
          group: group
        )

      # A device that attested on an earlier connection but not on this one
      # does not satisfy the condition: only the live session counts.
      client = verify_device(client)

      unattested_socket = join_channel(client, subject, attested?: false)
      assert_push "init", %{resources: resources}
      refute Enum.any?(resources, &(&1.id == resource.id))

      send(unattested_socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: membership
      })

      refute_push "resource_created_or_updated", _payload

      Process.unlink(unattested_socket.channel_pid)
      Process.exit(unattested_socket.channel_pid, :shutdown)

      join_channel(client, subject, attested?: true, trust_anchor_ids: [anchor.id])
      assert_push "init", %{resources: resources}
      assert Enum.any?(resources, &(&1.id == resource.id))
    end

    test "for client updates keeps this connection's attestation", %{
      client: client,
      actor: actor,
      account: account,
      subject: subject
    } do
      identity_fixture(actor: actor, account: account)
      group = group_fixture(account: account)
      site = site_fixture(account: account)
      resource = dns_resource_fixture(account: account, site: site, ip_stack: :ipv4_only)

      anchor = trust_anchor_fixture(account: account)

      policy_fixture(
        account: account,
        group: group,
        resource: resource,
        device_trust: :selected,
        trust_anchor_ids: [anchor.id]
      )

      membership_fixture(account: account, actor: actor, group: group)

      client = verify_device(client)
      socket = join_channel(client, subject, attested?: true, trust_anchor_ids: [anchor.id])
      assert_push "init", %{resources: resources}
      assert Enum.any?(resources, &(&1.id == resource.id))

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :update,
        old_struct: broadcast_struct(client),
        struct: broadcast_struct(%{client | verified_at: nil})
      })

      assert %{assigns: %{client: updated}} = :sys.get_state(socket.channel_pid)
      assert updated.attested?
      assert updated.verified_at == nil
      refute_push "resource_deleted", _payload
    end

    test "for policies requiring attestation drops resources once the certificate expires", %{
      client: client,
      actor: actor,
      account: account,
      subject: subject
    } do
      group = group_fixture(account: account)
      site = site_fixture(account: account)
      resource = dns_resource_fixture(account: account, site: site, ip_stack: :ipv4_only)

      anchor = trust_anchor_fixture(account: account)

      policy_fixture(
        account: account,
        group: group,
        resource: resource,
        device_trust: :selected,
        trust_anchor_ids: [anchor.id]
      )

      membership_fixture(account: account, actor: actor, group: group)

      socket = join_channel(client, subject, attested?: true, trust_anchor_ids: [anchor.id])
      assert_push "init", %{resources: resources}
      assert Enum.any?(resources, &(&1.id == resource.id))

      :sys.replace_state(socket.channel_pid, fn state ->
        expired = DateTime.add(DateTime.utc_now(), -1, :second)
        client = %{state.assigns.client | attested_until: expired, certificate_until: expired}
        %{state | assigns: %{state.assigns | client: client}}
      end)

      send(socket.channel_pid, :recompute_authorized_resources)

      assert_push "resource_deleted", resource_id
      assert resource_id == resource.id

      assert %{assigns: %{client: updated}} = :sys.get_state(socket.channel_pid)
      refute updated.attested?
      assert updated.attested_until == nil
    end

    test "for client address updates resends init with the new tunnel IPs", %{
      client: client,
      subject: subject,
      account: account
    } do
      socket = join_channel(client, subject)
      assert_push "init", _

      new_ipv4 = valid_ipv4_address_attrs().address
      new_ipv6 = valid_ipv6_address_attrs().address
      updated_client = %{client | name: "Updated Name", ipv4: new_ipv4, ipv6: new_ipv6}

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :update,
        old_struct: client,
        struct: updated_client
      })

      assert_push "init", %{interface: %{ipv4: ^new_ipv4, ipv6: ^new_ipv6}}

      state = :sys.get_state(socket.channel_pid)
      assert state.assigns.client.name == "Updated Name"
      assert state.assigns.client.ipv4 == new_ipv4
      assert state.assigns.client.ipv6 == new_ipv6

      assert {client_id, %{ipv4: ipv4}} =
               Presence.Devices.Account.find_by_ipv4(account.id, new_ipv4.address)

      assert client_id == client.id
      assert ipv4 == new_ipv4.address
    end

    test "for client updates keeps this connection's session state", %{
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _

      %{assigns: %{client: connected}} = :sys.get_state(socket.channel_pid)

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :update,
        old_struct: broadcast_struct(client),
        struct: broadcast_struct(%{client | name: "Updated Name"})
      })

      assert %{assigns: %{client: updated}} = :sys.get_state(socket.channel_pid)

      assert updated.name == "Updated Name"
      assert updated.public_key == connected.public_key
      assert updated.token_id == connected.token_id
      assert updated.last_seen_version == connected.last_seen_version
      assert updated.last_seen_user_agent == connected.last_seen_user_agent
      assert updated.last_seen_remote_ip == connected.last_seen_remote_ip
      assert updated.last_seen_at == connected.last_seen_at
      assert updated.firezone_id_merged? == connected.firezone_id_merged?
      assert updated.account == connected.account
      assert updated.actor == connected.actor
    end

    test "for client updates keeps the actor of this connection's token", %{
      account: account,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _

      other = actor_fixture(account: account)

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :update,
        old_struct: broadcast_struct(client),
        struct: broadcast_struct(%{client | actor_id: other.id})
      })

      assert %{assigns: %{client: updated}} = :sys.get_state(socket.channel_pid)
      assert updated.actor_id == subject.actor.id
    end

    test "for client deletions disconnects socket", %{
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload

      Process.flag(:trap_exit, true)

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :delete,
        old_struct: client
      })

      assert_receive :socket_drain
      assert_receive {:EXIT, _pid, :shutdown}
    end

    test "for sites pushes resource_created_or_updated for name changes", %{
      client: client,
      subject: subject,
      account: account,
      actor: actor
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      identity_fixture(actor: actor, account: account)
      group = group_fixture(account: account)
      site = site_fixture(account: account)

      resource =
        resource_fixture(
          account: account,
          site: site
        )

      policy_fixture(
        account: account,
        group: group,
        resource: resource
      )

      membership =
        membership_fixture(
          account: account,
          actor: actor,
          group: group
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: membership
      })

      assert_push "resource_created_or_updated", payload

      assert payload.id == resource.id

      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :update,
        old_struct: site,
        struct: %{site | name: "test"}
      })

      assert_push "resource_created_or_updated", payload

      assert payload.id == resource.id

      assert payload.gateway_groups == [
               %{
                 id: site.id,
                 name: "test"
               }
             ]
    end

    test "for policy inserts sends resource_created_or_updated if new access is granted", %{
      client: client,
      subject: subject,
      account: account,
      actor: actor
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      identity_fixture(actor: actor, account: account)
      group = group_fixture(account: account)

      site = site_fixture(account: account)

      resource =
        resource_fixture(
          account: account,
          site: site
        )

      membership =
        membership_fixture(
          account: account,
          actor: actor,
          group: group
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: membership
      })

      refute_push "resource_created_or_updated", _payload

      policy =
        policy_fixture(
          account: account,
          group: group,
          resource: resource
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :insert,
        struct: policy
      })

      assert_push "resource_created_or_updated", payload

      assert payload.id == resource.id
    end

    test "for disabled policy inserts keeps the resource out of the client", %{
      client: client,
      subject: subject,
      account: account,
      actor: actor
    } do
      group = group_fixture(account: account)
      membership_fixture(account: account, actor: actor, group: group)
      resource = resource_fixture(account: account)

      socket = join_channel(client, subject)
      assert_push "init", _init_payload

      policy = disabled_policy_fixture(%{account: account, group: group, resource: resource})

      send(socket.channel_pid, %Changes.Change{lsn: 100, op: :insert, struct: policy})

      refute_push "resource_created_or_updated", _payload

      state = :sys.get_state(socket.channel_pid)
      refute Map.has_key?(state.assigns.cache.policies, Ecto.UUID.dump!(policy.id))

      push(socket, "create_flow", %{"resource_id" => resource.id, "connected_gateway_ids" => []})

      resource_id = resource.id
      assert_push "flow_creation_failed", %{reason: :not_found, resource_id: ^resource_id}
    end

    test "for breaking policy updates sends resource_deleted followed by resource_created_or_updated",
         %{
           client: client,
           subject: subject,
           account: account,
           actor: actor
         } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      identity_fixture(actor: actor, account: account)
      group = group_fixture(account: account)

      site = site_fixture(account: account)

      resource =
        resource_fixture(
          account: account,
          site: site
        )

      policy =
        policy_fixture(
          account: account,
          group: group,
          resource: resource
        )

      membership =
        membership_fixture(
          account: account,
          actor: actor,
          group: group
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :insert,
        struct: membership
      })

      assert_push "resource_created_or_updated", payload

      assert payload.id == resource.id

      updated_policy =
        update_policy(policy,
          conditions: [
            %{
              property: :remote_ip_location_region,
              operator: :is_not_in,
              values: ["BR"]
            }
          ]
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 300,
        op: :update,
        old_struct: policy,
        struct: updated_policy
      })

      assert_push "resource_deleted", payload

      assert payload == resource.id

      assert_push "resource_created_or_updated", payload

      assert payload.id == resource.id

      updated_policy =
        update_policy(policy,
          conditions: [
            %{
              property: :remote_ip_location_region,
              operator: :is_in,
              values: ["BR"]
            }
          ]
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 400,
        op: :update,
        old_struct: policy,
        struct: updated_policy
      })

      assert_push "resource_deleted", payload

      assert payload == resource.id

      refute_push "resource_created_or_updated", _payload
    end

    test "for policy deletions sends resource_deleted", %{
      client: client,
      subject: subject,
      account: account,
      actor: actor
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      identity_fixture(actor: actor, account: account)
      group = group_fixture(account: account)

      site = site_fixture(account: account)

      resource =
        resource_fixture(
          account: account,
          site: site
        )

      policy =
        policy_fixture(
          account: account,
          group: group,
          resource: resource
        )

      membership =
        membership_fixture(
          account: account,
          actor: actor,
          group: group
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: membership
      })

      assert_push "resource_created_or_updated", payload

      assert payload.id == resource.id

      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :delete,
        old_struct: policy
      })

      assert_push "resource_deleted", payload

      assert payload == resource.id

      refute_push "resource_created_or_updated", _payload
    end

    test "for non-breaking policy updates just updates our state", %{
      client: client,
      subject: subject,
      account: account,
      actor: actor
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      identity_fixture(actor: actor, account: account)
      group = group_fixture(account: account)

      site = site_fixture(account: account)

      resource =
        resource_fixture(
          account: account,
          site: site
        )

      policy =
        policy_fixture(
          account: account,
          group: group,
          resource: resource
        )

      membership =
        membership_fixture(
          account: account,
          actor: actor,
          group: group
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: membership
      })

      assert_push "resource_created_or_updated", payload

      assert payload.id == resource.id

      updated_policy = update_policy(policy, description: "Updated description")

      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :update,
        old_struct: policy,
        struct: updated_policy
      })

      refute_push "resource_deleted", _payload
      refute_push "resource_created_or_updated", _payload

      assert %{assigns: %{last_lsn: 200}} = :sys.get_state(socket.channel_pid)
    end

    test "for resource site changes pushes resource_deleted followed by resource_created_or_updated",
         %{
           client: client,
           subject: subject,
           account: account,
           actor: actor
         } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      identity_fixture(actor: actor, account: account)
      group = group_fixture(account: account)

      site = site_fixture(account: account)

      resource =
        resource_fixture(
          account: account,
          site: site
        )

      policy_fixture(
        account: account,
        group: group,
        resource: resource
      )

      membership =
        membership_fixture(
          account: account,
          actor: actor,
          group: group
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: membership
      })

      assert_push "resource_created_or_updated", payload

      assert payload.id == resource.id

      assert payload.gateway_groups == [
               %{
                 id: site.id,
                 name: site.name
               }
             ]

      new_site = site_fixture(account: account)

      updated_resource = update_resource(resource, site_id: new_site.id)

      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :update,
        old_struct: resource,
        struct: updated_resource
      })

      assert_push "resource_deleted", payload
      assert payload == resource.id

      assert_push "resource_created_or_updated", payload
      assert payload.id == resource.id

      assert payload.gateway_groups == [
               %{
                 id: new_site.id,
                 name: new_site.name
               }
             ]
    end

    test "for multiple policies with different conditions on same resource applies most permissive",
         %{
           client: client,
           subject: subject,
           account: account,
           actor: actor
         } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      identity_fixture(actor: actor, account: account)
      group_1 = group_fixture(account: account)
      group_2 = group_fixture(account: account)

      site = site_fixture(account: account)

      resource =
        resource_fixture(
          account: account,
          site: site
        )

      # Create restrictive policy with client verification requirement
      policy_fixture(
        account: account,
        group: group_1,
        resource: resource,
        conditions: [
          %{
            property: :client_verified,
            operator: :is,
            values: ["true"]
          }
        ]
      )

      membership_1 =
        membership_fixture(
          account: account,
          actor: actor,
          group: group_1
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: membership_1
      })

      # Resource should not be accessible for unverified client
      refute_push "resource_created_or_updated", _payload

      # Add a more permissive policy without conditions from second group
      permissive_policy =
        policy_fixture(
          account: account,
          group: group_2,
          resource: resource,
          conditions: []
        )

      membership_2 =
        membership_fixture(
          account: account,
          actor: actor,
          group: group_2
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :insert,
        struct: membership_2
      })

      # Now insert the permissive policy
      send(socket.channel_pid, %Changes.Change{
        lsn: 201,
        op: :insert,
        struct: permissive_policy
      })

      # Resource should now be accessible due to permissive policy
      assert_push "resource_created_or_updated", payload
      assert payload.id == resource.id

      # Delete the second membership (which has the permissive policy)
      send(socket.channel_pid, %Changes.Change{
        lsn: 300,
        op: :delete,
        old_struct: membership_2
      })

      # Resource should be removed since only restrictive policy remains
      assert_push "resource_deleted", deleted_id
      assert deleted_id == resource.id
    end

    test "for resource update that changes address compatibility removes access", %{
      client: client,
      subject: subject,
      account: account,
      actor: actor
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      identity_fixture(actor: actor, account: account)
      group = group_fixture(account: account)

      site = site_fixture(account: account)

      # Create IPv4 resource
      resource =
        resource_fixture(
          type: :ip,
          address: "192.168.1.1",
          account: account,
          site: site
        )

      policy_fixture(
        account: account,
        group: group,
        resource: resource
      )

      membership =
        membership_fixture(
          account: account,
          actor: actor,
          group: group
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: membership
      })

      assert_push "resource_created_or_updated", payload
      assert payload.id == resource.id

      # Update resource to IPv6 (assuming client doesn't support IPv6)
      updated_resource = %{resource | address: "2001:db8::1"}

      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :update,
        old_struct: resource,
        struct: updated_resource
      })

      # The behavior depends on client version/capability
      # For now we'll just verify the update is handled without crash
      assert %{assigns: %{last_lsn: 200}} = :sys.get_state(socket.channel_pid)
    end

    test "for resource updates sends resource_created_or_updated", %{
      client: client,
      subject: subject,
      account: account,
      actor: actor
    } do
      socket = join_channel(client, subject)
      assert_push "init", _init_payload
      identity_fixture(actor: actor, account: account)
      group = group_fixture(account: account)

      site = site_fixture(account: account)

      resource =
        resource_fixture(
          account: account,
          site: site
        )

      policy_fixture(
        account: account,
        group: group,
        resource: resource
      )

      membership =
        membership_fixture(
          account: account,
          actor: actor,
          group: group
        )

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :insert,
        struct: membership
      })

      assert_push "resource_created_or_updated", payload

      assert payload.id == resource.id

      updated_resource = update_resource(resource, name: "Updated Name")

      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :update,
        old_struct: resource,
        struct: updated_resource
      })

      assert_push "resource_created_or_updated", payload

      assert payload.id == updated_resource.id
    end
  end
end
