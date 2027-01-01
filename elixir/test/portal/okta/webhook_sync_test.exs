defmodule Portal.Okta.WebhookSyncTest do
  use Portal.DataCase, async: true
  use Oban.Testing, repo: Portal.Repo

  import Portal.ActorFixtures
  import Portal.AccountFixtures
  import Portal.GroupFixtures
  import Portal.IdentityFixtures
  import Portal.MembershipFixtures
  import Portal.ObanFixtures
  import Portal.OktaDirectoryFixtures

  alias Portal.Actor
  alias Portal.ExternalIdentity
  alias Portal.Group
  alias Portal.Membership
  alias Portal.Okta.APIClient
  alias Portal.Okta.Sync
  alias Portal.Okta.WebhookSync

  @test_jwk JOSE.JWK.generate_key({:rsa, 1024})
  @test_private_key_jwk @test_jwk |> JOSE.JWK.to_map() |> elem(1)

  setup do
    account = account_fixture(features: %{idp_sync: true})

    directory =
      okta_directory_fixture(
        account: account,
        private_key_jwk: @test_private_key_jwk,
        kid: "test_kid"
      )

    base_directory = Repo.get_by!(Portal.Directory, id: directory.id)

    Req.Test.stub(APIClient, fn conn ->
      Req.Test.json(conn, %{"error" => "not mocked"})
    end)

    %{account: account, directory: directory, base_directory: base_directory}
  end

  describe "user events" do
    test "updates an existing identity", %{directory: directory} = ctx do
      identity =
        directory_identity_fixture(
          directory: ctx.directory,
          idp_id: "user-1",
          name: "Old Name",
          email: "old@example.com"
        )

      stub_okta(
        users: %{"user-1" => okta_user("user-1", "New", "Name", "new@example.com")},
        apps_for: %{"user-1" => ["app-1"]}
      )

      assert :ok = perform_job(WebhookSync, user_args(directory, "user-1"))

      identity = Repo.get_by!(ExternalIdentity, id: identity.id)
      assert identity.name == "New Name"
      assert identity.email == "new@example.com"
    end

    test "creates an identity and its memberships for a user assigned to an application",
         %{account: account, directory: directory, base_directory: base_directory} do
      tracked = group_fixture(account: account, directory: base_directory, idp_id: "group-1")

      stub_okta(
        users: %{"user-1" => okta_user("user-1", "Alice", "Smith", "alice@example.com")},
        apps_for: %{"user-1" => ["app-1"]},
        groups_for: %{"user-1" => ["group-1", "group-untracked"]}
      )

      assert :ok = perform_job(WebhookSync, user_args(directory, "user-1"))

      identity = Repo.get_by!(ExternalIdentity, idp_id: "user-1")
      assert identity.directory_id == directory.id
      assert [membership] = Repo.all_by(Membership, actor_id: identity.actor_id)
      assert membership.group_id == tracked.id
      refute Repo.get_by(Group, idp_id: "group-untracked")
    end

    test "moves a user's memberships when their groups change",
         %{account: account, directory: directory, base_directory: base_directory} = ctx do
      identity = directory_identity_fixture(directory: ctx.directory, idp_id: "user-1")
      actor = Actor |> Repo.get_by!(id: identity.actor_id) |> Repo.preload(:account)
      old = group_fixture(account: account, directory: base_directory, idp_id: "group-old")
      new = group_fixture(account: account, directory: base_directory, idp_id: "group-new")
      membership_fixture(actor: actor, group: old)

      stub_okta(
        users: %{"user-1" => okta_user("user-1", "Alice", "Smith", "alice@example.com")},
        apps_for: %{"user-1" => ["app-1"]},
        groups_for: %{"user-1" => ["group-new"]}
      )

      assert :ok = perform_job(WebhookSync, user_args(directory, "user-1"))

      refute Repo.get_by(Membership, actor_id: actor.id, group_id: old.id)
      assert Repo.get_by(Membership, actor_id: actor.id, group_id: new.id)
    end

    test "disables the actor the directory created when Okta deactivates its user, and re-enables it",
         %{account: account, directory: directory, base_directory: base_directory} = ctx do
      identity = directory_identity_fixture(directory: ctx.directory, idp_id: "user-1")
      actor = mark_created_by_directory(identity.actor_id, directory)
      group = group_fixture(account: account, directory: base_directory, idp_id: "group-1")
      membership_fixture(actor: actor, group: group)

      stub_okta(
        users: %{
          "user-1" => okta_user("user-1", "Gone", "User", "gone@example.com", "DEPROVISIONED")
        },
        apps_for: %{"user-1" => ["app-1"]},
        groups_for: %{"user-1" => ["group-1"]}
      )

      assert :ok = perform_job(WebhookSync, user_args(directory, "user-1"))

      actor = Repo.get_by!(Actor, id: actor.id)
      assert actor.is_disabled
      assert actor.disabled_by_directory_id == directory.id
      assert Repo.get_by(ExternalIdentity, id: identity.id)
      assert Repo.get_by(Membership, actor_id: actor.id, group_id: group.id)

      stub_okta(
        users: %{"user-1" => okta_user("user-1", "Back", "User", "gone@example.com")},
        apps_for: %{"user-1" => ["app-1"]},
        groups_for: %{"user-1" => ["group-1"]}
      )

      assert :ok = perform_job(WebhookSync, user_args(directory, "user-1"))

      actor = Repo.get_by!(Actor, id: actor.id)
      refute actor.is_disabled
      assert actor.disabled_by_directory_id == nil
    end

    test "removes a suspended user whose actor the directory did not create",
         %{account: account, directory: directory, base_directory: base_directory} = ctx do
      identity = directory_identity_fixture(directory: ctx.directory, idp_id: "user-1")
      actor = Repo.preload(Repo.get_by!(Actor, id: identity.actor_id), :account)
      group = group_fixture(account: account, directory: base_directory, idp_id: "group-1")
      membership_fixture(actor: actor, group: group)

      stub_okta(
        users: %{"user-1" => okta_user("user-1", "Gone", "User", "gone@example.com", "SUSPENDED")},
        apps_for: %{"user-1" => ["app-1"]}
      )

      assert :ok = perform_job(WebhookSync, user_args(directory, "user-1"))

      refute Repo.get_by(ExternalIdentity, id: identity.id)
      refute Repo.get_by(Membership, actor_id: actor.id)
      refute Repo.get_by!(Actor, id: actor.id).is_disabled
    end

    test "removes a suspended user no application is assigned to even when the directory created the actor",
         %{directory: directory} = ctx do
      identity = directory_identity_fixture(directory: ctx.directory, idp_id: "user-1")
      actor = mark_created_by_directory(identity.actor_id, directory)

      stub_okta(
        users: %{"user-1" => okta_user("user-1", "Gone", "User", "gone@example.com", "SUSPENDED")},
        apps_for: %{"user-1" => []}
      )

      assert :ok = perform_job(WebhookSync, user_args(directory, "user-1"))

      refute Repo.get_by(ExternalIdentity, id: identity.id)
      refute Repo.get_by(Actor, id: actor.id)
    end

    test "removes a user Okta no longer returns", %{directory: directory} = ctx do
      identity = directory_identity_fixture(directory: ctx.directory, idp_id: "user-1")
      stub_okta(users: %{}, apps_for: %{"user-1" => ["app-1"]})

      assert :ok = perform_job(WebhookSync, user_args(directory, "user-1"))

      refute Repo.get_by(ExternalIdentity, id: identity.id)
    end

    test "removes a user no application is assigned to", %{directory: directory} = ctx do
      identity = directory_identity_fixture(directory: ctx.directory, idp_id: "user-1")

      stub_okta(
        users: %{"user-1" => okta_user("user-1", "Alice", "Smith", "alice@example.com")},
        apps_for: %{"user-1" => []}
      )

      assert :ok = perform_job(WebhookSync, user_args(directory, "user-1"))

      refute Repo.get_by(ExternalIdentity, id: identity.id)
    end

    test "ignores an unknown user no application is assigned to", %{directory: directory} do
      stub_okta(
        users: %{"user-1" => okta_user("user-1", "Alice", "Smith", "alice@example.com")},
        apps_for: %{"user-1" => []}
      )

      assert :ok = perform_job(WebhookSync, user_args(directory, "user-1"))

      assert Repo.all(ExternalIdentity) == []
    end

    test "does not look up a user no application is assigned to", %{directory: directory} = ctx do
      identity = directory_identity_fixture(directory: ctx.directory, idp_id: "user-1")
      stub_okta(users: %{"user-1" => :forbidden}, apps_for: %{"user-1" => []})

      assert :ok = perform_job(WebhookSync, user_args(directory, "user-1"))

      refute Repo.get_by(ExternalIdentity, id: identity.id)
    end

    test "removes a user the assignment query no longer finds", %{directory: directory} = ctx do
      identity = directory_identity_fixture(directory: ctx.directory, idp_id: "user-1")
      stub_okta(apps_for: %{"user-1" => :not_found})

      assert :ok = perform_job(WebhookSync, user_args(directory, "user-1"))

      refute Repo.get_by(ExternalIdentity, id: identity.id)
    end

    test "skips a user without an email", %{directory: directory} do
      stub_okta(
        users: %{"user-1" => okta_user("user-1", "Alice", "Smith", nil)},
        apps_for: %{"user-1" => ["app-1"]}
      )

      assert :ok = perform_job(WebhookSync, user_args(directory, "user-1"))

      assert Repo.all(ExternalIdentity) == []
    end

    test "fails when an assigned user cannot be read", %{directory: directory} = ctx do
      identity = directory_identity_fixture(directory: ctx.directory, idp_id: "user-1")
      stub_okta(users: %{"user-1" => :forbidden}, apps_for: %{"user-1" => ["app-1"]})

      error =
        assert_raise Portal.Okta.SyncError, fn ->
          perform_job(WebhookSync, user_args(directory, "user-1"))
        end

      assert error.step == :get_user
      assert Repo.get_by(ExternalIdentity, id: identity.id)
    end

    test "keeps the identity when the assignment query fails", %{directory: directory} = ctx do
      identity = directory_identity_fixture(directory: ctx.directory, idp_id: "user-1")
      stub_okta(apps_for: %{"user-1" => :forbidden})

      error =
        assert_raise Portal.Okta.SyncError, fn ->
          perform_job(WebhookSync, user_args(directory, "user-1"))
        end

      assert error.step == :list_user_apps
      assert Repo.get_by(ExternalIdentity, id: identity.id)
    end
  end

  describe "group events" do
    test "renames a tracked group and resyncs its members",
         %{account: account, directory: directory, base_directory: base_directory} = ctx do
      group =
        group_fixture(account: account, directory: base_directory, idp_id: "group-1", name: "Old")

      alice = directory_identity_fixture(directory: ctx.directory, idp_id: "user-alice")
      carol = directory_identity_fixture(directory: ctx.directory, idp_id: "user-carol")
      carol_actor = Actor |> Repo.get_by!(id: carol.actor_id) |> Repo.preload(:account)
      membership_fixture(actor: carol_actor, group: group)

      stub_okta(
        groups: %{"group-1" => {"Engineering", ["user-alice", "user-unknown"]}},
        apps_for_group: %{"group-1" => ["app-1"]}
      )

      assert :ok = perform_job(WebhookSync, group_args(directory, "group-1"))

      assert Repo.get_by!(Group, id: group.id).name == "Engineering"
      assert Repo.get_by(Membership, actor_id: alice.actor_id, group_id: group.id)
      refute Repo.get_by(Membership, actor_id: carol_actor.id, group_id: group.id)
      refute Repo.get_by(ExternalIdentity, idp_id: "user-unknown")
    end

    test "deletes a tracked group Okta no longer returns",
         %{account: account, directory: directory, base_directory: base_directory} do
      group = group_fixture(account: account, directory: base_directory, idp_id: "group-1")
      stub_okta(groups: %{}, apps_for_group: %{"group-1" => ["app-1"]})

      assert :ok = perform_job(WebhookSync, group_args(directory, "group-1"))

      refute Repo.get_by(Group, id: group.id)
    end

    test "creates a group an application was assigned with its members",
         %{directory: directory} = ctx do
      alice = directory_identity_fixture(directory: ctx.directory, idp_id: "user-alice")

      stub_okta(
        groups: %{"group-1" => {"Engineering", ["user-alice"]}},
        apps_for_group: %{"group-1" => ["app-1"]}
      )

      assert :ok = perform_job(WebhookSync, group_args(directory, "group-1"))

      group = Repo.get_by!(Group, idp_id: "group-1")
      assert group.name == "Engineering"
      assert group.directory_id == directory.id
      assert Repo.get_by(Membership, actor_id: alice.actor_id, group_id: group.id)
    end

    test "deletes a tracked group no application is assigned to",
         %{account: account, directory: directory, base_directory: base_directory} = ctx do
      group = group_fixture(account: account, directory: base_directory, idp_id: "group-1")
      carol = directory_identity_fixture(directory: ctx.directory, idp_id: "user-carol")
      carol_actor = Actor |> Repo.get_by!(id: carol.actor_id) |> Repo.preload(:account)
      membership_fixture(actor: carol_actor, group: group)

      stub_okta(groups: %{"group-1" => {"Engineering", ["user-carol"]}}, apps_for_group: %{})

      assert :ok = perform_job(WebhookSync, group_args(directory, "group-1"))

      refute Repo.get_by(Group, id: group.id)
      refute Repo.get_by(Membership, actor_id: carol_actor.id)
    end

    test "ignores an unknown group no application is assigned to", %{directory: directory} do
      stub_okta(groups: %{"group-1" => {"Engineering", []}}, apps_for_group: %{})

      assert :ok = perform_job(WebhookSync, group_args(directory, "group-1"))

      assert Repo.all(Group) == []
    end

    test "does not look up a group no application is assigned to",
         %{account: account, directory: directory, base_directory: base_directory} do
      group = group_fixture(account: account, directory: base_directory, idp_id: "group-1")
      stub_okta(groups: %{"group-1" => :forbidden}, apps_for_group: %{})

      assert :ok = perform_job(WebhookSync, group_args(directory, "group-1"))

      refute Repo.get_by(Group, id: group.id)
    end

    test "removes a group the assignment query no longer finds",
         %{account: account, directory: directory, base_directory: base_directory} do
      group = group_fixture(account: account, directory: base_directory, idp_id: "group-1")
      stub_okta(apps_for_group: %{"group-1" => :not_found})

      assert :ok = perform_job(WebhookSync, group_args(directory, "group-1"))

      refute Repo.get_by(Group, id: group.id)
    end

    test "fails when an assigned group cannot be read",
         %{account: account, directory: directory, base_directory: base_directory} = ctx do
      group = group_fixture(account: account, directory: base_directory, idp_id: "group-1")
      carol = directory_identity_fixture(directory: ctx.directory, idp_id: "user-carol")
      carol_actor = Actor |> Repo.get_by!(id: carol.actor_id) |> Repo.preload(:account)
      membership_fixture(actor: carol_actor, group: group)
      stub_okta(groups: %{"group-1" => :forbidden}, apps_for_group: %{"group-1" => ["app-1"]})

      error =
        assert_raise Portal.Okta.SyncError, fn ->
          perform_job(WebhookSync, group_args(directory, "group-1"))
        end

      assert error.step == :get_group
      assert Repo.get_by(Group, id: group.id)
      assert Repo.get_by(Membership, actor_id: carol_actor.id, group_id: group.id)
    end

    test "keeps the group and its members when the assignment query fails",
         %{account: account, directory: directory, base_directory: base_directory} = ctx do
      group = group_fixture(account: account, directory: base_directory, idp_id: "group-1")
      carol = directory_identity_fixture(directory: ctx.directory, idp_id: "user-carol")
      carol_actor = Actor |> Repo.get_by!(id: carol.actor_id) |> Repo.preload(:account)
      membership_fixture(actor: carol_actor, group: group)
      stub_okta(apps_for_group: %{"group-1" => :forbidden})

      error =
        assert_raise Portal.Okta.SyncError, fn ->
          perform_job(WebhookSync, group_args(directory, "group-1"))
        end

      assert error.step == :list_group_apps
      assert Repo.get_by(Group, id: group.id)
      assert Repo.get_by(Membership, actor_id: carol_actor.id, group_id: group.id)
    end
  end

  test "removes a user whose Okta record has no status", %{directory: directory} = ctx do
    directory_identity_fixture(directory: ctx.directory, idp_id: "user-1")
    user = okta_user("user-1", "Ada", "Lovelace", "ada@example.com") |> Map.delete("status")
    stub_okta(users: %{"user-1" => user}, apps_for: %{"user-1" => ["app-1"]})

    assert :ok = perform_job(WebhookSync, user_args(directory, "user-1"))
    refute Portal.Repo.get_by(ExternalIdentity, idp_id: "user-1")
  end

  test "ignores jobs that name no user or group", %{directory: directory} do
    args = %{
      account_id: directory.account_id,
      directory_id: directory.id,
      resource: "app",
      resource_id: "app-1"
    }

    assert :ok = perform_job(WebhookSync, args)
    assert :ok = perform_job(WebhookSync, %{})
  end

  for {step, failing, kind} <- [
        {:get_user, ["users", "user-1"], :transport},
        {:get_group, ["groups", "group-1"], :status},
        {:get_group, ["groups", "group-1"], :transport},
        {:list_user_apps, ["apps"], :status},
        {:list_user_apps, ["apps"], :transport},
        {:list_group_apps, ["groups", "group-1", "apps"], :status},
        {:list_group_apps, ["groups", "group-1", "apps"], :transport},
        {:stream_user_groups, ["users", "user-1", "groups"], :status},
        {:stream_user_groups, ["users", "user-1", "groups"], :malformed}
      ] do
    test "fails on a #{kind} error from #{step}", %{directory: directory} do
      stub_failure(unquote(failing), unquote(kind))

      args =
        if unquote(step) in [:get_group, :list_group_apps] do
          group_args(directory, "group-1")
        else
          user_args(directory, "user-1")
        end

      error = assert_raise(Portal.Okta.SyncError, fn -> perform_job(WebhookSync, args) end)
      assert error.step == unquote(step)
    end
  end

  test "snoozes while a full sync for the directory is executing",
       %{directory: directory} = ctx do
    identity = directory_identity_fixture(directory: ctx.directory, idp_id: "user-1")
    stub_okta(users: %{})
    executing_job(Sync.new(%{account_id: directory.account_id, directory_id: directory.id}))

    assert {:snooze, seconds} = perform_job(WebhookSync, user_args(directory, "user-1"))
    assert seconds in 16..45
    assert Repo.get_by(ExternalIdentity, id: identity.id)
  end

  test "skips disabled directories", %{account: account} do
    directory =
      okta_directory_fixture(
        account: account,
        private_key_jwk: @test_private_key_jwk,
        kid: "test_kid",
        is_disabled: true
      )

    identity = directory_identity_fixture(directory: directory, idp_id: "user-1")
    stub_okta(users: %{})

    assert :ok = perform_job(WebhookSync, user_args(directory, "user-1"))

    assert Repo.get_by(ExternalIdentity, id: identity.id)
  end

  defp user_args(directory, user_id) do
    %{
      account_id: directory.account_id,
      directory_id: directory.id,
      resource: "user",
      resource_id: user_id
    }
  end

  defp group_args(directory, group_id) do
    %{
      account_id: directory.account_id,
      directory_id: directory.id,
      resource: "group",
      resource_id: group_id
    }
  end

  defp okta_user(id, first, last, email, status \\ "ACTIVE") do
    profile = %{"firstName" => first, "lastName" => last}
    profile = if email, do: Map.put(profile, "email", email), else: profile
    %{"id" => id, "status" => status, "profile" => profile}
  end

  defp stub_okta(opts) do
    users = Keyword.get(opts, :users, %{})
    apps_for = Keyword.get(opts, :apps_for, %{})
    groups_for = Keyword.get(opts, :groups_for, %{})
    groups = Keyword.get(opts, :groups, %{})
    apps_for_group = Keyword.get(opts, :apps_for_group, %{})

    Req.Test.stub(APIClient, fn conn ->
      segments = conn.request_path |> String.trim_leading("/") |> Path.split()

      case segments do
        ["oauth2", "v1", "token"] ->
          Req.Test.json(conn, %{
            "access_token" => "token",
            "token_type" => "DPoP",
            "expires_in" => 3600
          })

        ["api", "v1", "apps"] ->
          [_, user_id] =
            Regex.run(~r/user\.id eq "([^"]+)"/, URI.decode_query(conn.query_string)["filter"])

          json_apps(conn, Map.get(apps_for, user_id, []))

        ["api", "v1", "users", user_id, "groups"] ->
          Req.Test.json(
            conn,
            Enum.map(
              Map.get(groups_for, user_id, []),
              &%{"id" => &1, "profile" => %{"name" => &1}}
            )
          )

        ["api", "v1", "users", user_id] ->
          json_or_404(conn, users[user_id])

        ["api", "v1", "groups", group_id, "apps"] ->
          json_apps(conn, Map.get(apps_for_group, group_id, []))

        ["api", "v1", "groups", group_id, "users"] ->
          case groups[group_id] do
            {_name, member_ids} ->
              Req.Test.json(
                conn,
                Enum.map(member_ids, &okta_user(&1, "Member", &1, "#{&1}@example.com"))
              )

            nil ->
              json_or_404(conn, nil)
          end

        ["api", "v1", "groups", group_id] ->
          case groups[group_id] do
            {name, _members} ->
              Req.Test.json(conn, %{"id" => group_id, "profile" => %{"name" => name}})

            other ->
              json_or_404(conn, other)
          end

        _ ->
          Req.Test.json(conn, %{"error" => "unexpected: #{conn.request_path}"})
      end
    end)
  end

  defp stub_failure(failing, kind) do
    Req.Test.stub(APIClient, fn conn ->
      segments = conn.request_path |> String.trim_leading("/") |> Path.split()

      case segments do
        ["oauth2", "v1", "token"] ->
          Req.Test.json(conn, %{
            "access_token" => "token",
            "token_type" => "DPoP",
            "expires_in" => 3600
          })

        ["api", "v1" | ^failing] when kind == :status ->
          conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{"errorSummary" => "boom"})

        ["api", "v1" | ^failing] when kind == :malformed ->
          Req.Test.json(conn, [%{"profile" => %{"name" => "no id"}}])

        ["api", "v1" | ^failing] ->
          Req.Test.transport_error(conn, :econnrefused)

        ["api", "v1", "apps"] ->
          Req.Test.json(conn, [%{"id" => "app-1"}])

        ["api", "v1", "users", "user-1"] ->
          Req.Test.json(conn, okta_user("user-1", "Ada", "Lovelace", "ada@example.com"))

        ["api", "v1", "groups", "group-1", "apps"] ->
          Req.Test.json(conn, [%{"id" => "app-1"}])

        ["api", "v1", "groups", "group-1"] ->
          Req.Test.json(conn, %{"id" => "group-1", "profile" => %{"name" => "Group 1"}})

        _ ->
          Req.Test.json(conn, [])
      end
    end)
  end

  defp json_apps(conn, app_ids) when is_list(app_ids) do
    Req.Test.json(conn, Enum.map(app_ids, &%{"id" => &1}))
  end

  defp json_apps(conn, status), do: json_or_404(conn, status)

  defp json_or_404(conn, nil) do
    conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"errorCode" => "E0000007"})
  end

  defp json_or_404(conn, :not_found), do: json_or_404(conn, nil)

  defp json_or_404(conn, :forbidden) do
    conn |> Plug.Conn.put_status(403) |> Req.Test.json(%{"errorCode" => "E0000006"})
  end

  defp json_or_404(conn, body), do: Req.Test.json(conn, body)
end
