defmodule Portal.Google.WebhookSyncTest do
  use Portal.DataCase, async: true
  use Oban.Testing, repo: Portal.Repo

  import Portal.ActorFixtures
  import Portal.AccountFixtures
  import Portal.ObanFixtures
  import Portal.GoogleDirectoryFixtures
  import Portal.GoogleAPIClientHelpers
  import Portal.GroupFixtures
  import Portal.IdentityFixtures
  import Portal.MembershipFixtures
  import Portal.RepoQueryHelpers

  alias Portal.Actor
  alias Portal.ExternalIdentity
  alias Portal.ExternalIdentitySyncState
  alias Portal.Google.APIClient
  alias Portal.Google.Sync
  alias Portal.Google.WebhookSync
  alias Portal.Membership

  setup do
    configure_google_api_client()
    account = account_fixture(features: %{idp_sync: true})
    directory = google_directory_fixture(account: account, orgunit_sync_enabled: false)
    base_directory = Repo.get_by!(Portal.Directory, id: directory.id)

    %{account: account, directory: directory, base_directory: base_directory}
  end

  describe "user notifications" do
    test "updates an existing identity", %{account: account, directory: directory} = ctx do
      identity =
        directory_identity_fixture(
          directory: ctx.directory,
          idp_id: "user-1",
          name: "Old Name",
          email: "old@example.com",
          member: true
        )

      stub_google(users: %{"user-1" => google_user("user-1", "New Name", "new@example.com")})

      assert :ok = perform_job(WebhookSync, args(directory, "user-1"))

      identity = Repo.get_by!(ExternalIdentity, id: identity.id)
      assert identity.name == "New Name"
      assert identity.email == "new@example.com"
      assert identity.directory_id == directory.id
      assert identity.account_id == account.id

      state = Repo.get_by!(ExternalIdentitySyncState, external_identity_id: identity.id)
      assert DateTime.diff(DateTime.utc_now(), state.synced_at) < 5
    end

    test "an older full-sync write does not undo the webhook write",
         %{directory: directory} = ctx do
      identity =
        directory_identity_fixture(
          directory: ctx.directory,
          idp_id: "user-1",
          name: "Old Name",
          member: true
        )

      stub_google(users: %{"user-1" => google_user("user-1", "Webhook Name", "u1@example.com")})

      assert :ok = perform_job(WebhookSync, args(directory, "user-1"))

      stale_synced_at = DateTime.add(DateTime.utc_now(), -60, :second)

      {:ok, _} =
        Sync.Database.batch_upsert_identities(
          directory.account_id,
          directory.id,
          stale_synced_at,
          [
            %{idp_id: "user-1", email: "stale@example.com", name: "Stale Name"}
          ]
        )

      assert Repo.get_by!(ExternalIdentity, id: identity.id).name == "Webhook Name"
    end

    test "updates the actor the directory created when the user changes",
         %{directory: directory} = ctx do
      identity =
        directory_identity_fixture(
          directory: ctx.directory,
          idp_id: "user-1",
          name: "Old Name",
          email: "old@example.com",
          member: true
        )

      actor =
        identity.actor_id
        |> mark_created_by_directory(directory)
        |> Ecto.Changeset.change(name: "Old Name", email: "old@example.com")
        |> Repo.update!()

      stub_google(users: %{"user-1" => google_user("user-1", "New Name", "new@example.com")})

      assert :ok = perform_job(WebhookSync, args(directory, "user-1"))

      actor = Repo.get_by!(Actor, id: actor.id)
      assert actor.name == "New Name"
      assert actor.email == "new@example.com"
    end

    test "preserves the identity and memberships when user flags never arrive",
         %{directory: directory} = ctx do
      identity =
        directory_identity_fixture(directory: ctx.directory, idp_id: "user-1", member: true)

      actor = mark_created_by_directory(identity.actor_id, directory)
      Portal.Config.merge_env_override(:portal, APIClient, user_flags_retry_timeout: 0)
      user = google_user("user-1", "New User", "u1@example.com") |> Map.delete("archived")
      stub_google(users: %{"user-1" => user})

      assert_raise Portal.Google.SyncError, ~r/missing_user_flags/, fn ->
        perform_job(WebhookSync, args(directory, "user-1"))
      end

      assert Repo.get_by(ExternalIdentity, id: identity.id)
      assert Repo.get_by(Membership, actor_id: actor.id)
      assert Repo.get_by(Actor, id: actor.id)
    end

    test "disables the actor the directory created when its user is suspended, and re-enables it",
         %{directory: directory, base_directory: base_directory} = ctx do
      identity =
        directory_identity_fixture(directory: ctx.directory, idp_id: "user-1", member: true)

      actor = mark_created_by_directory(identity.actor_id, directory)
      group = group_fixture(account: ctx.account, directory: base_directory, idp_id: "group-1")
      membership_fixture(actor: actor, group: group)

      stub_google(
        users: %{"user-1" => google_user("user-1", "Gone", "u1@example.com", suspended: true)}
      )

      assert :ok = perform_job(WebhookSync, args(directory, "user-1"))

      actor = Repo.get_by!(Actor, id: actor.id)
      assert actor.is_disabled
      assert actor.disabled_by_directory_id == directory.id
      assert Repo.get_by(ExternalIdentity, id: identity.id)
      assert Repo.get_by(Membership, actor_id: actor.id, group_id: group.id)

      stub_google(users: %{"user-1" => google_user("user-1", "Back", "u1@example.com")})
      assert :ok = perform_job(WebhookSync, args(directory, "user-1"))

      actor = Repo.get_by!(Actor, id: actor.id)
      refute actor.is_disabled
      assert actor.disabled_by_directory_id == nil
    end

    test "disables the actor the directory created when its user is archived",
         %{directory: directory, base_directory: base_directory} = ctx do
      identity =
        directory_identity_fixture(directory: ctx.directory, idp_id: "user-1", member: true)

      actor = mark_created_by_directory(identity.actor_id, directory)
      group = group_fixture(account: ctx.account, directory: base_directory, idp_id: "group-1")
      membership_fixture(actor: actor, group: group)

      stub_google(
        users: %{"user-1" => google_user("user-1", "Gone", "u1@example.com", archived: true)}
      )

      assert :ok = perform_job(WebhookSync, args(directory, "user-1"))

      assert Repo.get_by!(Actor, id: actor.id).is_disabled
    end

    test "removes a suspended user whose actor the directory did not create",
         %{directory: directory, base_directory: base_directory} = ctx do
      identity =
        directory_identity_fixture(directory: ctx.directory, idp_id: "user-1", member: true)

      actor = Repo.preload(Repo.get_by!(Actor, id: identity.actor_id), :account)
      group = group_fixture(account: ctx.account, directory: base_directory, idp_id: "group-1")
      membership_fixture(actor: actor, group: group)

      stub_google(
        users: %{"user-1" => google_user("user-1", "Gone", "u1@example.com", suspended: true)}
      )

      assert :ok = perform_job(WebhookSync, args(directory, "user-1"))

      refute Repo.get_by(ExternalIdentity, id: identity.id)
      refute Repo.get_by(Membership, actor_id: actor.id)
      refute Repo.get_by!(Actor, id: actor.id).is_disabled
    end

    test "removes an identity, its memberships, and its actor in one transaction",
         %{directory: directory} = ctx do
      identity =
        directory_identity_fixture(directory: ctx.directory, idp_id: "user-1", member: true)

      actor = mark_created_by_directory(identity.actor_id, directory)
      stub_google(users: %{})

      queries =
        capture_queries(fn ->
          assert :ok = perform_job(WebhookSync, args(directory, "user-1"))
        end)

      assert one_transaction?(
               queries,
               ~s(DELETE FROM "external_identities"),
               ~s(DELETE FROM "actors")
             )

      refute Repo.get_by(Actor, id: actor.id)
    end

    test "locks the actor before removing its identity", %{directory: directory} = ctx do
      identity =
        directory_identity_fixture(directory: ctx.directory, idp_id: "user-1", member: true)

      mark_created_by_directory(identity.actor_id, directory)
      stub_google(users: %{})

      queries =
        capture_queries(fn ->
          assert :ok = perform_job(WebhookSync, args(directory, "user-1"))
        end)

      assert one_transaction?(queries, "FOR UPDATE", ~s(DELETE FROM "external_identities"))
    end

    test "leaves other actors of the directory alone when removing a user",
         %{directory: directory} = ctx do
      identity =
        directory_identity_fixture(directory: ctx.directory, idp_id: "user-1", member: true)

      mark_created_by_directory(identity.actor_id, directory)
      orphan = Portal.ActorFixtures.actor_fixture(account: ctx.account)
      mark_created_by_directory(orphan.id, directory)
      stub_google(users: %{})

      assert :ok = perform_job(WebhookSync, args(directory, "user-1"))

      refute Repo.get_by(Actor, id: identity.actor_id)
      assert Repo.get_by(Actor, id: orphan.id)
    end

    test "removes a user Google no longer returns", %{directory: directory} = ctx do
      identity =
        directory_identity_fixture(directory: ctx.directory, idp_id: "user-1", member: true)

      stub_google(users: %{})

      assert :ok = perform_job(WebhookSync, args(directory, "user-1"))

      refute Repo.get_by(ExternalIdentity, id: identity.id)
    end

    test "removes a user Google soft-deleted", %{directory: directory} = ctx do
      identity =
        directory_identity_fixture(directory: ctx.directory, idp_id: "user-1", member: true)

      Req.Test.stub(APIClient, fn conn ->
        if conn.request_path == "/token" do
          Req.Test.json(conn, %{"access_token" => "token", "expires_in" => 3600})
        else
          conn
          |> Plug.Conn.put_status(412)
          |> Req.Test.json(%{
            "error" => %{
              "code" => 412,
              "message" => "User is deleted.",
              "errors" => [
                %{
                  "domain" => "global",
                  "location" => "If-Match",
                  "locationType" => "header",
                  "message" => "User is deleted.",
                  "reason" => "conditionNotMet"
                }
              ]
            }
          })
        end
      end)

      assert :ok = perform_job(WebhookSync, args(directory, "user-1"))

      refute Repo.get_by(ExternalIdentity, id: identity.id)
    end

    test "keeps an actor that still has other identities", %{directory: directory} = ctx do
      identity =
        directory_identity_fixture(directory: ctx.directory, idp_id: "user-1", member: true)

      actor = mark_created_by_directory(identity.actor_id, directory)
      other = identity_fixture(account: ctx.account, actor: actor)
      stub_google(users: %{})

      assert :ok = perform_job(WebhookSync, args(directory, "user-1"))

      refute Repo.get_by(ExternalIdentity, id: identity.id)
      assert Repo.get_by(ExternalIdentity, id: other.id)
      assert Repo.get_by(Actor, id: actor.id)
    end

    test "removes a user who left every synced group and org unit",
         %{directory: directory} = ctx do
      identity =
        directory_identity_fixture(directory: ctx.directory, idp_id: "user-1", member: false)

      actor = mark_created_by_directory(identity.actor_id, directory)
      stub_google(users: %{"user-1" => google_user("user-1", "Alice", "alice@example.com")})

      assert :ok = perform_job(WebhookSync, args(directory, "user-1"))

      refute Repo.get_by(ExternalIdentity, id: identity.id)
      refute Repo.get_by(Actor, id: actor.id)
    end

    test "ignores unknown users when org unit sync is off", %{directory: directory} do
      stub_google(users: %{"user-1" => google_user("user-1", "New", "new@example.com")})

      assert :ok = perform_job(WebhookSync, args(directory, "user-1"))

      assert Repo.all(ExternalIdentity) == []
    end

    test "skips a user without a primary email", %{directory: directory} = ctx do
      identity =
        directory_identity_fixture(
          directory: ctx.directory,
          idp_id: "user-1",
          name: "Old Name",
          member: true
        )

      user = google_user("user-1", "Bad", "bad@example.com") |> Map.delete("primaryEmail")
      stub_google(users: %{"user-1" => user})

      assert :ok = perform_job(WebhookSync, args(directory, "user-1"))

      assert Repo.get_by!(ExternalIdentity, id: identity.id).name == "Old Name"
    end

    test "fails on unexpected Google errors", %{directory: directory} = ctx do
      directory_identity_fixture(directory: ctx.directory, idp_id: "user-1", member: true)

      Req.Test.stub(APIClient, fn conn ->
        if conn.request_path == "/token" do
          Req.Test.json(conn, %{"access_token" => "token", "expires_in" => 3600})
        else
          conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{"error" => "boom"})
        end
      end)

      assert_raise Portal.Google.SyncError, fn ->
        perform_job(WebhookSync, args(directory, "user-1"))
      end
    end
  end

  describe "org unit memberships" do
    setup %{account: account} do
      directory = google_directory_fixture(account: account, orgunit_sync_enabled: true)
      base_directory = Repo.get_by!(Portal.Directory, id: directory.id)

      eng =
        org_unit_group_fixture(
          account: account,
          directory: base_directory,
          idp_id: "ou-eng",
          name: "Engineering"
        )

      backend =
        org_unit_group_fixture(
          account: account,
          directory: base_directory,
          idp_id: "ou-backend",
          name: "Backend"
        )

      sales =
        org_unit_group_fixture(
          account: account,
          directory: base_directory,
          idp_id: "ou-sales",
          name: "Sales"
        )

      org_units = [
        %{"orgUnitId" => "ou-eng", "orgUnitPath" => "/Engineering"},
        %{"orgUnitId" => "ou-backend", "orgUnitPath" => "/Engineering/Backend"},
        %{"orgUnitId" => "ou-sales", "orgUnitPath" => "/Sales"}
      ]

      %{
        directory: directory,
        base_directory: base_directory,
        eng: eng,
        backend: backend,
        sales: sales,
        org_units: org_units
      }
    end

    test "creates an identity for a new user in a tracked org unit",
         %{directory: directory, eng: eng, backend: backend, sales: sales, org_units: org_units} do
      user = google_user("user-1", "Alice", "alice@example.com", org_unit: "/Engineering/Backend")
      stub_google(users: %{"user-1" => user}, org_units: org_units)

      assert :ok = perform_job(WebhookSync, args(directory, "user-1"))

      identity = Repo.get_by!(ExternalIdentity, idp_id: "user-1")
      assert identity.directory_id == directory.id
      assert Repo.get_by(Membership, actor_id: identity.actor_id, group_id: eng.id)
      assert Repo.get_by(Membership, actor_id: identity.actor_id, group_id: backend.id)
      refute Repo.get_by(Membership, actor_id: identity.actor_id, group_id: sales.id)
    end

    test "moves org unit memberships when a user changes org unit",
         %{directory: directory, eng: eng, sales: sales, org_units: org_units} = ctx do
      identity =
        directory_identity_fixture(directory: ctx.directory, idp_id: "user-1", member: true)

      actor = Actor |> Repo.get_by!(id: identity.actor_id) |> Repo.preload(:account)
      membership_fixture(actor: actor, group: eng)

      group =
        group_fixture(account: ctx.account, directory: ctx.base_directory, idp_id: "group-1")

      membership_fixture(actor: actor, group: group)

      user = google_user("user-1", "Alice", "alice@example.com", org_unit: "/Sales")
      stub_google(users: %{"user-1" => user}, org_units: org_units)

      assert :ok = perform_job(WebhookSync, args(directory, "user-1"))

      refute Repo.get_by(Membership, actor_id: actor.id, group_id: eng.id)
      assert Repo.get_by(Membership, actor_id: actor.id, group_id: sales.id)
      assert Repo.get_by(Membership, actor_id: actor.id, group_id: group.id)
    end

    test "removes a user who moved out of every tracked org unit",
         %{directory: directory, eng: eng, org_units: org_units} = ctx do
      identity =
        directory_identity_fixture(directory: ctx.directory, idp_id: "user-1", member: false)

      actor = mark_created_by_directory(identity.actor_id, directory)
      membership_fixture(actor: actor, group: eng)

      user = google_user("user-1", "Alice", "alice@example.com", org_unit: "/Marketing")
      stub_google(users: %{"user-1" => user}, org_units: org_units)

      assert :ok = perform_job(WebhookSync, args(directory, "user-1"))

      refute Repo.get_by(Membership, actor_id: actor.id)
      refute Repo.get_by(ExternalIdentity, id: identity.id)
      refute Repo.get_by(Actor, id: actor.id)
    end

    test "ignores a new user outside every tracked org unit",
         %{directory: directory, org_units: org_units} do
      user = google_user("user-1", "Alice", "alice@example.com", org_unit: "/Marketing")
      stub_google(users: %{"user-1" => user}, org_units: org_units)

      assert :ok = perform_job(WebhookSync, args(directory, "user-1"))

      assert Repo.all(ExternalIdentity) == []
    end
  end

  test "snoozes while a full sync for the directory is executing",
       %{directory: directory} = ctx do
    identity =
      directory_identity_fixture(directory: ctx.directory, idp_id: "user-1", member: true)

    stub_google(users: %{})

    executing_job(Sync.new(%{account_id: directory.account_id, directory_id: directory.id}))

    assert {:snooze, seconds} = perform_job(WebhookSync, args(directory, "user-1"))
    assert seconds in 16..45
    assert Repo.get_by(ExternalIdentity, id: identity.id)
  end

  test "skips accounts without directory sync" do
    account = account_fixture(features: %{idp_sync: false})
    directory = google_directory_fixture(account: account)
    identity = directory_identity_fixture(directory: directory, idp_id: "user-1", member: true)
    stub_google(users: %{})

    assert :ok = perform_job(WebhookSync, args(directory, "user-1"))

    assert Repo.get_by(ExternalIdentity, id: identity.id)
  end

  test "skips disabled directories", %{account: account} do
    directory = google_directory_fixture(account: account, is_disabled: true)
    identity = directory_identity_fixture(directory: directory, idp_id: "user-1", member: true)
    stub_google(users: %{})

    assert :ok = perform_job(WebhookSync, args(directory, "user-1"))

    assert Repo.get_by(ExternalIdentity, id: identity.id)
  end

  defp args(directory, user_id) do
    %{account_id: directory.account_id, directory_id: directory.id, user_id: user_id}
  end

  # Identities only exist through a synced group or org unit, so give each one
  # a group membership unless a test wants a user without any.

  defp google_user(id, name, email, opts \\ []) do
    %{
      "id" => id,
      "primaryEmail" => email,
      "name" => %{"fullName" => name, "givenName" => name, "familyName" => "User"},
      "suspended" => Keyword.get(opts, :suspended, false),
      "archived" => Keyword.get(opts, :archived, false),
      "orgUnitPath" => Keyword.get(opts, :org_unit, "/")
    }
  end

  defp stub_google(opts) do
    users = Keyword.get(opts, :users, %{})
    org_units = Keyword.get(opts, :org_units, [])

    Req.Test.stub(APIClient, fn conn ->
      path = conn.request_path

      cond do
        path == "/token" ->
          Req.Test.json(conn, %{"access_token" => "token", "expires_in" => 3600})

        match?(
          ["admin", "directory", "v1", "users", _],
          Path.split(String.trim_leading(path, "/"))
        ) ->
          ["admin", "directory", "v1", "users", id] = Path.split(String.trim_leading(path, "/"))
          json_or_404(conn, users[id])

        path == "/admin/directory/v1/customer/my_customer/orgunits" ->
          Req.Test.json(conn, %{"organizationUnits" => org_units})

        true ->
          Req.Test.json(conn, %{"error" => "unexpected: #{path}"})
      end
    end)
  end

  defp json_or_404(conn, nil) do
    conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"error" => %{"code" => 404}})
  end

  defp json_or_404(conn, body), do: Req.Test.json(conn, body)
end
