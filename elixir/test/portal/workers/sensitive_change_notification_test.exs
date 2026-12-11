defmodule Portal.Workers.SensitiveChangeNotificationTest do
  use Portal.DataCase, async: true
  use Oban.Testing, repo: Portal.Repo

  import Portal.AccountFixtures
  import Portal.ActorFixtures
  import Portal.OutboundEmailTestHelpers

  alias Portal.Workers.SensitiveChangeNotification

  describe "enqueue/4" do
    test "queues a job for a notification admins can choose" do
      account = account_fixture()

      assert :ok = SensitiveChangeNotification.enqueue(account.id, :policies, :created, 2)

      assert_enqueued(
        worker: SensitiveChangeNotification,
        args: %{account_id: account.id, notification: :policies, action: :created, count: 2}
      )
    end

    test "skips changes that have no notification" do
      account = account_fixture()

      assert :ok = SensitiveChangeNotification.enqueue(account.id, :group_memberships, :created, 1)
      assert :ok = SensitiveChangeNotification.enqueue(account.id, :account_deletion, :updated, 1)
      assert :ok = SensitiveChangeNotification.enqueue(account.id, :policies, :created, 0)

      refute_enqueued(worker: SensitiveChangeNotification)
    end
  end

  describe "perform/1" do
    test "emails each enabled admin without naming who changed what" do
      account = account_fixture()
      admin = admin_actor_fixture(account: account, name: "Jane Admin")

      assert :ok =
               perform_job(SensitiveChangeNotification, %{
                 account_id: account.id,
                 notification: :auth_providers,
                 action: :created,
                 count: 1
               })

      assert [email] = collect_queued_emails(account.id)
      assert email.to == [{"", admin.email}]
      assert email.subject == "An authentication provider was created"
      assert email.text_body =~ "in the admin portal of your Firezone account \"#{account.slug}\""
      assert email.text_body =~ "/#{account.slug}/settings/authentication"
      assert email.html_body =~ "An authentication provider was created"
      refute email.text_body =~ admin.name
      refute email.text_body =~ admin.email

      [token] =
        Regex.run(~r{/#{account.id}/unsubscribe/([A-Za-z0-9_.-]+)}, email.text_body,
          capture: :all_but_first
        )

      assert Portal.UnsubscribeToken.verify(token) ==
               {:ok, {account.id, admin.id, :auth_providers}}
    end

    test "counts several changes in one email" do
      account = account_fixture()
      admin_actor_fixture(account: account)

      assert :ok =
               perform_job(SensitiveChangeNotification, %{
                 account_id: account.id,
                 notification: :policies,
                 action: :updated,
                 count: 3
               })

      assert [email] = collect_queued_emails(account.id)
      assert email.subject == "3 policies were updated"
    end

    test "describes admin and account changes in their own words" do
      account = account_fixture()
      admin_actor_fixture(account: account)

      for {notification, action, subject} <- [
            {:admins, :created, "An admin was added"},
            {:admins, :updated, "A user was made an admin"},
            {:account_slug, :updated, "The account slug was changed"},
            {:dns_settings, :updated, "The DNS settings were changed"}
          ] do
        assert :ok =
                 perform_job(SensitiveChangeNotification, %{
                   account_id: account.id,
                   notification: notification,
                   action: action,
                   count: 1
                 })

        assert subject in Enum.map(collect_queued_emails(account.id), & &1.subject)
      end
    end

    test "skips admins who turned the notification off, disabled admins and users" do
      account = account_fixture()
      admin = admin_actor_fixture(account: account)
      opted_out = admin_actor_fixture(account: account)
      actor_preferences_fixture(opted_out, notifications: %{gateway_tokens: []})
      disabled_actor_fixture(account: account, type: :account_admin_user)
      actor_fixture(account: account, type: :account_user)

      assert :ok =
               perform_job(SensitiveChangeNotification, %{
                 account_id: account.id,
                 notification: :gateway_tokens,
                 action: :created,
                 count: 1
               })

      assert [email] = collect_queued_emails(account.id)
      assert email.to == [{"", admin.email}]
    end

    test "sends to admins who turned other notifications off" do
      account = account_fixture()
      admin = admin_actor_fixture(account: account)
      actor_preferences_fixture(admin, notifications: %{policies: []})

      assert :ok =
               perform_job(SensitiveChangeNotification, %{
                 account_id: account.id,
                 notification: :api_tokens,
                 action: :created,
                 count: 1
               })

      assert [_email] = collect_queued_emails(account.id)
    end

    test "does nothing for an account that is gone" do
      account_id = Ecto.UUID.generate()

      assert :ok =
               perform_job(SensitiveChangeNotification, %{
                 account_id: account_id,
                 notification: :policies,
                 action: :created,
                 count: 1
               })

      refute_email_queued(account_id)
    end
  end
end
