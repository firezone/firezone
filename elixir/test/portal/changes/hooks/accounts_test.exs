defmodule Portal.Changes.Hooks.AccountsTest do
  use Portal.DataCase, async: true
  use Oban.Testing, repo: Portal.Repo
  import Portal.AccountFixtures
  import Portal.PolicyAuthorizationFixtures
  import Portal.TokenFixtures
  alias Portal.Changes.Change
  alias Portal.PubSub
  import Portal.Changes.Hooks.Accounts

  setup do
    Portal.Config.put_env_override(
      :portal,
      :account_changes_topic,
      "accounts:#{inspect(make_ref())}"
    )

    :ok
  end

  describe "insert/1" do
    test "returns :ok for empty data" do
      assert :ok == on_insert(0, %{})
    end

    test "broadcasts an enabled account to relays" do
      account_id = "00000000-0000-0000-0000-000000000000"
      :ok = PubSub.Changes.subscribe_to_accounts()

      assert :ok == on_insert(0, %{"id" => account_id, "is_disabled" => false})

      assert_receive %Change{op: :insert, struct: %Portal.Account{id: ^account_id}, lsn: 0}
    end

    test "queues the device CA of a disabled account too" do
      account_id = Ecto.UUID.generate()

      assert :ok == on_insert(0, %{"id" => account_id, "is_disabled" => true})

      assert_enqueued(worker: Portal.Workers.ProvisionDeviceCA, args: %{account_id: account_id})
    end
  end

  describe "update/2" do
    test "sends delete when account is disabled" do
      account_id = "00000000-0000-0000-0000-000000000001"

      :ok = PubSub.Changes.subscribe(account_id, :accounts)
      :ok = PubSub.Changes.subscribe_to_accounts()

      old_data = %{
        "id" => account_id,
        "is_disabled" => false
      }

      data = %{
        "id" => account_id,
        "is_disabled" => true
      }

      assert :ok == on_update(0, old_data, data)
      assert_receive %Change{op: :delete, old_struct: %Portal.Account{} = account, lsn: 0}

      assert account.id == account_id
      assert_receive %Change{op: :delete, old_struct: %Portal.Account{id: ^account_id}, lsn: 0}
    end

    test "broadcasts an enabled account to relays" do
      account_id = "00000000-0000-0000-0000-000000000002"
      :ok = PubSub.Changes.subscribe_to_accounts()

      assert :ok ==
               on_update(
                 0,
                 %{"id" => account_id, "is_disabled" => true},
                 %{"id" => account_id, "is_disabled" => false}
               )

      assert_receive %Change{op: :insert, struct: %Portal.Account{id: ^account_id}, lsn: 0}
    end

    test "broadcasts a changed Relay throughput limit to relays" do
      account_id = "00000000-0000-0000-0000-000000000004"
      :ok = PubSub.Changes.subscribe_to_accounts()

      assert :ok ==
               on_update(
                 0,
                 %{"id" => account_id, "is_disabled" => false, "limits" => %{}},
                 %{
                   "id" => account_id,
                   "is_disabled" => false,
                   "limits" => %{"relay_throughput_mbps" => 25}
                 }
               )

      assert_receive %Change{
        op: :update,
        struct: %Portal.Account{id: ^account_id, limits: %{relay_throughput_mbps: 25}},
        lsn: 0
      }
    end

    test "broadcasts seat and device changes that change the derived Relay quota" do
      :ok = PubSub.Changes.subscribe_to_accounts()
      account_id = "00000000-0000-0000-0000-000000000004"

      for {old_limits, new_limits} <- [
            {%{"users_count" => 9, "connected_devices_per_actor" => 5},
             %{"users_count" => 10, "connected_devices_per_actor" => 5}},
            {%{"monthly_active_users_count" => 100, "connected_devices_per_actor" => 10},
             %{"monthly_active_users_count" => 200, "connected_devices_per_actor" => 10}},
            {%{"users_count" => 100, "connected_devices_per_actor" => 5},
             %{"users_count" => 100, "connected_devices_per_actor" => 10}},
            {%{"users_count" => 100, "connected_devices_per_actor" => 5},
             %{"users_count" => 100, "connected_devices_per_actor" => nil}},
            {%{"users_count" => 100, "connected_devices_per_actor" => nil},
             %{"users_count" => 100, "connected_devices_per_actor" => 5}}
          ] do
        assert :ok ==
                 on_update(
                   0,
                   %{"id" => account_id, "is_disabled" => false, "limits" => old_limits},
                   %{"id" => account_id, "is_disabled" => false, "limits" => new_limits}
                 )

        assert_receive %Change{op: :update, struct: %Portal.Account{id: ^account_id}, lsn: 0}
      end
    end

    test "does not broadcast seat changes that leave the effective Relay quota unchanged" do
      :ok = PubSub.Changes.subscribe_to_accounts()
      account_id = "00000000-0000-0000-0000-000000000007"
      limits = %{"monthly_active_users_count" => 10, "connected_devices_per_actor" => 5}

      assert :ok ==
               on_update(
                 0,
                 %{
                   "id" => account_id,
                   "is_disabled" => false,
                   "limits" => Map.put(limits, "users_count", 100)
                 },
                 %{
                   "id" => account_id,
                   "is_disabled" => false,
                   "limits" => Map.put(limits, "users_count", 200)
                 }
               )

      refute_receive %Change{}
    end

    test "does not broadcast other account changes to relays" do
      account_id = "00000000-0000-0000-0000-000000000005"
      :ok = PubSub.Changes.subscribe_to_accounts()
      limits = %{"relay_throughput_mbps" => 25}

      assert :ok ==
               on_update(
                 0,
                 %{"id" => account_id, "is_disabled" => false, "limits" => limits},
                 %{"id" => account_id, "is_disabled" => false, "limits" => limits, "name" => "x"}
               )

      refute_receive %Change{}
    end

    test "does not broadcast the Relay throughput limit of a disabled account" do
      account_id = "00000000-0000-0000-0000-000000000006"
      :ok = PubSub.Changes.subscribe_to_accounts()

      assert :ok ==
               on_update(
                 0,
                 %{"id" => account_id, "is_disabled" => true, "limits" => %{}},
                 %{
                   "id" => account_id,
                   "is_disabled" => true,
                   "limits" => %{"relay_throughput_mbps" => 25}
                 }
               )

      refute_receive %Change{}
    end

    test "does not broadcast the Relay allocation limit of a disabled account" do
      account_id = "00000000-0000-0000-0000-000000000006"
      :ok = PubSub.Changes.subscribe_to_accounts()

      assert :ok ==
               on_update(
                 0,
                 %{"id" => account_id, "is_disabled" => true, "limits" => %{}},
                 %{
                   "id" => account_id,
                   "is_disabled" => true,
                   "limits" => %{"users_count" => 100, "connected_devices_per_actor" => 5}
                 }
               )

      refute_receive %Change{}
    end

    test "deletes associated policy authorizations when account is disabled" do
      account = account_fixture()
      policy_authorization = policy_authorization_fixture(account: account)

      old_data = %{
        "id" => account.id,
        "is_disabled" => false
      }

      data = %{
        "id" => account.id,
        "is_disabled" => true
      }

      assert :ok == on_update(0, old_data, data)
      assert Repo.get_by(Portal.PolicyAuthorization, id: policy_authorization.id) == nil
    end

    test "keeps client and Gateway tokens when account is disabled" do
      account = account_fixture()
      client_token = client_token_fixture(account: account)
      gateway_token = gateway_token_fixture(account: account)

      old_data = %{"id" => account.id, "is_disabled" => false}
      data = %{"id" => account.id, "is_disabled" => true}

      assert :ok == on_update(0, old_data, data)
      assert Repo.get_by(Portal.DeviceToken, account_id: account.id, id: client_token.id)
      assert Repo.get_by(Portal.DeviceToken, account_id: account.id, id: gateway_token.id)
    end
  end

  describe "update/2 Stripe sync" do
    test "enqueues a Stripe sync when the slug or name changes" do
      for field <- ["slug", "name"] do
        account_id = Ecto.UUID.generate()
        base = %{"id" => account_id, "is_disabled" => false}

        assert :ok == on_update(0, Map.put(base, field, "old"), Map.put(base, field, "new"))

        assert_enqueued(
          worker: Portal.Workers.SyncStripeCustomer,
          args: %{account_id: account_id}
        )
      end
    end

    test "does not enqueue a Stripe sync for other changes" do
      account_id = Ecto.UUID.generate()
      base = %{"id" => account_id, "is_disabled" => false, "slug" => "same", "name" => "Same"}

      assert :ok ==
               on_update(
                 0,
                 Map.put(base, "legal_name", "Old"),
                 Map.put(base, "legal_name", "New")
               )

      refute_enqueued(worker: Portal.Workers.SyncStripeCustomer)
    end
  end

  describe "delete/1" do
    test "delete broadcasts deleted account" do
      account_id = "00000000-0000-0000-0000-000000000003"
      :ok = PubSub.Changes.subscribe(account_id, :accounts)
      :ok = PubSub.Changes.subscribe_to_accounts()

      old_data = %{"id" => account_id}

      assert :ok == on_delete(0, old_data)
      assert_receive %Change{op: :delete, old_struct: %Portal.Account{} = account, lsn: 0}
      assert account.id == account_id
      assert_receive %Change{op: :delete, old_struct: %Portal.Account{id: ^account_id}, lsn: 0}
    end
  end
end
