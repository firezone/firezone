defmodule Portal.Changes.Hooks.PoliciesTest do
  use Portal.DataCase, async: true
  import Portal.Changes.Hooks.Policies
  import Portal.AccountFixtures
  import Portal.PolicyFixtures
  import Portal.ResourceFixtures
  import Portal.PolicyAuthorizationFixtures
  alias Portal.Changes.Change
  alias Portal.Policy
  alias Portal.PolicyAuthorization
  alias Portal.PubSub

  describe "insert/1" do
    test "broadcasts created policy" do
      account = account_fixture()
      policy = policy_fixture(account: account)
      :ok = PubSub.Changes.subscribe(account.id, :policies)

      data = %{
        "id" => policy.id,
        "account_id" => account.id,
        "group_id" => policy.group_id,
        "resource_id" => policy.resource_id,
        "is_disabled" => false
      }

      assert :ok == on_insert(0, data)
      assert_receive %Change{op: :insert, struct: %Policy{} = broadcast_policy, lsn: 0}

      assert broadcast_policy.id == data["id"]
      assert broadcast_policy.account_id == data["account_id"]
      assert broadcast_policy.group_id == data["group_id"]
      assert broadcast_policy.resource_id == data["resource_id"]
    end
  end

  describe "update/2" do
    test "disable policy broadcasts deleted policy and deletes policy_authorizations" do
      account = account_fixture()
      resource = resource_fixture(account: account)
      policy = policy_fixture(account: account, resource: resource)
      :ok = PubSub.Changes.subscribe(account.id, :policies)

      old_data = %{
        "id" => policy.id,
        "account_id" => account.id,
        "group_id" => policy.group_id,
        "resource_id" => policy.resource_id,
        "is_disabled" => false
      }

      data = Map.put(old_data, "is_disabled", true)

      policy_authorization =
        policy_authorization_fixture(policy: policy, resource: resource, account: account)

      assert :ok == on_update(0, old_data, data)

      assert_receive %Change{
        op: :delete,
        old_struct: %Policy{} = broadcasted_policy,
        lsn: 0
      }

      assert broadcasted_policy.id == data["id"]
      assert broadcasted_policy.account_id == data["account_id"]

      refute Repo.get_by(PolicyAuthorization, id: policy_authorization.id)
    end

    test "enable policy broadcasts created policy" do
      account = account_fixture()
      policy = policy_fixture(account: account)
      :ok = PubSub.Changes.subscribe(account.id, :policies)

      old_data = %{
        "id" => policy.id,
        "account_id" => account.id,
        "group_id" => policy.group_id,
        "resource_id" => policy.resource_id,
        "is_disabled" => true
      }

      data = Map.put(old_data, "is_disabled", false)

      assert :ok == on_update(0, old_data, data)
      assert_receive %Change{op: :insert, struct: %Policy{} = broadcast_policy, lsn: 0}

      assert broadcast_policy.id == data["id"]
      assert broadcast_policy.account_id == data["account_id"]
      assert broadcast_policy.group_id == data["group_id"]
      assert broadcast_policy.resource_id == data["resource_id"]
    end

    test "group re-attach broadcasts created policy" do
      account = account_fixture()
      policy = policy_fixture(account: account)
      :ok = PubSub.Changes.subscribe(account.id, :policies)

      old_data = %{
        "id" => policy.id,
        "account_id" => account.id,
        "group_id" => nil,
        "resource_id" => policy.resource_id,
        "is_disabled" => false
      }

      data = Map.put(old_data, "group_id", policy.group_id)

      assert :ok == on_update(0, old_data, data)
      assert_receive %Change{op: :insert, struct: %Policy{id: policy_id}, lsn: 0}
      assert policy_id == policy.id
    end

    test "group re-attach of a disabled policy broadcasts updated policy" do
      account = account_fixture()
      policy = disabled_policy_fixture(%{account: account})
      :ok = PubSub.Changes.subscribe(account.id, :policies)

      old_data = %{
        "id" => policy.id,
        "account_id" => account.id,
        "group_id" => nil,
        "resource_id" => policy.resource_id,
        "is_disabled" => true
      }

      data = Map.put(old_data, "group_id", policy.group_id)

      assert :ok == on_update(0, old_data, data)

      assert_receive %Change{
        op: :update,
        struct: %Policy{is_disabled: true, group_id: group_id},
        lsn: 0
      }

      assert group_id == policy.group_id
      refute_received %Change{op: :insert}
    end

    test "non-breaking update broadcasts updated policy" do
      account = account_fixture()
      policy = policy_fixture(account: account)
      :ok = PubSub.Changes.subscribe(account.id, :policies)

      old_data = %{
        "id" => policy.id,
        "description" => "Old description",
        "account_id" => account.id,
        "group_id" => policy.group_id,
        "resource_id" => policy.resource_id,
        "is_disabled" => false
      }

      data = Map.put(old_data, "description", "Updated description")

      assert :ok == on_update(0, old_data, data)

      assert_receive %Change{
        op: :update,
        old_struct: %Policy{} = old_policy,
        struct: %Policy{} = new_policy,
        lsn: 0
      }

      assert old_policy.id == old_data["id"]
      assert new_policy.description == data["description"]
      assert new_policy.account_id == old_data["account_id"]
      assert new_policy.group_id == old_data["group_id"]
      assert new_policy.resource_id == old_data["resource_id"]
    end

    test "breaking update on resource_id deletes policy authorizations" do
      account = account_fixture()
      policy = policy_fixture(account: account)

      old_data = %{
        "id" => policy.id,
        "account_id" => account.id,
        "group_id" => policy.group_id,
        "resource_id" => policy.resource_id
      }

      data = Map.put(old_data, "resource_id", "00000000-0000-0000-0000-000000000001")

      policy_authorization = policy_authorization_fixture(policy: policy, account: account)

      assert :ok = on_update(0, old_data, data)
      refute Repo.get_by(PolicyAuthorization, id: policy_authorization.id)
    end

    test "breaking update on group_id deletes policy authorizations" do
      account = account_fixture()
      policy = policy_fixture(account: account)

      old_data = %{
        "id" => policy.id,
        "account_id" => account.id,
        "group_id" => policy.group_id,
        "resource_id" => policy.resource_id
      }

      data = Map.put(old_data, "group_id", "00000000-0000-0000-0000-000000000001")

      policy_authorization = policy_authorization_fixture(policy: policy, account: account)

      assert :ok = on_update(0, old_data, data)
      refute Repo.get_by(PolicyAuthorization, id: policy_authorization.id)
    end

    test "breaking update on conditions deletes policy authorizations" do
      account = account_fixture()
      policy = policy_fixture(account: account)

      old_data = %{
        "id" => policy.id,
        "account_id" => account.id,
        "group_id" => policy.group_id,
        "resource_id" => policy.resource_id,
        "conditions" => [
          %{"property" => "remote_ip", "operator" => "is_in", "values" => ["10.0.0.1"]}
        ]
      }

      data =
        Map.put(old_data, "conditions", [
          %{"property" => "remote_ip", "operator" => "is_in", "values" => ["10.0.0.2"]}
        ])

      policy_authorization = policy_authorization_fixture(policy: policy, account: account)

      assert :ok = on_update(0, old_data, data)
      refute Repo.get_by(PolicyAuthorization, id: policy_authorization.id)
    end

    test "breaking update on postures deletes policy authorizations" do
      account = account_fixture()
      policy = policy_fixture(account: account)

      old_data = %{
        "id" => policy.id,
        "account_id" => account.id,
        "group_id" => policy.group_id,
        "resource_id" => policy.resource_id,
        "conditions" => [],
        "postures" => nil
      }

      data =
        Map.put(old_data, "postures", %{
          "field" => "intune.enrolled",
          "op" => "is",
          "value" => true
        })

      policy_authorization = policy_authorization_fixture(policy: policy, account: account)

      assert :ok = on_update(0, old_data, data)
      refute Repo.get_by(PolicyAuthorization, id: policy_authorization.id)
    end

    test "flipping flow_log_uploads_enabled deletes policy authorizations" do
      account = account_fixture()
      policy = policy_fixture(account: account)

      old_data = %{
        "id" => policy.id,
        "account_id" => account.id,
        "group_id" => policy.group_id,
        "resource_id" => policy.resource_id,
        "flow_log_uploads_enabled" => true
      }

      data = Map.put(old_data, "flow_log_uploads_enabled", false)

      policy_authorization = policy_authorization_fixture(policy: policy, account: account)

      assert :ok = on_update(0, old_data, data)
      refute Repo.get_by(PolicyAuthorization, id: policy_authorization.id)
    end
  end

  describe "delete/1" do
    test "broadcasts deleted policy" do
      account = account_fixture()
      policy = policy_fixture(account: account)
      :ok = PubSub.Changes.subscribe(account.id, :policies)

      old_data = %{
        "id" => policy.id,
        "account_id" => account.id,
        "group_id" => policy.group_id,
        "resource_id" => policy.resource_id
      }

      assert :ok == on_delete(0, old_data)

      assert_receive %Change{
        op: :delete,
        old_struct: %Policy{} = broadcast_policy,
        lsn: 0
      }

      assert broadcast_policy.id == old_data["id"]
      assert broadcast_policy.account_id == old_data["account_id"]
      assert broadcast_policy.group_id == old_data["group_id"]
      assert broadcast_policy.resource_id == old_data["resource_id"]
    end
  end
end
