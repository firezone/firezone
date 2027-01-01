defmodule PortalAPI.Client.Channel.ResourceUpdatesTest do
  use PortalAPI.Client.ChannelCase, async: true

  describe "handle_info/2 recompute_authorized_resources" do
    test "sends resource_created_or_updated for new connectable_resources", %{
      account: account,
      actor: actor,
      client: client,
      subject: subject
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

      now = DateTime.utc_now()
      shortly_later = DateTime.add(now, 3, :second)
      Portal.Config.put_env_override(:portal, :current_time_fn, fn -> now end)

      day_letter =
        case Date.day_of_week(shortly_later) do
          # Monday
          1 -> "M"
          # Tuesday
          2 -> "T"
          # Wednesday
          3 -> "W"
          # Thursday
          4 -> "R"
          # Friday
          5 -> "F"
          # Saturday
          6 -> "S"
          # Sunday
          7 -> "U"
        end

      start_time =
        shortly_later
        |> DateTime.to_time()
        |> Time.to_string()

      time_range = "#{day_letter}/#{start_time}-23:59:59/UTC"

      policy_fixture(
        account: account,
        group: group,
        resource: resource,
        conditions: [
          %{
            property: :current_utc_datetime,
            operator: :is_in_day_of_week_time_ranges,
            values: [time_range]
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

      refute_push "resource_created_or_updated", _payload
      refute_push "resource_deleted", _payload

      Portal.Config.put_env_override(:portal, :current_time_fn, fn -> shortly_later end)

      send(socket.channel_pid, :recompute_authorized_resources)

      assert_push "resource_created_or_updated", payload

      assert payload.id == resource.id
    end

    test "sends resource_deleted when a resource is no longer accessible", %{
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _

      # Clear all policies from cache so no resources remain accessible
      :sys.replace_state(socket.channel_pid, fn state ->
        %{state | assigns: %{state.assigns | cache: %{state.assigns.cache | policies: %{}}}}
      end)

      send(socket.channel_pid, :recompute_authorized_resources)

      assert_push "resource_deleted", _
    end
  end

  describe "public_key_changed" do
    test "tells the peers of a client that joins with a new key", %{
      account: account,
      client: client,
      gateway: gateway,
      subject: subject
    } do
      initiator = client_fixture(account: account)
      expired = client_fixture(account: account)

      Portal.PolicyAuthorizationFixtures.policy_authorization_fixture(
        account: account,
        client: initiator,
        gateway: client
      )

      Portal.PolicyAuthorizationFixtures.policy_authorization_fixture(
        account: account,
        actor: subject.actor,
        client: client,
        gateway: gateway
      )

      Portal.PolicyAuthorizationFixtures.expired_policy_authorization_fixture(
        account: account,
        client: client,
        gateway: expired
      )

      for peer <- [initiator, gateway, expired], do: :ok = Portal.PG.join(peer.id)

      socket = join_channel(client, subject, previous_public_key: generate_public_key())
      assert_push "init", _init_payload

      public_key = socket.assigns.client.public_key
      client_id = client.id
      assert_receive {:public_key_changed, :client, ^client_id, ^public_key}
      assert_receive {:public_key_changed, :client, ^client_id, ^public_key}
      refute_received {:public_key_changed, _, _, _}
    end

    test "tells no one when the client has no previous key", %{
      account: account,
      client: client,
      subject: subject
    } do
      peer = client_fixture(account: account)

      Portal.PolicyAuthorizationFixtures.policy_authorization_fixture(
        account: account,
        client: client,
        gateway: peer
      )

      :ok = Portal.PG.join(peer.id)

      join_channel(client, subject)
      assert_push "init", _init_payload

      refute_received {:public_key_changed, _, _, _}
    end

    test "pushes the new key of a gateway", %{
      client: client,
      gateway: gateway,
      subject: subject
    } do
      socket = join_channel(client, subject, client_version: "1.5.21")
      assert_push "init", _init_payload
      public_key = generate_public_key()

      send(socket.channel_pid, {:public_key_changed, :gateway, gateway.id, public_key})

      assert_push "public_key_changed", payload
      assert payload == %{gateway_id: gateway.id, public_key: public_key}
    end

    test "pushes nothing to clients that do not understand it", %{
      client: client,
      gateway: gateway,
      subject: subject
    } do
      socket = join_channel(client, subject, client_version: "1.5.20")
      assert_push "init", _init_payload

      send(
        socket.channel_pid,
        {:public_key_changed, :gateway, gateway.id, generate_public_key()}
      )

      refute_push "public_key_changed", _payload
    end
  end

  describe "handle_info/2 for device pool criteria changes" do
    setup %{subject: subject} do
      %{subject: put_user_agent(subject, "Mac OS/14 apple-client/1.5.16")}
    end

    test "adds a listed device to the cache and pushes resource_created_or_updated", %{
      account: account,
      client: client,
      subject: subject,
      group: group
    } do
      pool_resource = device_pool_resource_fixture(account: account)
      policy_fixture(account: account, group: group, resource: pool_resource)

      target_actor = actor_fixture(account: account)
      target_client = client_fixture(account: account, actor: target_actor) |> fetch_device!()

      socket = join_channel(client, subject)
      assert_push "init", _

      pool_id = pool_resource.id
      target_id = target_client.id
      target_did_bytes = Ecto.UUID.dump!(target_client.id)
      pool_id_bytes = Ecto.UUID.dump!(pool_id)
      target_ipv4 = target_client.ipv4.address
      target_ipv6 = target_client.ipv6.address

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :update,
        old_struct: pool_resource,
        struct: %{
          pool_resource
          | device_membership_criteria:
              Portal.Resource.DeviceMembershipCriteria.devices([target_client.id])
        }
      })

      assert_push "resource_created_or_updated", %{
        id: ^pool_id,
        type: :static_device_pool,
        devices: [
          %{
            client_id: ^target_id,
            ipv4: %Postgrex.INET{address: ^target_ipv4, netmask: 32},
            ipv6: %Postgrex.INET{address: ^target_ipv6, netmask: 128}
          }
        ]
      }

      state = :sys.get_state(socket.channel_pid)
      assert MapSet.member?(state.assigns.cache.pool_members[pool_id_bytes], target_did_bytes)
      assert {^target_ipv4, ^target_ipv6} = state.assigns.cache.device_addresses[target_did_bytes]
    end

    test "pushes client_device_access_denied with both v4 and v6 when a device leaves its only pool",
         %{
           account: account,
           client: client,
           subject: subject,
           group: group
         } do
      target_actor = actor_fixture(account: account)
      target_client = client_fixture(account: account, actor: target_actor) |> fetch_device!()

      pool_resource = device_pool_resource_fixture(account: account, devices: [target_client])
      policy_fixture(account: account, group: group, resource: pool_resource)

      socket = join_channel(client, subject)
      assert_push "init", _

      pool_id = pool_resource.id
      ipv4_string = Portal.Types.INET.to_string(target_client.ipv4)
      ipv6_string = Portal.Types.INET.to_string(target_client.ipv6)

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :update,
        old_struct: pool_resource,
        struct: %{
          pool_resource
          | device_membership_criteria: Portal.Resource.DeviceMembershipCriteria.devices([])
        }
      })

      assert_push "client_device_access_denied", %{
        ipv4: ^ipv4_string,
        ipv6: ^ipv6_string,
        reason: :forbidden
      }

      assert_push "resource_created_or_updated", %{
        id: ^pool_id,
        type: :static_device_pool,
        devices: []
      }
    end

    test "does not push client_device_access_denied when the device is still in another pool",
         %{
           account: account,
           client: client,
           subject: subject,
           group: group
         } do
      target_actor = actor_fixture(account: account)
      target_client = client_fixture(account: account, actor: target_actor) |> fetch_device!()

      pool_a = device_pool_resource_fixture(account: account, devices: [target_client])
      pool_b = device_pool_resource_fixture(account: account, devices: [target_client])
      policy_fixture(account: account, group: group, resource: pool_a)
      policy_fixture(account: account, group: group, resource: pool_b)

      socket = join_channel(client, subject)
      assert_push "init", _

      pool_a_id = pool_a.id
      target_did_bytes = Ecto.UUID.dump!(target_client.id)

      send(socket.channel_pid, %Changes.Change{
        lsn: 100,
        op: :update,
        old_struct: pool_a,
        struct: %{
          pool_a
          | device_membership_criteria: Portal.Resource.DeviceMembershipCriteria.devices([])
        }
      })

      assert_push "resource_created_or_updated", %{id: ^pool_a_id, devices: []}
      refute_push "client_device_access_denied", _

      state = :sys.get_state(socket.channel_pid)
      assert Map.has_key?(state.assigns.cache.device_addresses, target_did_bytes)
    end
  end

  describe "handle_info/2 for non-self Device changes affecting pool members" do
    setup %{account: account, group: group, subject: subject} do
      subject = %{
        subject
        | context: %{
            subject.context
            | user_agent: "Mac OS/14 apple-client/1.5.16"
          }
      }

      target_actor = actor_fixture(account: account)
      target_client = client_fixture(account: account, actor: target_actor) |> fetch_device!()

      pool_resource =
        device_pool_resource_fixture(account: account, devices: [target_client])

      policy_fixture(account: account, group: group, resource: pool_resource)

      %{
        subject: subject,
        target_client: target_client,
        pool_resource: pool_resource
      }
    end

    test "pushes resource_created_or_updated when a member device's IP changes", %{
      client: client,
      subject: subject,
      target_client: target_client,
      pool_resource: pool_resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", %{resources: resources}

      pool_id = pool_resource.id
      assert Enum.any?(resources, &(&1.type == :static_device_pool and &1.id == pool_id))

      new_ipv4 = %Postgrex.INET{address: {100, 64, 99, 99}}

      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :update,
        old_struct: %Portal.Device{
          id: target_client.id,
          account_id: target_client.account_id,
          type: :client,
          ipv4: target_client.ipv4,
          ipv6: target_client.ipv6
        },
        struct: %Portal.Device{
          id: target_client.id,
          account_id: target_client.account_id,
          type: :client,
          ipv4: new_ipv4,
          ipv6: target_client.ipv6
        }
      })

      target_id = target_client.id

      assert_push "resource_created_or_updated", %{
        id: ^pool_id,
        type: :static_device_pool,
        devices: [
          %{
            client_id: ^target_id,
            ipv4: %Postgrex.INET{address: {100, 64, 99, 99}, netmask: 32},
            ipv6: %Postgrex.INET{netmask: 128}
          }
        ]
      }
    end

    test "ignores updates for non-member devices", %{
      account: account,
      client: client,
      subject: subject
    } do
      socket = join_channel(client, subject)
      assert_push "init", _

      stranger_actor = actor_fixture(account: account)
      stranger_client = client_fixture(account: account, actor: stranger_actor) |> fetch_device!()

      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :update,
        old_struct: %Portal.Device{
          id: stranger_client.id,
          account_id: stranger_client.account_id,
          type: :client,
          ipv4: stranger_client.ipv4,
          ipv6: stranger_client.ipv6
        },
        struct: %Portal.Device{
          id: stranger_client.id,
          account_id: stranger_client.account_id,
          type: :client,
          ipv4: %Postgrex.INET{address: {100, 64, 1, 99}},
          ipv6: stranger_client.ipv6
        }
      })

      :sys.get_state(socket.channel_pid)
      refute_push "resource_created_or_updated", _
    end

    test "pushes denial and clears device_addresses when a member device is deleted", %{
      client: client,
      subject: subject,
      target_client: target_client,
      pool_resource: pool_resource
    } do
      socket = join_channel(client, subject)
      assert_push "init", _

      target_did_bytes = Ecto.UUID.dump!(target_client.id)
      ipv4_string = Portal.Types.INET.to_string(target_client.ipv4)
      ipv6_string = Portal.Types.INET.to_string(target_client.ipv6)
      pool_id = pool_resource.id

      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :delete,
        old_struct: %Portal.Device{
          id: target_client.id,
          account_id: target_client.account_id,
          type: :client,
          ipv4: target_client.ipv4,
          ipv6: target_client.ipv6
        }
      })

      assert_push "client_device_access_denied", %{
        ipv4: ^ipv4_string,
        ipv6: ^ipv6_string,
        reason: :forbidden
      }

      assert_push "resource_created_or_updated", %{
        id: ^pool_id,
        type: :static_device_pool,
        devices: []
      }

      state = :sys.get_state(socket.channel_pid)
      refute Map.has_key?(state.assigns.cache.device_addresses, target_did_bytes)
    end

    test "Device delete arriving before the pool update still pushes denial",
         %{
           client: client,
           subject: subject,
           target_client: target_client,
           pool_resource: pool_resource
         } do
      socket = join_channel(client, subject)
      assert_push "init", _

      pool_id = pool_resource.id

      # Simulate the Device delete arriving FIRST
      send(socket.channel_pid, %Changes.Change{
        lsn: 200,
        op: :delete,
        old_struct: %Portal.Device{
          id: target_client.id,
          account_id: target_client.account_id,
          type: :client,
          ipv4: target_client.ipv4,
          ipv6: target_client.ipv6
        }
      })

      assert_push "client_device_access_denied", %{reason: :forbidden}
      assert_push "resource_created_or_updated", %{id: ^pool_id, devices: []}

      # Now the pool update that drops the device arrives — must NOT double-push the denial
      send(socket.channel_pid, %Changes.Change{
        lsn: 201,
        op: :update,
        old_struct: pool_resource,
        struct: %{
          pool_resource
          | device_membership_criteria: Portal.Resource.DeviceMembershipCriteria.devices([])
        }
      })

      :sys.get_state(socket.channel_pid)
      refute_push "client_device_access_denied", _
    end
  end

  describe "handle_info/2 for posture row changes" do
    alias Portal.Changes.Hooks

    setup do
      account = Portal.DevicePostureFixtures.device_posture_account_fixture()
      actor = actor_fixture(type: :account_admin_user, account: account)
      group = group_fixture(account: account)
      membership_fixture(account: account, actor: actor, group: group)

      subject =
        subject_fixture(
          account: account,
          actor: actor,
          type: :client,
          user_agent: "Linux/24.04 connlib/1.3.0"
        )

      client =
        client_fixture(account: account, actor: actor, device_serial: "POSTURE-SER")
        |> fetch_device!()

      resource = resource_fixture(account: account, site: site_fixture(account: account))
      provider = Portal.IntuneFixtures.intune_posture_provider_fixture(account: account)

      %{
        account: account,
        group: group,
        subject: subject,
        client: client,
        resource: resource,
        provider: provider
      }
    end

    defp compliant_policy(ctx) do
      policy_fixture(
        account: ctx.account,
        group: ctx.group,
        resource: ctx.resource,
        postures: %{"field" => "intune.compliance_state", "op" => "is", "value" => "compliant"}
      )
    end

    test "a row that starts satisfying a posture makes the resource connectable", ctx do
      compliant_policy(ctx)
      socket = join_channel(ctx.client, ctx.subject)
      assert_push "init", %{resources: []}

      row =
        Portal.IntuneFixtures.intune_device_fixture(
          provider: ctx.provider,
          serial_number: "POSTURE-SER"
        )

      :ok = Hooks.IntuneDevices.on_insert(1, wal(row))

      assert_push "resource_created_or_updated", %{id: resource_id}
      assert resource_id == ctx.resource.id

      assert %{assigns: %{client: %{posture: %{intune: [%{intune_id: intune_id}]}}}} =
               :sys.get_state(socket.channel_pid)

      assert intune_id == row.intune_id
    end

    test "a row that stops satisfying a posture removes the resource", ctx do
      compliant_policy(ctx)

      row =
        Portal.IntuneFixtures.intune_device_fixture(
          provider: ctx.provider,
          serial_number: "POSTURE-SER"
        )

      join_channel(ctx.client, ctx.subject, posture: %{intune: [row]})
      assert_push "init", %{resources: [%{id: resource_id}]}
      assert resource_id == ctx.resource.id

      noncompliant =
        row |> Ecto.Changeset.change(compliance_state: "noncompliant") |> Portal.Repo.update!()

      :ok = Hooks.IntuneDevices.on_update(2, wal(row), wal(noncompliant))

      assert_push "resource_deleted", ^resource_id
    end

    test "a Defender row is followed through the Intune row it is linked to", ctx do
      policy_fixture(
        account: ctx.account,
        group: ctx.group,
        resource: ctx.resource,
        postures: %{"field" => "defender.health_status", "op" => "is", "value" => "active"}
      )

      intune_row =
        Portal.IntuneFixtures.intune_device_fixture(
          provider: ctx.provider,
          serial_number: "POSTURE-SER",
          entra_device_id: "entra-1"
        )

      join_channel(ctx.client, ctx.subject, posture: %{intune: [intune_row]})
      assert_push "init", %{resources: []}

      defender = Portal.DefenderFixtures.defender_posture_provider_fixture(account: ctx.account)

      row =
        Portal.DefenderFixtures.defender_device_fixture(
          provider: defender,
          entra_device_id: "entra-1",
          health_status: "Active"
        )

      :ok = Hooks.DefenderDevices.on_insert(3, wal(row))

      assert_push "resource_created_or_updated", %{id: resource_id}
      assert resource_id == ctx.resource.id
    end

    test "a relinked Intune row is read back from the database", ctx do
      intune_row =
        Portal.IntuneFixtures.intune_device_fixture(
          provider: ctx.provider,
          serial_number: "POSTURE-SER",
          entra_device_id: "entra-1"
        )

      socket = join_channel(ctx.client, ctx.subject, posture: %{intune: [intune_row]})
      assert_push "init", _

      relinked =
        intune_row |> Ecto.Changeset.change(entra_device_id: "entra-2") |> Portal.Repo.update!()

      send(socket.channel_pid, %Changes.Change{
        lsn: 4,
        op: :update,
        old_struct: intune_row,
        struct: relinked
      })

      assert %{assigns: %{client: %{posture: %{intune: [%{entra_device_id: "entra-2"}]}}}} =
               :sys.get_state(socket.channel_pid)
    end

    test "reads the rows again when it joins", ctx do
      compliant_policy(ctx)

      row =
        Portal.IntuneFixtures.intune_device_fixture(
          provider: ctx.provider,
          serial_number: "POSTURE-SER"
        )

      row |> Ecto.Changeset.change(compliance_state: "noncompliant") |> Portal.Repo.update!()

      join_channel(ctx.client, ctx.subject, posture: %{intune: [row]})

      assert_push "init", %{resources: []}
    end

    test "a row about another device is ignored", ctx do
      compliant_policy(ctx)
      socket = join_channel(ctx.client, ctx.subject)
      assert_push "init", %{resources: []}

      row =
        Portal.IntuneFixtures.intune_device_fixture(
          provider: ctx.provider,
          serial_number: "SOMEONE-ELSE"
        )

      :ok = Hooks.IntuneDevices.on_insert(6, wal(row))

      refute_push "resource_created_or_updated", _
      assert %{assigns: %{client: %{posture: %{}}}} = :sys.get_state(socket.channel_pid)
    end

    test "disabling a provider drops its rows, enabling it brings them back", ctx do
      compliant_policy(ctx)

      row =
        Portal.IntuneFixtures.intune_device_fixture(
          provider: ctx.provider,
          serial_number: "POSTURE-SER"
        )

      socket = join_channel(ctx.client, ctx.subject, posture: %{intune: [row]})
      assert_push "init", %{resources: [%{id: resource_id}]}
      assert resource_id == ctx.resource.id

      disabled = ctx.provider |> Ecto.Changeset.change(is_disabled: true) |> Portal.Repo.update!()

      send(socket.channel_pid, %Changes.Change{
        lsn: 7,
        op: :update,
        old_struct: ctx.provider,
        struct: disabled
      })

      assert_push "resource_deleted", ^resource_id
      assert %{assigns: %{client: %{posture: %{}}}} = :sys.get_state(socket.channel_pid)

      enabled = disabled |> Ecto.Changeset.change(is_disabled: false) |> Portal.Repo.update!()

      send(socket.channel_pid, %Changes.Change{
        lsn: 8,
        op: :update,
        old_struct: disabled,
        struct: enabled
      })

      assert_push "resource_created_or_updated", %{id: ^resource_id}
    end

    test "a provider update that leaves it enabled is ignored", ctx do
      row =
        Portal.IntuneFixtures.intune_device_fixture(
          provider: ctx.provider,
          serial_number: "POSTURE-SER"
        )

      socket = join_channel(ctx.client, ctx.subject, posture: %{intune: [row]})
      assert_push "init", _

      synced =
        ctx.provider
        |> Ecto.Changeset.change(synced_at: DateTime.utc_now())
        |> Portal.Repo.update!()

      send(socket.channel_pid, %Changes.Change{
        lsn: 9,
        op: :update,
        old_struct: ctx.provider,
        struct: synced
      })

      :sys.get_state(socket.channel_pid)
      refute_push "resource_deleted", _
    end

    test "the minute timer re-evaluates a time-based posture", ctx do
      policy_fixture(
        account: ctx.account,
        group: ctx.group,
        resource: ctx.resource,
        postures: %{"field" => "intune.last_sync_at", "op" => "within_last", "value" => "PT1H"}
      )

      now = DateTime.utc_now()
      Portal.Config.put_env_override(:portal, :current_time_fn, fn -> now end)

      row =
        Portal.IntuneFixtures.intune_device_fixture(
          provider: ctx.provider,
          serial_number: "POSTURE-SER",
          last_sync_at: DateTime.add(now, -30, :minute)
        )

      socket = join_channel(ctx.client, ctx.subject, posture: %{intune: [row]})
      assert_push "init", %{resources: [%{id: resource_id}]}
      assert resource_id == ctx.resource.id

      Portal.Config.put_env_override(:portal, :current_time_fn, fn ->
        DateTime.add(now, 2, :hour)
      end)

      send(socket.channel_pid, :recompute_authorized_resources)

      assert_push "resource_deleted", ^resource_id
    end

    test "account entitlement changes refresh posture without reconnecting", ctx do
      compliant_policy(ctx)

      row =
        Portal.IntuneFixtures.intune_device_fixture(
          provider: ctx.provider,
          serial_number: "POSTURE-SER"
        )

      socket = join_channel(ctx.client, ctx.subject, posture: %{intune: [row]})
      assert_push "init", %{resources: [%{id: resource_id}]}
      assert resource_id == ctx.resource.id

      disabled = Portal.DevicePostureFixtures.disable_device_posture(ctx.account)

      send(socket.channel_pid, %Changes.Change{
        lsn: 10,
        op: :update,
        old_struct: ctx.account,
        struct: disabled
      })

      assert_push "resource_deleted", ^resource_id
      assert %{assigns: %{client: %{posture: %{}}}} = :sys.get_state(socket.channel_pid)

      enabled =
        disabled |> Ecto.Changeset.change(features: ctx.account.features) |> Repo.update!()

      send(socket.channel_pid, %Changes.Change{
        lsn: 11,
        op: :update,
        old_struct: disabled,
        struct: enabled
      })

      assert_push "resource_created_or_updated", %{id: ^resource_id}

      assert %{assigns: %{client: %{posture: %{intune: [_]}}}} =
               :sys.get_state(socket.channel_pid)
    end

    test "rows are ignored while the feature is off", ctx do
      account = Portal.DevicePostureFixtures.disable_device_posture(ctx.account)
      ctx = %{ctx | subject: %{ctx.subject | account: account}}
      compliant_policy(ctx)
      socket = join_channel(ctx.client, ctx.subject)
      assert_push "init", %{resources: []}

      row =
        Portal.IntuneFixtures.intune_device_fixture(
          provider: ctx.provider,
          serial_number: "POSTURE-SER"
        )

      :ok = Hooks.IntuneDevices.on_insert(5, wal(row))

      refute_push "resource_created_or_updated", _
      assert %{assigns: %{client: %{posture: posture}}} = :sys.get_state(socket.channel_pid)
      assert posture == %{}
    end
  end
end
