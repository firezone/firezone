defmodule Portal.SafeTest do
  use Portal.DataCase, async: true
  use Oban.Testing, repo: Portal.Repo
  import Ecto.Query
  import Portal.AccountFixtures
  import Portal.SubjectFixtures
  alias Portal.Safe
  alias Portal.Account

  defmodule FlakyRepo do
    @moduledoc false
    # Stands in for a pool that drops its connection during a transient
    # outage, raising the same error Postgrex surfaces in production.
    def one(_query),
      do: raise(DBConnection.ConnectionError, "ssl recv (idle): closed")
  end

  describe "connection errors" do
    setup do
      account = account_fixture()
      query = from(a in Account, where: a.id == ^account.id)
      %{account: account, query: query}
    end

    test "propagate to the caller", %{query: query} do
      assert_raise DBConnection.ConnectionError, fn ->
        query
        |> Safe.unscoped(FlakyRepo)
        |> Safe.one()
      end
    end
  end

  describe "delete/1" do
    test "returns not_found when the row was already deleted" do
      account = account_fixture()
      subject = admin_subject_fixture(account: account)
      site = Portal.SiteFixtures.site_fixture(account: account)

      assert {:ok, _site} = site |> Safe.scoped(subject) |> Safe.delete()
      assert {:error, :not_found} = site |> Safe.scoped(subject) |> Safe.delete()
    end
  end

  # Exhaustive specification of the authorization matrix encoded in
  # `Portal.Safe.permit/3`. Each assertion pins one clause so that an accidental
  # change to a permission rule fails a test rather than silently widening or
  # narrowing access. The actor-type heads are exercised directly, which is the
  # exact code path the `%Subject{}` head delegates to.

  @all_types [:account_admin_user, :api_client, :account_user, :service_account]

  describe "permit/3 grants" do
    test "Account: admin all actions, every type may read" do
      assert Safe.permit(:delete, Portal.Account, :account_admin_user) == :ok
      assert Safe.permit(:read, Portal.Account, :api_client) == :ok
      assert Safe.permit(:read, Portal.Account, :account_user) == :ok
      assert Safe.permit(:read, Portal.Account, :service_account) == :ok
    end

    test "Actor: admin and api_client only" do
      assert Safe.permit(:delete, Portal.Actor, :account_admin_user) == :ok
      assert Safe.permit(:delete, Portal.Actor, :api_client) == :ok
    end

    test "Group: admin and api_client all actions, account_user may read" do
      assert Safe.permit(:delete, Portal.Group, :account_admin_user) == :ok
      assert Safe.permit(:delete, Portal.Group, :api_client) == :ok
      assert Safe.permit(:read, Portal.Group, :account_user) == :ok
    end

    test "ExternalIdentity: admin and api_client only" do
      assert Safe.permit(:delete, Portal.ExternalIdentity, :account_admin_user) == :ok
      assert Safe.permit(:delete, Portal.ExternalIdentity, :api_client) == :ok
    end

    test "APIToken: admin only" do
      assert Safe.permit(:delete, Portal.APIToken, :account_admin_user) == :ok
    end

    test "Directory: admin all actions, api_client may read" do
      assert Safe.permit(:delete, Portal.Directory, :account_admin_user) == :ok
      assert Safe.permit(:read, Portal.Directory, :api_client) == :ok
    end

    test "AuthProvider (base): admin all actions, api_client may read" do
      assert Safe.permit(:delete, Portal.AuthProvider, :account_admin_user) == :ok
      assert Safe.permit(:read, Portal.AuthProvider, :api_client) == :ok
    end

    test "provider-specific AuthProviders: admin all actions, api_client may read" do
      for schema <- [
            Portal.Entra.AuthProvider,
            Portal.Google.AuthProvider,
            Portal.Okta.AuthProvider,
            Portal.OIDC.AuthProvider,
            Portal.EmailOTP.AuthProvider,
            Portal.Userpass.AuthProvider
          ] do
        assert Safe.permit(:delete, schema, :account_admin_user) == :ok
        assert Safe.permit(:read, schema, :api_client) == :ok
      end
    end

    test "provider-specific Directories: admin all actions, api_client may read" do
      for schema <- [Portal.Entra.Directory, Portal.Google.Directory, Portal.Okta.Directory] do
        assert Safe.permit(:delete, schema, :account_admin_user) == :ok
        assert Safe.permit(:read, schema, :api_client) == :ok
      end
    end

    test "PortalSession: admin only" do
      assert Safe.permit(:delete, Portal.PortalSession, :account_admin_user) == :ok
    end

    test "Oban.Job: admin may read" do
      assert Safe.permit(:read, Oban.Job, :account_admin_user) == :ok
    end

    test "Device: admin and api_client all actions, account_user/service_account read+insert" do
      assert Safe.permit(:delete, Portal.Device, :account_admin_user) == :ok
      assert Safe.permit(:update, Portal.Device, :account_admin_user) == :ok
      assert Safe.permit(:delete, Portal.Device, :api_client) == :ok
      assert Safe.permit(:update, Portal.Device, :api_client) == :ok

      for type <- [:account_user, :service_account] do
        assert Safe.permit(:read, Portal.Device, type) == :ok
        assert Safe.permit(:insert, Portal.Device, type) == :ok
        assert Safe.permit(:update, Portal.Device, type) == {:error, :unauthorized}
        assert Safe.permit(:delete, Portal.Device, type) == {:error, :unauthorized}
      end
    end

    test "PolicyAuthorization: any type may read and insert, only admin may delete" do
      for type <- @all_types do
        assert Safe.permit(:read, Portal.PolicyAuthorization, type) == :ok
        assert Safe.permit(:insert, Portal.PolicyAuthorization, type) == :ok
      end

      assert Safe.permit(:delete, Portal.PolicyAuthorization, :account_admin_user) == :ok
    end

    test "Site: admin and api_client all actions, every type may read" do
      assert Safe.permit(:delete, Portal.Site, :account_admin_user) == :ok
      assert Safe.permit(:delete, Portal.Site, :api_client) == :ok
      assert Safe.permit(:read, Portal.Site, :account_user) == :ok
      assert Safe.permit(:read, Portal.Site, :service_account) == :ok
    end

    test "DeviceToken: admin and api_client only" do
      assert Safe.permit(:delete, Portal.DeviceToken, :account_admin_user) == :ok
      assert Safe.permit(:delete, Portal.DeviceToken, :api_client) == :ok
    end

    test "Resource: admin and api_client all actions, every type may read" do
      assert Safe.permit(:delete, Portal.Resource, :account_admin_user) == :ok
      assert Safe.permit(:delete, Portal.Resource, :api_client) == :ok
      assert Safe.permit(:read, Portal.Resource, :account_user) == :ok
    end

    test "Policy: admin and api_client all actions, every type may read" do
      assert Safe.permit(:delete, Portal.Policy, :account_admin_user) == :ok
      assert Safe.permit(:delete, Portal.Policy, :api_client) == :ok
      assert Safe.permit(:read, Portal.Policy, :account_user) == :ok
    end

    test "Membership: admin and api_client all actions, every type may read" do
      assert Safe.permit(:delete, Portal.Membership, :account_admin_user) == :ok
      assert Safe.permit(:delete, Portal.Membership, :api_client) == :ok
      assert Safe.permit(:read, Portal.Membership, :account_user) == :ok
    end

    test "ChangeLog: admin and api_client may read" do
      assert Safe.permit(:read, Portal.ChangeLog, :account_admin_user) == :ok
      assert Safe.permit(:read, Portal.ChangeLog, :api_client) == :ok
    end

    test "SessionLog: admin and api_client may read" do
      assert Safe.permit(:read, Portal.SessionLog, :account_admin_user) == :ok
      assert Safe.permit(:read, Portal.SessionLog, :api_client) == :ok
    end

    test "FlowLog: admin and api_client may read" do
      assert Safe.permit(:read, Portal.FlowLog, :account_admin_user) == :ok
      assert Safe.permit(:read, Portal.FlowLog, :api_client) == :ok
    end

    test "APIRequestLog: admin and api_client may read" do
      assert Safe.permit(:read, Portal.APIRequestLog, :account_admin_user) == :ok
      assert Safe.permit(:read, Portal.APIRequestLog, :api_client) == :ok
    end
  end

  describe "permit/3 denials" do
    test "lower-privilege types are denied admin-only schemas" do
      assert Safe.permit(:read, Portal.Actor, :account_user) == {:error, :unauthorized}

      assert Safe.permit(:read, Portal.ExternalIdentity, :service_account) ==
               {:error, :unauthorized}

      assert Safe.permit(:read, Portal.APIToken, :api_client) == {:error, :unauthorized}
      assert Safe.permit(:read, Portal.DeviceToken, :account_user) == {:error, :unauthorized}
    end

    test "non-read actions are denied where only read is granted" do
      assert Safe.permit(:delete, Portal.Directory, :api_client) == {:error, :unauthorized}
      assert Safe.permit(:update, Portal.AuthProvider, :api_client) == {:error, :unauthorized}

      assert Safe.permit(:delete, Portal.ChangeLog, :account_admin_user) ==
               {:error, :unauthorized}

      assert Safe.permit(:delete, Portal.Site, :account_user) == {:error, :unauthorized}

      assert Safe.permit(:delete, Portal.PolicyAuthorization, :account_user) ==
               {:error, :unauthorized}
    end

    test "service_account may not read Group" do
      assert Safe.permit(:read, Portal.Group, :service_account) == {:error, :unauthorized}
    end

    test "unknown schema/type combinations fall through to unauthorized" do
      assert Safe.permit(:read, __MODULE__, :account_admin_user) == {:error, :unauthorized}
      assert Safe.permit(:delete, Portal.ChangeLog, :service_account) == {:error, :unauthorized}
    end
  end

  describe "scoped bulk writes" do
    setup do
      account = account_fixture()
      other_account = account_fixture()

      %{
        account: account,
        other_account: other_account,
        subject: admin_subject_fixture(account: account)
      }
    end

    test "insert_all stamps the subject's account on entries that omit it", %{
      account: account,
      subject: subject
    } do
      assert {1, nil} =
               Safe.scoped(subject)
               |> Safe.insert_all(Portal.Group, [group_entry("Stamped")])

      assert [group] = Repo.all(Portal.Group)
      assert group.account_id == account.id
      assert group.name == "Stamped"
    end

    test "insert_all refuses entries naming another account", %{
      other_account: other_account,
      subject: subject
    } do
      entries = [group_entry("Mine"), group_entry("Theirs", other_account.id)]

      assert {:error, :unauthorized} =
               Safe.scoped(subject) |> Safe.insert_all(Portal.Group, entries)

      assert Repo.all(Portal.Group) == []
    end

    test "insert_all refuses the query form", %{subject: subject} do
      query = from(g in Portal.Group, select: %{})

      assert {:error, :unauthorized} =
               Safe.scoped(subject) |> Safe.insert_all(Portal.Group, query)
    end

    test "update_all only touches rows in the subject's account", %{
      account: account,
      other_account: other_account,
      subject: subject
    } do
      Safe.unscoped()
      |> Safe.insert_all(Portal.Group, [
        group_entry("Mine", account.id),
        group_entry("Theirs", other_account.id)
      ])

      assert {1, nil} =
               from(g in Portal.Group)
               |> Safe.scoped(subject)
               |> Safe.update_all(set: [name: "Renamed"])

      assert Repo.get_by!(Portal.Group, account_id: account.id).name == "Renamed"
      assert Repo.get_by!(Portal.Group, account_id: other_account.id).name == "Theirs"
    end
  end

  defp group_entry(name, account_id \\ nil) do
    now = DateTime.utc_now()

    entry = %{
      id: Ecto.UUID.generate(),
      name: name,
      type: :static,
      entity_type: :group,
      inserted_at: now,
      updated_at: now
    }

    if account_id, do: Map.put(entry, :account_id, account_id), else: entry
  end

  describe "legacy_gateway actor" do
    setup do
      account = account_fixture()
      actor = Portal.ActorFixtures.legacy_gateway_actor_fixture(account: account)
      %{account: account, actor: actor, subject: admin_subject_fixture(account: account)}
    end

    test "is hidden from scoped reads", %{actor: actor, subject: subject} do
      assert from(a in Portal.Actor, where: a.id == ^actor.id)
             |> Safe.scoped(subject)
             |> Safe.one() == nil

      refute actor.id in (from(a in Portal.Actor)
                          |> Safe.scoped(subject)
                          |> Safe.all()
                          |> Enum.map(& &1.id))

      assert from(a in Portal.Actor, where: a.id == ^actor.id)
             |> Safe.scoped(subject)
             |> Safe.aggregate(:count) == 0
    end

    test "stays visible to unscoped reads", %{actor: actor} do
      assert %Portal.Actor{} =
               from(a in Portal.Actor, where: a.id == ^actor.id) |> Safe.unscoped() |> Safe.one()
    end

    test "cannot be deleted or bulk-changed by an admin", %{actor: actor, subject: subject} do
      assert {:error, :unauthorized} = actor |> Safe.scoped(subject) |> Safe.delete()

      assert {:error, :unauthorized} =
               actor |> Ecto.Changeset.change() |> Safe.scoped(subject) |> Safe.delete()

      assert {0, _} =
               from(a in Portal.Actor, where: a.id == ^actor.id)
               |> Safe.scoped(subject)
               |> Safe.delete_all()

      assert {0, _} =
               from(a in Portal.Actor, where: a.id == ^actor.id)
               |> Safe.scoped(subject)
               |> Safe.update_all(set: [name: "Renamed"])

      assert %Portal.Actor{name: "Legacy Gateway"} = Repo.get_by(Portal.Actor, id: actor.id)
    end

    test "as a subject type it may only read Sites and register and update Gateways" do
      for {action, schema} <- [
            {:read, Portal.Site},
            {:read, Portal.Device},
            {:insert, Portal.Device},
            {:update, Portal.Device}
          ] do
        assert Safe.permit(action, schema, :legacy_gateway) == :ok
      end

      for {action, schema} <- [
            {:update, Portal.Site},
            {:delete, Portal.Device},
            {:read, Portal.SiteDevice},
            {:read, Portal.DeviceToken},
            {:insert, Portal.DeviceToken},
            {:read, Portal.Resource},
            {:read, Portal.Policy},
            {:read, Portal.Membership},
            {:read, Portal.PolicyAuthorization},
            {:insert, Portal.PolicyAuthorization},
            {:read, Portal.Account},
            {:read, Portal.Actor}
          ] do
        assert Safe.permit(action, schema, :legacy_gateway) == {:error, :unauthorized}
      end
    end
  end

  describe "writes that need a recent sign-in" do
    setup do
      account = account_fixture()
      fresh = admin_subject_fixture(account: account)

      session =
        Portal.PortalSessionFixtures.portal_session_fixture(
          account: account,
          actor: fresh.actor,
          auth_provider:
            Repo.get_by!(Portal.AuthProvider,
              account_id: account.id,
              id: fresh.credential.auth_provider_id
            ),
          inserted_at: DateTime.add(DateTime.utc_now(), -2, :hour)
        )

      %{
        account: account,
        fresh: fresh,
        stale: admin_subject_fixture(account: account, actor: fresh.actor, session: session)
      }
    end

    test "trust anchor creates, updates and deletes", %{
      account: account,
      fresh: fresh,
      stale: stale
    } do
      anchor = Portal.TrustAnchorFixtures.trust_anchor_fixture(account: account)
      changeset = Ecto.Changeset.change(anchor, name: "Renamed")

      assert {:error, :reauthentication_required} =
               changeset |> Safe.scoped(stale) |> Safe.update()

      assert {:error, :reauthentication_required} = anchor |> Safe.scoped(stale) |> Safe.delete()

      assert {:error, :reauthentication_required} =
               %Portal.TrustAnchor{account_id: account.id}
               |> Ecto.Changeset.change(name: "New")
               |> Safe.scoped(stale)
               |> Safe.insert()

      assert Repo.get_by!(Portal.TrustAnchor, account_id: account.id, id: anchor.id).name ==
               anchor.name

      assert {:ok, %{name: "Renamed"}} = changeset |> Safe.scoped(fresh) |> Safe.update()
      assert {:ok, _anchor} = anchor |> Safe.scoped(fresh) |> Safe.delete()
    end

    test "auth provider updates and deletes", %{account: account, fresh: fresh, stale: stale} do
      provider = Portal.AuthProviderFixtures.oidc_provider_fixture(account: account)
      changeset = Ecto.Changeset.change(provider, name: "Renamed")

      assert {:error, :reauthentication_required} =
               changeset |> Safe.scoped(stale) |> Safe.update()

      assert {:error, :reauthentication_required} =
               provider |> Safe.scoped(stale) |> Safe.delete()

      assert {:ok, %{name: "Renamed"}} = changeset |> Safe.scoped(fresh) |> Safe.update()
    end

    test "directory updates and deletes", %{account: account, fresh: fresh, stale: stale} do
      directory = Portal.GoogleDirectoryFixtures.google_directory_fixture(account: account)
      changeset = Ecto.Changeset.change(directory, name: "Renamed")

      assert {:error, :reauthentication_required} =
               changeset |> Safe.scoped(stale) |> Safe.update()

      assert {:error, :reauthentication_required} =
               directory |> Safe.scoped(stale) |> Safe.delete()

      assert {:ok, %{name: "Renamed"}} = changeset |> Safe.scoped(fresh) |> Safe.update()
    end

    test "account slug changes", %{account: account, fresh: fresh, stale: stale} do
      slug = "slug_#{System.unique_integer([:positive])}"
      changeset = Ecto.Changeset.change(account, slug: slug)

      assert {:error, :reauthentication_required} =
               changeset |> Safe.scoped(stale) |> Safe.update()

      assert {:ok, %{slug: ^slug}} = changeset |> Safe.scoped(fresh) |> Safe.update()
    end

    test "account DNS config changes", %{account: account, fresh: fresh, stale: stale} do
      changeset =
        account
        |> Ecto.Changeset.change()
        |> Ecto.Changeset.put_embed(:config, %{
          search_domain: "corp.example.com"
        })

      assert {:error, :reauthentication_required} =
               changeset |> Safe.scoped(stale) |> Safe.update()

      assert {:ok, %{config: %{search_domain: "corp.example.com"}}} =
               changeset |> Safe.scoped(fresh) |> Safe.update()
    end

    test "other account changes do not", %{account: account, stale: stale} do
      changeset = Ecto.Changeset.change(account, name: "Renamed Account")

      assert {:ok, %{name: "Renamed Account"}} =
               changeset |> Safe.scoped(stale) |> Safe.update()
    end

    test "adding an actor to a group", %{account: account, fresh: fresh, stale: stale} do
      group = Portal.GroupFixtures.group_fixture(account: account)
      actor = Portal.ActorFixtures.actor_fixture(account: account)

      changeset =
        %Portal.Membership{account_id: account.id}
        |> Ecto.Changeset.change(group_id: group.id, actor_id: actor.id)

      assert {:error, :reauthentication_required} =
               changeset |> Safe.scoped(stale) |> Safe.insert()

      assert {:error, :reauthentication_required} =
               Safe.scoped(stale)
               |> Safe.insert_all(Portal.Membership, [
                 %{account_id: account.id, group_id: group.id, actor_id: actor.id}
               ])

      assert Repo.all(Portal.Membership) == []
      assert {:ok, membership} = changeset |> Safe.scoped(fresh) |> Safe.insert()

      assert {:ok, _membership} = membership |> Safe.scoped(stale) |> Safe.delete()
    end

    test "memberships nested in another write", %{account: account, stale: stale} do
      actor = Portal.ActorFixtures.actor_fixture(account: account)

      changeset =
        %Portal.Group{account_id: account.id}
        |> Ecto.Changeset.change(name: "Engineering", type: :static)
        |> Ecto.Changeset.put_assoc(:memberships, [
          %Portal.Membership{account_id: account.id, actor_id: actor.id}
        ])

      assert {:error, :reauthentication_required} =
               changeset |> Safe.scoped(stale) |> Safe.insert()

      assert Repo.all(Portal.Group) |> Enum.filter(&(&1.name == "Engineering")) == []
    end

    test "policy creates and updates, but not deletes", %{
      account: account,
      fresh: fresh,
      stale: stale
    } do
      policy = Portal.PolicyFixtures.policy_fixture(account: account)
      changeset = Ecto.Changeset.change(policy, description: "Updated")

      assert {:error, :reauthentication_required} =
               changeset |> Safe.scoped(stale) |> Safe.update()

      assert {:error, :reauthentication_required} =
               from(p in Portal.Policy, where: p.id == ^policy.id)
               |> Safe.scoped(stale)
               |> Safe.update_all(set: [description: "Bulk"])

      assert {:error, :reauthentication_required} =
               %Portal.Policy{account_id: account.id}
               |> Ecto.Changeset.change(
                 group_id: policy.group_id,
                 resource_id: policy.resource_id
               )
               |> Safe.scoped(stale)
               |> Safe.insert()

      assert {:ok, %{description: "Updated"}} = changeset |> Safe.scoped(fresh) |> Safe.update()
      assert {:ok, _policy} = policy |> Safe.scoped(stale) |> Safe.delete()
    end

    test "API token creates, but not deletes", %{account: account, stale: stale} do
      api_client = Portal.ActorFixtures.api_client_fixture(account: account)
      token = Portal.TokenFixtures.api_token_fixture(account: account, actor: api_client)

      assert {:error, :reauthentication_required} =
               %Portal.APIToken{account_id: account.id, actor_id: api_client.id}
               |> Ecto.Changeset.change(name: "New")
               |> Safe.scoped(stale)
               |> Safe.insert()

      assert {:ok, _token} = token |> Safe.scoped(stale) |> Safe.delete()
    end

    test "device token creates", %{account: account, stale: stale} do
      assert {:error, :reauthentication_required} =
               %Portal.DeviceToken{account_id: account.id}
               |> Ecto.Changeset.change()
               |> Safe.scoped(stale)
               |> Safe.insert()
    end

    test "API token scope changes", %{account: account, stale: stale} do
      api_client = Portal.ActorFixtures.api_client_fixture(account: account)
      token = Portal.TokenFixtures.api_token_fixture(account: account, actor: api_client)

      assert {:error, :reauthentication_required} =
               from(t in Portal.APIToken, where: t.id == ^token.id)
               |> Safe.scoped(stale)
               |> Safe.update_all(set: [scopes: ["resources:read"]])

      assert {:error, :reauthentication_required} =
               token
               |> Ecto.Changeset.change(scopes: ["resources:read"])
               |> Safe.scoped(stale)
               |> Safe.update()
    end

    test "scheduling account deletion, but not cancelling it", %{
      account: account,
      fresh: fresh,
      stale: stale
    } do
      query = from(a in Account, where: a.id == ^account.id)
      deletion_at = DateTime.add(DateTime.utc_now(), 7, :day)

      assert {:error, :reauthentication_required} =
               query
               |> Safe.scoped(stale)
               |> Safe.update_all(set: [is_disabled: true, scheduled_deletion_at: deletion_at])

      assert {:error, :reauthentication_required} =
               account
               |> Ecto.Changeset.change(scheduled_deletion_at: deletion_at)
               |> Safe.scoped(stale)
               |> Safe.update()

      refute Repo.get!(Account, account.id).scheduled_deletion_at

      assert {1, nil} =
               query
               |> Safe.scoped(fresh)
               |> Safe.update_all(set: [is_disabled: true, scheduled_deletion_at: deletion_at])

      assert {1, nil} =
               query
               |> Safe.scoped(stale)
               |> Safe.update_all(set: [is_disabled: false, scheduled_deletion_at: nil])
    end

    test "deleting the account", %{account: account, stale: stale} do
      assert {:error, :reauthentication_required} =
               from(a in Account, where: a.id == ^account.id)
               |> Safe.scoped(stale)
               |> Safe.delete_all()

      assert Repo.get(Account, account.id)
    end

    test "creating an admin", %{account: account, fresh: fresh, stale: stale} do
      admin =
        %Portal.Actor{account_id: account.id}
        |> Ecto.Changeset.change(
          name: "Ada",
          email: "ada-#{System.unique_integer([:positive])}@example.com",
          type: :account_admin_user
        )

      assert {:error, :reauthentication_required} = admin |> Safe.scoped(stale) |> Safe.insert()

      assert {:error, :reauthentication_required} =
               Safe.scoped(stale)
               |> Safe.insert_all(Portal.Actor, [
                 %{
                   id: Ecto.UUID.generate(),
                   name: "Ada",
                   type: :account_admin_user,
                   inserted_at: DateTime.utc_now(),
                   updated_at: DateTime.utc_now()
                 }
               ])

      assert {:ok, %{type: :account_admin_user}} = admin |> Safe.scoped(fresh) |> Safe.insert()

      user =
        %Portal.Actor{account_id: account.id}
        |> Ecto.Changeset.change(
          name: "Grace",
          email: "grace-#{System.unique_integer([:positive])}@example.com",
          type: :account_user
        )

      assert {:ok, %{type: :account_user}} = user |> Safe.scoped(stale) |> Safe.insert()
    end

    test "making an actor an admin", %{account: account, stale: stale} do
      user = Portal.ActorFixtures.actor_fixture(account: account, type: :account_user)
      admin = Portal.ActorFixtures.admin_actor_fixture(account: account)

      assert {:error, :reauthentication_required} =
               user
               |> Ecto.Changeset.change(type: :account_admin_user)
               |> Safe.scoped(stale)
               |> Safe.update()

      assert {:error, :reauthentication_required} =
               from(a in Portal.Actor, where: a.id == ^user.id)
               |> Safe.scoped(stale)
               |> Safe.update_all(set: [type: :account_admin_user])

      assert {:ok, %{name: "Renamed Admin"}} =
               admin
               |> Ecto.Changeset.change(name: "Renamed Admin")
               |> Safe.scoped(stale)
               |> Safe.update()

      assert {:ok, %{type: :account_user}} =
               admin
               |> Ecto.Changeset.change(type: :account_user)
               |> Safe.scoped(stale)
               |> Safe.update()
    end

    test "changing an actor's email", %{account: account, fresh: fresh, stale: stale} do
      for type <- [:account_user, :account_admin_user] do
        actor = Portal.ActorFixtures.actor_fixture(account: account, type: type)
        email = "new-#{System.unique_integer([:positive])}@example.com"
        changeset = Ecto.Changeset.change(actor, email: email)

        assert {:error, :reauthentication_required} =
                 changeset |> Safe.scoped(stale) |> Safe.update()

        assert {:error, :reauthentication_required} =
                 from(a in Portal.Actor, where: a.id == ^actor.id)
                 |> Safe.scoped(stale)
                 |> Safe.update_all(set: [email: email])

        assert {:ok, %{email: ^email}} = changeset |> Safe.scoped(fresh) |> Safe.update()
      end
    end

    test "turning on Email OTP sign-in for an actor", %{
      account: account,
      fresh: fresh,
      stale: stale
    } do
      for type <- [:account_user, :account_admin_user] do
        actor =
          Portal.ActorFixtures.actor_fixture(
            account: account,
            type: type,
            allow_email_otp_sign_in: false
          )

        changeset = Ecto.Changeset.change(actor, allow_email_otp_sign_in: true)

        assert {:error, :reauthentication_required} =
                 changeset |> Safe.scoped(stale) |> Safe.update()

        assert {:error, :reauthentication_required} =
                 from(a in Portal.Actor, where: a.id == ^actor.id)
                 |> Safe.scoped(stale)
                 |> Safe.update_all(set: [allow_email_otp_sign_in: true])

        assert {:ok, actor} = changeset |> Safe.scoped(fresh) |> Safe.update()

        assert {:ok, %{allow_email_otp_sign_in: false}} =
                 actor
                 |> Ecto.Changeset.change(allow_email_otp_sign_in: false)
                 |> Safe.scoped(stale)
                 |> Safe.update()
      end
    end

    test "unprotected writes go through", %{account: account, stale: stale} do
      site = Portal.SiteFixtures.site_fixture(account: account)

      assert {:ok, %{name: "Renamed"}} =
               site
               |> Ecto.Changeset.change(name: "Renamed")
               |> Safe.scoped(stale)
               |> Safe.update()
    end

    test "credentials other than portal sessions are not checked", %{account: account} do
      subject = admin_subject_fixture(account: account, type: :client)
      anchor = Portal.TrustAnchorFixtures.trust_anchor_fixture(account: account)

      assert {:ok, %{name: "Renamed"}} =
               anchor
               |> Ecto.Changeset.change(name: "Renamed")
               |> Safe.scoped(subject)
               |> Safe.update()
    end
  end

  describe "notifications for sensitive changes" do
    setup do
      account = account_fixture()
      %{account: account, subject: admin_subject_fixture(account: account)}
    end

    test "a sensitive change in the portal queues a notification", %{
      account: account,
      subject: subject
    } do
      anchor = Portal.TrustAnchorFixtures.trust_anchor_fixture(account: account)

      assert {:ok, _anchor} =
               anchor
               |> Ecto.Changeset.change(name: "Renamed")
               |> Safe.scoped(subject)
               |> Safe.update()

      assert {:ok, _anchor} = anchor |> Safe.scoped(subject) |> Safe.delete()

      assert notifications(account) == [
               {"trust_anchors", "updated", 1},
               {"trust_anchors", "deleted", 1}
             ]
    end

    test "account slug and DNS changes queue their own notifications", %{
      account: account,
      subject: subject
    } do
      assert {:ok, _account} =
               account
               |> Ecto.Changeset.change(slug: "slug_#{System.unique_integer([:positive])}")
               |> Ecto.Changeset.put_embed(:config, %{search_domain: "corp.example.com"})
               |> Safe.scoped(subject)
               |> Safe.update()

      assert Enum.sort(notifications(account)) == [
               {"account_slug", "updated", 1},
               {"dns_settings", "updated", 1}
             ]
    end

    test "bulk writes count the rows they change", %{account: account, subject: subject} do
      Portal.PolicyFixtures.policy_fixture(account: account)
      Portal.PolicyFixtures.policy_fixture(account: account)

      assert {2, nil} =
               Portal.Policy
               |> Safe.scoped(subject)
               |> Safe.update_all(set: [description: "Bulk"])

      assert {0, nil} =
               from(p in Portal.Policy, where: p.description == "nothing")
               |> Safe.scoped(subject)
               |> Safe.update_all(set: [description: "Bulk"])

      assert notifications(account) == [{"policies", "updated", 2}]
    end

    test "new admins, and users made admins", %{account: account, subject: subject} do
      user = Portal.ActorFixtures.actor_fixture(account: account, type: :account_user)

      assert {3, nil} =
               Safe.scoped(subject)
               |> Safe.insert_all(Portal.Actor, [
                 actor_entry(account, :account_admin_user),
                 actor_entry(account, :account_admin_user),
                 actor_entry(account, :account_user)
               ])

      assert {:ok, _user} =
               user
               |> Ecto.Changeset.change(type: :account_admin_user)
               |> Safe.scoped(subject)
               |> Safe.update()

      assert notifications(account) == [{"admins", "created", 2}, {"admins", "updated", 1}]
    end

    test "sign-in changes notify only for admins", %{account: account, subject: subject} do
      for type <- [:account_user, :account_admin_user] do
        actor =
          Portal.ActorFixtures.actor_fixture(
            account: account,
            type: type,
            allow_email_otp_sign_in: false
          )

        assert {:ok, actor} =
                 actor
                 |> Ecto.Changeset.change(
                   email: "new-#{System.unique_integer([:positive])}@example.com"
                 )
                 |> Safe.scoped(subject)
                 |> Safe.update()

        assert {:ok, _actor} =
                 actor
                 |> Ecto.Changeset.change(allow_email_otp_sign_in: true)
                 |> Safe.scoped(subject)
                 |> Safe.update()
      end

      assert notifications(account) == [
               {"admin_sign_in", "updated", 1},
               {"admin_sign_in", "updated", 1}
             ]
    end

    test "Gateway and service account tokens are told apart", %{
      account: account,
      subject: subject
    } do
      site = Portal.SiteFixtures.site_fixture(account: account)
      service_account = Portal.ActorFixtures.service_account_fixture(account: account)

      assert {:ok, _token} = Portal.Authentication.create_gateway_token(site, subject)

      assert {:ok, _token} =
               Portal.Authentication.create_non_interactive_client_token(
                 service_account,
                 %{expires_at: DateTime.add(DateTime.utc_now(), 1, :day)},
                 subject
               )

      assert notifications(account) == [
               {"gateway_tokens", "created", 1},
               {"service_account_tokens", "created", 1}
             ]
    end

    test "a change rolled back with its transaction is not notified", %{
      account: account,
      subject: subject
    } do
      anchor = Portal.TrustAnchorFixtures.trust_anchor_fixture(account: account)

      assert {:error, :rolled_back} =
               Safe.transact(fn ->
                 {:ok, _anchor} =
                   anchor
                   |> Ecto.Changeset.change(name: "Renamed")
                   |> Safe.scoped(subject)
                   |> Safe.update()

                 {:error, :rolled_back}
               end)

      assert notifications(account) == []
    end

    test "group memberships are not notified", %{account: account, subject: subject} do
      group = Portal.GroupFixtures.group_fixture(account: account)
      actor = Portal.ActorFixtures.actor_fixture(account: account)

      assert {:ok, _membership} =
               %Portal.Membership{account_id: account.id}
               |> Ecto.Changeset.change(group_id: group.id, actor_id: actor.id)
               |> Safe.scoped(subject)
               |> Safe.insert()

      assert notifications(account) == []
    end

    test "failed and routine writes are not notified", %{account: account, subject: subject} do
      anchor = Portal.TrustAnchorFixtures.trust_anchor_fixture(account: account)
      site = Portal.SiteFixtures.site_fixture(account: account)

      assert {:error, %Ecto.Changeset{}} =
               anchor
               |> Ecto.Changeset.change(name: "")
               |> Ecto.Changeset.validate_required(:name)
               |> Safe.scoped(subject)
               |> Safe.update()

      assert {:ok, _site} =
               site
               |> Ecto.Changeset.change(name: "Renamed")
               |> Safe.scoped(subject)
               |> Safe.update()

      assert notifications(account) == []
    end

    test "changes made with other credentials are not notified", %{account: account} do
      subject = admin_subject_fixture(account: account, type: :client)
      anchor = Portal.TrustAnchorFixtures.trust_anchor_fixture(account: account)

      assert {:ok, _anchor} =
               anchor
               |> Ecto.Changeset.change(name: "Renamed")
               |> Safe.scoped(subject)
               |> Safe.update()

      assert notifications(account) == []
    end
  end

  defp notifications(account) do
    [worker: Portal.Workers.SensitiveChangeNotification, args: %{account_id: account.id}]
    |> all_enqueued()
    |> Enum.sort_by(& &1.id)
    |> Enum.map(&{&1.args["notification"], &1.args["action"], &1.args["count"]})
  end

  defp actor_entry(account, type) do
    now = DateTime.utc_now()

    %{
      id: Ecto.UUID.generate(),
      account_id: account.id,
      name: "Ada",
      email: "ada-#{System.unique_integer([:positive])}@example.com",
      type: type,
      inserted_at: now,
      updated_at: now
    }
  end
end
