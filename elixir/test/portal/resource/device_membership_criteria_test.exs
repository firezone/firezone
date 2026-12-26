defmodule Portal.Resource.DeviceMembershipCriteriaTest do
  use Portal.DataCase, async: true

  import Ecto.Query, only: [from: 2]
  import Portal.AccountFixtures
  import Portal.ActorFixtures
  import Portal.DeviceFixtures
  import Portal.GroupFixtures
  import Portal.MembershipFixtures
  import Portal.RepoQueryHelpers
  import Portal.SubjectFixtures

  alias Portal.Resource.DeviceMembershipCriteria

  @own_devices %{
    "device" => %{"field" => "actor_id", "op" => "eq", "value" => %{"subject" => "actor_id"}}
  }

  @device_ids Enum.sort([
                "7b0ac0b5-5c8e-4b6e-9a2f-4f5a7a3e0b11",
                "0e5c1f8a-2d3b-4c6d-8e9f-1a2b3c4d5e6f"
              ])
  @devices %{"device" => %{"field" => "id", "op" => "in", "value" => @device_ids}}

  @all_devices %{
    "device" => %{"field" => "account_id", "op" => "eq", "value" => %{"subject" => "account_id"}}
  }

  @group_id "3f9d2c1b-8a7e-4f60-b5c4-2d1e0f9a8b7c"
  @actor_group %{"actor_group" => %{"field" => "id", "op" => "eq", "value" => @group_id}}

  describe "cast/1" do
    test "parses the own devices rule" do
      assert DeviceMembershipCriteria.cast(@own_devices) ==
               {:ok, DeviceMembershipCriteria.own_devices()}

      assert DeviceMembershipCriteria.cast(DeviceMembershipCriteria.own_devices()) ==
               {:ok, DeviceMembershipCriteria.own_devices()}
    end

    test "parses a device list, sorted and without duplicates" do
      assert DeviceMembershipCriteria.cast(@devices) ==
               {:ok, DeviceMembershipCriteria.devices(@device_ids)}

      shuffled = put_in(@devices, ["device", "value"], Enum.reverse(@device_ids) ++ @device_ids)

      assert DeviceMembershipCriteria.cast(shuffled) ==
               {:ok, DeviceMembershipCriteria.devices(@device_ids)}

      assert DeviceMembershipCriteria.cast(put_in(@devices, ["device", "value"], [])) ==
               {:ok, DeviceMembershipCriteria.devices([])}
    end

    test "parses the all devices rule" do
      assert DeviceMembershipCriteria.cast(@all_devices) ==
               {:ok, DeviceMembershipCriteria.all_devices()}

      assert DeviceMembershipCriteria.cast(
               put_in(@all_devices, ["device", "value"], %{"subject" => "actor_id"})
             ) == :error

      assert DeviceMembershipCriteria.cast(
               put_in(@own_devices, ["device", "value"], %{"subject" => "account_id"})
             ) == :error
    end

    test "parses the actor group rule" do
      assert DeviceMembershipCriteria.cast(@actor_group) ==
               {:ok, DeviceMembershipCriteria.actor_group(@group_id)}

      assert DeviceMembershipCriteria.cast(put_in(@actor_group, ["actor_group", "value"], "nope")) ==
               :error

      assert DeviceMembershipCriteria.cast(
               put_in(@actor_group, ["actor_group", "value"], [@group_id])
             ) == :error

      assert DeviceMembershipCriteria.cast(put_in(@actor_group, ["actor_group", "op"], "in")) ==
               :error

      assert DeviceMembershipCriteria.cast(put_in(@actor_group, ["actor_group", "field"], "name")) ==
               :error
    end

    test "rejects a device list with anything but device ids" do
      assert DeviceMembershipCriteria.cast(put_in(@devices, ["device", "value"], ["nope"])) ==
               :error

      assert DeviceMembershipCriteria.cast(put_in(@devices, ["device", "value"], [1])) == :error

      assert DeviceMembershipCriteria.cast(
               put_in(@devices, ["device", "value"], %{"subject" => "actor_id"})
             ) == :error

      assert DeviceMembershipCriteria.cast(put_in(@devices, ["device", "op"], "eq")) == :error
    end

    test "rejects anything outside the grammar" do
      assert DeviceMembershipCriteria.cast(%{}) == :error
      assert DeviceMembershipCriteria.cast(nil) == :error
      assert DeviceMembershipCriteria.cast("own_devices") == :error
      assert DeviceMembershipCriteria.cast(Map.put(@own_devices, "intune", %{})) == :error

      assert DeviceMembershipCriteria.cast(put_in(@own_devices, ["device", "field"], "hostname")) ==
               :error

      assert DeviceMembershipCriteria.cast(put_in(@own_devices, ["device", "op"], "ne")) == :error

      assert DeviceMembershipCriteria.cast(put_in(@own_devices, ["device", "value"], "literal")) ==
               :error

      assert DeviceMembershipCriteria.cast(
               put_in(@own_devices, ["device", "value"], %{"subject" => "id"})
             ) ==
               :error

      assert DeviceMembershipCriteria.cast(put_in(@own_devices, ["device", "extra"], true)) ==
               :error
    end
  end

  describe "dump/1 and load/1" do
    test "round-trip the rule through its wire shape" do
      assert DeviceMembershipCriteria.dump(DeviceMembershipCriteria.own_devices()) ==
               {:ok, @own_devices}

      assert DeviceMembershipCriteria.load(@own_devices) ==
               {:ok, DeviceMembershipCriteria.own_devices()}

      assert DeviceMembershipCriteria.to_map(DeviceMembershipCriteria.own_devices()) ==
               @own_devices

      assert DeviceMembershipCriteria.dump(DeviceMembershipCriteria.devices(@device_ids)) ==
               {:ok, @devices}

      assert DeviceMembershipCriteria.load(@devices) ==
               {:ok, DeviceMembershipCriteria.devices(@device_ids)}

      assert DeviceMembershipCriteria.dump(DeviceMembershipCriteria.all_devices()) ==
               {:ok, @all_devices}

      assert DeviceMembershipCriteria.load(@all_devices) ==
               {:ok, DeviceMembershipCriteria.all_devices()}

      assert DeviceMembershipCriteria.dump(DeviceMembershipCriteria.actor_group(@group_id)) ==
               {:ok, @actor_group}

      assert DeviceMembershipCriteria.load(@actor_group) ==
               {:ok, DeviceMembershipCriteria.actor_group(@group_id)}
    end

    test "dump rejects anything but a rule" do
      assert DeviceMembershipCriteria.dump(@own_devices) == :error
    end
  end

  describe "device_ids/1" do
    test "returns the listed devices" do
      assert DeviceMembershipCriteria.device_ids(DeviceMembershipCriteria.devices(@device_ids)) ==
               {:ok, @device_ids}
    end

    test "is :error for other criteria" do
      assert DeviceMembershipCriteria.device_ids(DeviceMembershipCriteria.own_devices()) == :error
      assert DeviceMembershipCriteria.device_ids(nil) == :error
    end
  end

  describe "kind/1, group_id/1 and scope/2" do
    test "classify every rule" do
      assert DeviceMembershipCriteria.kind(DeviceMembershipCriteria.devices(@device_ids)) ==
               :listed

      assert DeviceMembershipCriteria.kind(DeviceMembershipCriteria.own_devices()) == :own_devices
      assert DeviceMembershipCriteria.kind(DeviceMembershipCriteria.all_devices()) == :all_devices

      assert DeviceMembershipCriteria.kind(DeviceMembershipCriteria.actor_group(@group_id)) ==
               :actor_group
    end

    test "group_id/1 returns the group of a group rule" do
      assert DeviceMembershipCriteria.group_id(DeviceMembershipCriteria.actor_group(@group_id)) ==
               {:ok, @group_id}

      assert DeviceMembershipCriteria.group_id(DeviceMembershipCriteria.all_devices()) == :error
      assert DeviceMembershipCriteria.group_id(nil) == :error
    end

    test "only the own devices rule depends on who asks" do
      subject = subject_fixture(type: :client)

      assert DeviceMembershipCriteria.scope(DeviceMembershipCriteria.own_devices(), subject) ==
               {:actor, subject.actor.id}

      assert DeviceMembershipCriteria.scope(DeviceMembershipCriteria.all_devices(), subject) ==
               :all

      assert DeviceMembershipCriteria.scope(DeviceMembershipCriteria.devices([]), subject) == :all

      assert DeviceMembershipCriteria.scope(
               DeviceMembershipCriteria.actor_group(@group_id),
               subject
             ) == :all
    end
  end

  describe "member?/3" do
    setup do
      account = account_fixture()
      actor = actor_fixture(account: account)
      subject = subject_fixture(account: account, actor: actor, type: :client)

      %{account: account, actor: actor, subject: subject}
    end

    test "admits the subject's own devices", %{account: account, actor: actor, subject: subject} do
      device = client_fixture(account: account, actor: actor)

      assert DeviceMembershipCriteria.member?(
               DeviceMembershipCriteria.own_devices(),
               device,
               subject
             )
    end

    test "refuses another actor's devices", %{account: account, subject: subject} do
      device = client_fixture(account: account, actor: actor_fixture(account: account))

      refute DeviceMembershipCriteria.member?(
               DeviceMembershipCriteria.own_devices(),
               device,
               subject
             )
    end

    test "admits a device the subject connected from, whoever connected first", %{
      account: account,
      actor: actor,
      subject: subject
    } do
      device = client_fixture(account: account, actor: actor_fixture(account: account))
      add_device_actor(device, actor)

      assert DeviceMembershipCriteria.member?(
               DeviceMembershipCriteria.own_devices(),
               device,
               subject
             )
    end

    test "admits every device in the account", %{account: account, subject: subject} do
      device = client_fixture(account: account, actor: actor_fixture(account: account))
      elsewhere = client_fixture(account: account_fixture())

      assert DeviceMembershipCriteria.member?(
               DeviceMembershipCriteria.all_devices(),
               device,
               subject
             )

      refute DeviceMembershipCriteria.member?(
               DeviceMembershipCriteria.all_devices(),
               elsewhere,
               subject
             )
    end

    test "admits the devices of the group's members", %{account: account, subject: subject} do
      group = group_fixture(account: account)
      member = actor_fixture(account: account)
      membership_fixture(account: account, actor: member, group: group)
      in_group = client_fixture(account: account, actor: member)
      outside = client_fixture(account: account, actor: actor_fixture(account: account))
      criteria = DeviceMembershipCriteria.actor_group(group.id)

      assert DeviceMembershipCriteria.member?(criteria, in_group, subject)
      refute DeviceMembershipCriteria.member?(criteria, outside, subject)

      refute DeviceMembershipCriteria.member?(
               DeviceMembershipCriteria.actor_group(Ecto.UUID.generate()),
               in_group,
               subject
             )
    end

    test "admits a device that any of the group's members connected from", %{
      account: account,
      subject: subject
    } do
      group = group_fixture(account: account)
      member = actor_fixture(account: account)
      membership_fixture(account: account, actor: member, group: group)
      shared = client_fixture(account: account, actor: actor_fixture(account: account))
      add_device_actor(shared, member)

      assert DeviceMembershipCriteria.member?(
               DeviceMembershipCriteria.actor_group(group.id),
               shared,
               subject
             )
    end

    test "admits every signed-in actor's devices through the Everyone group", %{
      account: account,
      subject: subject
    } do
      everyone = group_fixture(account: account, name: "Everyone", type: :managed)
      criteria = DeviceMembershipCriteria.actor_group(everyone.id)

      member = client_fixture(account: account, actor: actor_fixture(account: account))

      service_account =
        client_fixture(
          account: account,
          actor: actor_fixture(account: account, type: :service_account)
        )

      assert DeviceMembershipCriteria.member?(criteria, member, subject)
      refute DeviceMembershipCriteria.member?(criteria, service_account, subject)
    end

    test "admits exactly the listed devices", %{account: account, subject: subject} do
      listed = client_fixture(account: account, actor: actor_fixture(account: account))
      other = client_fixture(account: account, actor: actor_fixture(account: account))
      criteria = DeviceMembershipCriteria.devices([listed.id])

      assert DeviceMembershipCriteria.member?(criteria, listed, subject)
      refute DeviceMembershipCriteria.member?(criteria, other, subject)

      refute DeviceMembershipCriteria.member?(
               DeviceMembershipCriteria.devices([]),
               listed,
               subject
             )
    end
  end

  describe "holding/3" do
    setup do
      account = account_fixture()
      actor = actor_fixture(account: account)
      subject = subject_fixture(account: account, actor: actor, type: :client)

      %{account: account, actor: actor, subject: subject}
    end

    test "answers for every group in one query", %{account: account, subject: subject} do
      member = actor_fixture(account: account)
      device = client_fixture(account: account, actor: member)
      [first, second, without] = for _ <- 1..3, do: group_fixture(account: account)
      membership_fixture(account: account, actor: member, group: first)
      membership_fixture(account: account, actor: member, group: second)
      everyone = group_fixture(account: account, name: "Everyone", type: :managed)

      criteria =
        Enum.map([first, without, second, everyone], &DeviceMembershipCriteria.actor_group(&1.id))

      queries =
        capture_queries(fn ->
          assert DeviceMembershipCriteria.holding(criteria, device, subject) ==
                   Enum.map(
                     [first, second, everyone],
                     &DeviceMembershipCriteria.actor_group(&1.id)
                   )
        end)

      assert length(queries) == 1
    end

    test "keeps the criteria of every kind that hold the device", %{
      account: account,
      actor: actor,
      subject: subject
    } do
      own = client_fixture(account: account, actor: actor)
      other = client_fixture(account: account, actor: actor_fixture(account: account))

      criteria = [
        DeviceMembershipCriteria.own_devices(),
        DeviceMembershipCriteria.all_devices(),
        DeviceMembershipCriteria.devices([other.id])
      ]

      assert DeviceMembershipCriteria.holding(criteria, own, subject) == Enum.take(criteria, 2)
      assert DeviceMembershipCriteria.holding(criteria, other, subject) == Enum.drop(criteria, 1)
      assert DeviceMembershipCriteria.holding([], own, subject) == []
    end
  end

  describe "group_devices/1" do
    test "agrees with where_members/3 for each pair and keeps accounts apart" do
      account = account_fixture()
      group = group_fixture(account: account)
      everyone = group_fixture(account: account, name: "Everyone", type: :managed)

      member = actor_fixture(account: account)
      membership_fixture(account: account, actor: member, group: group)
      service_account = actor_fixture(account: account, type: :service_account)
      grouped_service_account = actor_fixture(account: account, type: :service_account)
      membership_fixture(account: account, actor: grouped_service_account, group: group)

      shared = client_fixture(account: account, actor: service_account)
      add_device_actor(shared, member)

      other_account = account_fixture()
      other_group = group_fixture(account: other_account)
      # Only the managed group holds every user.
      namesake = group_fixture(account: other_account, name: "Everyone")
      other_actor = actor_fixture(account: other_account)
      membership_fixture(account: other_account, actor: other_actor, group: other_group)

      devices = [
        shared,
        client_fixture(account: account, actor: member),
        client_fixture(account: account, actor: actor_fixture(account: account)),
        client_fixture(account: account, actor: service_account),
        client_fixture(account: account, actor: grouped_service_account),
        client_fixture(account: other_account, actor: other_actor)
      ]

      asked =
        for account_id <- [account.id, other_account.id],
            group <- [group, everyone, namesake, other_group],
            device <- devices,
            do: {account_id, group.id, device.id}

      expected =
        for {account_id, group_id, device_id} = asked <- asked,
            from(d in Portal.Device,
              as: :devices,
              where: d.account_id == ^account_id and d.id == ^device_id
            )
            |> DeviceMembershipCriteria.where_members(
              DeviceMembershipCriteria.actor_group(group_id),
              :all
            )
            |> Repo.exists?(),
            into: MapSet.new(),
            do: asked

      assert DeviceMembershipCriteria.group_devices(asked) == expected
      assert MapSet.size(expected) == 7
    end
  end

  describe "member?/3 with a presence snapshot" do
    setup do
      account = account_fixture()
      actor = actor_fixture(account: account)
      subject = subject_fixture(account: account, actor: actor, type: :client)

      %{account: account, actor: actor, subject: subject}
    end

    test "answers every rule off the snapshot", %{
      account: account,
      actor: actor,
      subject: subject
    } do
      group_id = Ecto.UUID.generate()
      device_id = Ecto.UUID.generate()

      snapshot = %{
        id: device_id,
        account_id: account.id,
        actor_id: actor.id,
        group_ids: [group_id]
      }

      assert DeviceMembershipCriteria.member?(
               DeviceMembershipCriteria.all_devices(),
               snapshot,
               subject
             )

      assert DeviceMembershipCriteria.member?(
               DeviceMembershipCriteria.own_devices(),
               snapshot,
               subject
             )

      assert DeviceMembershipCriteria.member?(
               DeviceMembershipCriteria.devices([device_id]),
               snapshot,
               subject
             )

      assert DeviceMembershipCriteria.member?(
               DeviceMembershipCriteria.actor_group(group_id),
               snapshot,
               subject
             )
    end

    test "refuses a snapshot that matches none of the rules", %{
      account: account,
      subject: subject
    } do
      snapshot = %{
        id: Ecto.UUID.generate(),
        account_id: Ecto.UUID.generate(),
        actor_id: Ecto.UUID.generate(),
        group_ids: [Ecto.UUID.generate()]
      }

      refute DeviceMembershipCriteria.member?(
               DeviceMembershipCriteria.all_devices(),
               snapshot,
               subject
             )

      refute DeviceMembershipCriteria.member?(
               DeviceMembershipCriteria.own_devices(),
               snapshot,
               subject
             )

      refute DeviceMembershipCriteria.member?(
               DeviceMembershipCriteria.devices([]),
               snapshot,
               subject
             )

      refute DeviceMembershipCriteria.member?(
               DeviceMembershipCriteria.actor_group(Ecto.UUID.generate()),
               %{snapshot | account_id: account.id},
               subject
             )
    end

    test "reads the groups off the snapshot and never off the database", %{
      account: account,
      subject: subject
    } do
      member = actor_fixture(account: account)
      group = group_fixture(account: account)
      membership_fixture(account: account, actor: member, group: group)
      device = client_fixture(account: account, actor: member)
      criteria = DeviceMembershipCriteria.actor_group(group.id)

      stale = %{id: device.id, account_id: account.id, actor_id: member.id, group_ids: []}

      refute DeviceMembershipCriteria.member?(criteria, stale, subject)

      unwritten = %{
        id: Ecto.UUID.generate(),
        account_id: account.id,
        actor_id: Ecto.UUID.generate(),
        group_ids: [group.id]
      }

      assert DeviceMembershipCriteria.member?(criteria, unwritten, subject)
    end
  end

  defp add_device_actor(device, actor) do
    now = DateTime.utc_now()

    Repo.insert!(%Portal.DeviceActor{
      account_id: device.account_id,
      device_id: device.id,
      actor_id: actor.id,
      first_seen_at: now,
      last_seen_at: now
    })
  end
end
