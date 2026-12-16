defmodule Portal.Workers.DeleteDisabledAccountTest do
  use Portal.DataCase, async: true
  use Oban.Testing, repo: Portal.Repo

  import Portal.AccountFixtures
  import Portal.ActorFixtures
  import Portal.DeviceFixtures
  import Portal.GroupFixtures
  import Portal.IdentityFixtures
  import Portal.PolicyFixtures
  import Portal.RelayFixtures
  import Portal.ResourceFixtures
  import Portal.TokenFixtures

  alias Portal.Workers.DeleteDisabledAccount

  describe "perform/1" do
    test "deletes the account along with all related entities" do
      account = account_fixture()
      group_fixture(account: account)
      actor_fixture(type: :account_user, account: account)
      identity_fixture(account: account)
      client_fixture(account: account)
      gateway_fixture(account: account)
      policy_fixture(account: account)
      relay_fixture(account: account)
      resource_fixture(account: account)
      api_token_fixture(account: account)

      account = update_account(account, %{is_disabled: true, disabled_reason: "Testing"})

      assert :ok = perform_job(DeleteDisabledAccount, %{account_id: account.id})

      refute Repo.get_by(Portal.Account, id: account.id)
      assert_enqueued(worker: Portal.Avatars.DeleteAccount, args: %{account_id: account.id})
      assert_enqueued(worker: Portal.Workers.DeleteDeviceCA, args: %{account_id: account.id})
    end

    test "queues the cancellation of the account's Stripe subscriptions" do
      account =
        update_account(account_fixture(), %{
          is_disabled: true,
          metadata: %{stripe: %{customer_id: "cus_deleted"}}
        })

      assert :ok = perform_job(DeleteDisabledAccount, %{account_id: account.id})

      assert_enqueued(
        worker: Portal.Workers.DeleteSubscription,
        args: %{"customer_id" => "cus_deleted"}
      )
    end

    test "leaves an account that is no longer disabled" do
      account = account_fixture()

      assert :ok = perform_job(DeleteDisabledAccount, %{account_id: account.id})

      assert Repo.get_by(Portal.Account, id: account.id)
      refute_enqueued(worker: Portal.Avatars.DeleteAccount)
    end

    test "does nothing when the account is already gone" do
      assert :ok = perform_job(DeleteDisabledAccount, %{account_id: Ecto.UUID.generate()})
    end
  end
end
