defmodule Portal.Workers.SensitiveChangeNotificationTest do
  use Portal.DataCase, async: true
  use Oban.Testing, repo: Portal.Repo

  import Portal.AccountFixtures
  import Portal.ActorFixtures
  import Portal.OutboundEmailTestHelpers
  import Portal.SubjectFixtures

  alias Portal.Workers.SensitiveChangeNotification

  @changed_by %{
    email: "jan***@company.com",
    remote_ip: "203.0.*.*",
    location: "San Francisco, US",
    user_agent: "Mozilla/5.0 (Macintosh)"
  }

  describe "enqueue/4" do
    test "queues a job with who made the change masked" do
      account = account_fixture()

      subject =
        admin_subject_fixture(
          account: account,
          actor: %{type: :account_admin_user, email: "jane.doe@company.com"},
          remote_ip: {203, 0, 113, 7},
          user_agent: "Mozilla/5.0 (Macintosh)"
        )

      assert :ok = SensitiveChangeNotification.enqueue(subject, :policies, :created, 2)

      assert [job] = all_enqueued(worker: SensitiveChangeNotification)

      assert job.args == %{
               "account_id" => account.id,
               "notification" => "policies",
               "action" => "created",
               "count" => 2,
               "changed_by" => %{
                 "email" => "jan***@company.com",
                 "remote_ip" => "203.0.*.*",
                 "location" => "San Francisco, US",
                 "user_agent" => "Mozilla/5.0 (Macintosh)"
               }
             }
    end

    test "masks IPv6 addresses and short emails" do
      account = account_fixture()

      subject =
        admin_subject_fixture(
          account: account,
          actor: %{type: :account_admin_user, email: "ab@company.com"},
          remote_ip: {0x2001, 0xDB8, 0x85A3, 0x1, 0x2, 0x3, 0x4, 0x5},
          remote_ip_location_city: nil,
          remote_ip_location_region: nil
        )

      assert :ok = SensitiveChangeNotification.enqueue(subject, :policies, :created, 1)

      assert [job] = all_enqueued(worker: SensitiveChangeNotification)

      assert job.args["changed_by"] == %{
               "email" => "a***@company.com",
               "remote_ip" => "2001:DB8:85A3:1:*:*:*:*",
               "location" => "Unknown",
               "user_agent" => "Mozilla/5.0"
             }
    end

    test "skips changes that have no notification" do
      subject = admin_subject_fixture()

      assert :ok = SensitiveChangeNotification.enqueue(subject, :group_memberships, :created, 1)
      assert :ok = SensitiveChangeNotification.enqueue(subject, :account_deletion, :updated, 1)
      assert :ok = SensitiveChangeNotification.enqueue(subject, :policies, :created, 0)

      refute_enqueued(worker: SensitiveChangeNotification)
    end
  end

  describe "perform/1" do
    test "emails each enabled admin with who made the change masked" do
      account = account_fixture()
      admin = admin_actor_fixture(account: account, name: "Jane Admin")

      assert :ok =
               perform_job(SensitiveChangeNotification, %{
                 account_id: account.id,
                 notification: :auth_providers,
                 action: :created,
                 count: 1,
                 changed_by: @changed_by
               })

      assert [email] = collect_queued_emails(account.id)
      assert email.to == [{"", admin.email}]
      assert email.subject == "An authentication provider was created"
      assert email.reply_to == [{"", "support@firezone.dev"}]
      assert email.text_body =~ "in the admin portal of your Firezone account \"#{account.slug}\""
      assert email.text_body =~ "/#{account.slug}/settings/authentication"
      assert email.html_body =~ "An authentication provider was created"
      refute email.text_body =~ admin.name
      refute email.text_body =~ admin.email
      assert email.text_body =~ "Admin: jan***@company.com"
      assert email.text_body =~ "IP Address: 203.0.*.*"
      assert email.text_body =~ "Location: San Francisco, US"
      assert email.text_body =~ "User Agent: Mozilla/5.0 (Macintosh)"
      assert email.html_body =~ "jan***@company.com"
      assert email.html_body =~ "203.0.*.*"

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
                 count: 3,
                 changed_by: @changed_by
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
            {:admin_sign_in, :updated, "An admin's sign-in settings were changed"},
            {:account_slug, :updated, "The account slug was changed"},
            {:dns_settings, :updated, "The DNS settings were changed"}
          ] do
        assert :ok =
                 perform_job(SensitiveChangeNotification, %{
                   account_id: account.id,
                   notification: notification,
                   action: action,
                   count: 1,
                   changed_by: @changed_by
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
                 count: 1,
                 changed_by: @changed_by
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
                 count: 1,
                 changed_by: @changed_by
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
                 count: 1,
                 changed_by: @changed_by
               })

      refute_email_queued(account_id)
    end
  end
end
