defmodule Portal.Changes.Hooks.MembershipsTest do
  use Portal.DataCase, async: true
  import Portal.Changes.Hooks.Memberships
  import Portal.AccountFixtures
  import Portal.ActorFixtures
  import Portal.DeviceFixtures
  import Portal.GroupFixtures
  import Portal.MembershipFixtures
  import Portal.PolicyAuthorizationFixtures
  import Portal.ResourceFixtures
  alias Portal.Changes.Change
  alias Portal.Membership
  alias Portal.PolicyAuthorization
  alias Portal.PubSub

  describe "insert/1" do
    test "broadcasts membership" do
      account_id = "00000000-0000-0000-0000-000000000001"
      actor_id = "00000000-0000-0000-0000-000000000002"
      group_id = "00000000-0000-0000-0000-000000000003"

      :ok = PubSub.Changes.subscribe(account_id, :memberships)

      data = %{
        "account_id" => account_id,
        "actor_id" => actor_id,
        "group_id" => group_id
      }

      assert :ok == on_insert(0, data)
      assert_receive %Change{op: :insert, struct: %Membership{} = membership, lsn: 0}
      assert membership.account_id == account_id
      assert membership.actor_id == actor_id
      assert membership.group_id == group_id
    end

    test "keeps the authorizations toward the actor's devices" do
      account = account_fixture()
      group = group_fixture(account: account)
      joiner = actor_fixture(account: account)
      initiator = client_fixture(account: account)
      joining = client_fixture(account: account, actor: joiner)
      pool = actor_group_pool_resource_fixture(account: account, group: group)

      authorization =
        policy_authorization_fixture(
          account: account,
          resource: pool,
          client: initiator,
          gateway: joining
        )

      data = %{
        "id" => Ecto.UUID.generate(),
        "account_id" => account.id,
        "actor_id" => joiner.id,
        "group_id" => group.id
      }

      assert :ok == on_insert(0, data)
      assert Repo.get_by(PolicyAuthorization, id: authorization.id)
    end
  end

  describe "update/2" do
    test "returns :ok" do
      assert :ok == on_update(0, %{}, %{})
    end
  end

  describe "delete/1" do
    test "deletes the authorizations toward the actor's devices through the group's pools" do
      account = account_fixture()
      group = group_fixture(account: account)
      leaver = actor_fixture(account: account)
      stayer = actor_fixture(account: account)
      membership = membership_fixture(account: account, actor: leaver, group: group)
      membership_fixture(account: account, actor: stayer, group: group)
      initiator = client_fixture(account: account)
      leaving = client_fixture(account: account, actor: leaver)
      staying = client_fixture(account: account, actor: stayer)
      pool = actor_group_pool_resource_fixture(account: account, group: group)

      other_pool =
        actor_group_pool_resource_fixture(
          account: account,
          group: group_fixture(account: account)
        )

      leaving_pa =
        policy_authorization_fixture(
          account: account,
          resource: pool,
          client: initiator,
          gateway: leaving
        )

      staying_pa =
        policy_authorization_fixture(
          account: account,
          resource: pool,
          client: initiator,
          gateway: staying
        )

      other_pa =
        policy_authorization_fixture(
          account: account,
          resource: other_pool,
          client: initiator,
          gateway: leaving
        )

      old_data = %{
        "id" => membership.id,
        "account_id" => account.id,
        "actor_id" => leaver.id,
        "group_id" => group.id
      }

      Repo.delete!(membership)

      assert :ok == on_delete(0, old_data)
      refute Repo.get_by(PolicyAuthorization, id: leaving_pa.id)
      assert Repo.get_by(PolicyAuthorization, id: staying_pa.id)
      assert Repo.get_by(PolicyAuthorization, id: other_pa.id)
    end

    test "deletes the authorizations toward a deleted actor's devices through the group's pools" do
      account = account_fixture()
      group = group_fixture(account: account)
      leaver = actor_fixture(account: account)
      membership = membership_fixture(account: account, actor: leaver, group: group)
      initiator = client_fixture(account: account)
      kept_device = client_fixture(account: account, actor: leaver)
      pool = actor_group_pool_resource_fixture(account: account, group: group)

      leaving_pa =
        policy_authorization_fixture(
          account: account,
          resource: pool,
          client: initiator,
          gateway: kept_device
        )

      Repo.delete!(leaver)

      assert :ok ==
               on_delete(0, %{
                 "id" => membership.id,
                 "account_id" => account.id,
                 "actor_id" => leaver.id,
                 "group_id" => group.id
               })

      assert Repo.get_by(Portal.Device, account_id: account.id, id: kept_device.id)
      refute Repo.get_by(PolicyAuthorization, id: leaving_pa.id)
    end

    test "keeps the authorizations toward a device another of its actors keeps in the group" do
      account = account_fixture()
      group = group_fixture(account: account)
      leaver = actor_fixture(account: account)
      stayer = actor_fixture(account: account)
      membership = membership_fixture(account: account, actor: leaver, group: group)
      membership_fixture(account: account, actor: stayer, group: group)
      initiator = client_fixture(account: account)
      shared = client_fixture(account: account, actor: leaver)
      now = DateTime.utc_now()

      Repo.insert!(%Portal.DeviceActor{
        account_id: account.id,
        device_id: shared.id,
        actor_id: stayer.id,
        first_seen_at: now,
        last_seen_at: now
      })

      pool = actor_group_pool_resource_fixture(account: account, group: group)

      kept =
        policy_authorization_fixture(
          account: account,
          resource: pool,
          client: initiator,
          gateway: shared
        )

      Repo.delete!(membership)

      assert :ok ==
               on_delete(0, %{
                 "id" => membership.id,
                 "account_id" => account.id,
                 "actor_id" => leaver.id,
                 "group_id" => group.id
               })

      assert Repo.get_by(PolicyAuthorization, id: kept.id)
    end

    test "keeps the authorizations of pools that do not follow the group" do
      account = account_fixture()
      group = group_fixture(account: account)
      leaver = actor_fixture(account: account)
      membership = membership_fixture(account: account, actor: leaver, group: group)
      initiator = client_fixture(account: account)
      leaving = client_fixture(account: account, actor: leaver)

      kept =
        for pool <- [
              own_devices_pool_resource_fixture(account: account),
              all_devices_pool_resource_fixture(account: account),
              device_pool_resource_fixture(account: account, devices: [leaving])
            ] do
          policy_authorization_fixture(
            account: account,
            resource: pool,
            client: initiator,
            gateway: leaving
          )
        end

      old_data = %{
        "id" => membership.id,
        "account_id" => account.id,
        "actor_id" => leaver.id,
        "group_id" => group.id
      }

      assert :ok == on_delete(0, old_data)

      for authorization <- kept do
        assert Repo.get_by(PolicyAuthorization, id: authorization.id)
      end
    end

    test "broadcasts deleted membership" do
      account_id = "00000000-0000-0000-0000-000000000001"
      :ok = PubSub.Changes.subscribe(account_id, :memberships)

      old_data = %{
        "id" => "00000000-0000-0000-0000-000000000000",
        "account_id" => "00000000-0000-0000-0000-000000000001",
        "actor_id" => "00000000-0000-0000-0000-000000000002",
        "group_id" => "00000000-0000-0000-0000-000000000003"
      }

      assert :ok == on_delete(0, old_data)

      assert_receive %Change{
        op: :delete,
        old_struct: %Membership{} = membership,
        lsn: 0
      }

      assert membership.id == "00000000-0000-0000-0000-000000000000"
      assert membership.account_id == "00000000-0000-0000-0000-000000000001"
      assert membership.actor_id == "00000000-0000-0000-0000-000000000002"
      assert membership.group_id == "00000000-0000-0000-0000-000000000003"
    end
  end
end
