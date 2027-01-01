defmodule PortalWeb.ReauthenticationTest do
  use PortalWeb.ConnCase, async: true

  import Portal.AccountFixtures
  import Portal.ActorFixtures
  import Ecto.Query, only: [from: 2]

  alias PortalWeb.Reauthentication

  setup %{conn: conn} do
    account = account_fixture()
    actor = admin_actor_fixture(account: account)
    provider = Portal.AuthProviderFixtures.email_otp_provider_fixture(account: account)
    fresh_conn = authorize_conn_with_provider(conn, actor, provider)
    stale_conn = conn |> authorize_conn_with_provider(actor, provider) |> backdate_sign_in()

    %{account: account, actor: actor, fresh_conn: fresh_conn, conn: stale_conn}
  end

  defp assert_sign_in_again(result, account, return_to) do
    assert {:error, {:redirect, %{to: to}}} = result
    assert to == Reauthentication.sign_in_path(account, return_to)
  end

  describe "forms for sensitive changes" do
    setup %{account: account} do
      anchor = Portal.TrustAnchorFixtures.trust_anchor_fixture(account: account)
      policy = Portal.PolicyFixtures.policy_fixture(account: account)
      %{anchor: anchor, policy: policy}
    end

    test "ask a session that signed in over an hour ago to sign in again", %{
      conn: conn,
      account: account,
      anchor: anchor,
      policy: policy
    } do
      for path <- [
            ~p"/#{account}/settings/trust_anchors/new",
            ~p"/#{account}/settings/trust_anchors/#{anchor}/edit",
            ~p"/#{account}/settings/authentication/new",
            ~p"/#{account}/settings/authentication/oidc/new",
            ~p"/#{account}/settings/directory_sync/new",
            ~p"/#{account}/settings/directory_sync/google/new",
            ~p"/#{account}/settings/dns/edit",
            ~p"/#{account}/settings/api_clients/new",
            ~p"/#{account}/policies/new",
            ~p"/#{account}/policies/#{policy}/edit"
          ] do
        conn |> live(path) |> assert_sign_in_again(account, path)
      end
    end

    test "open for a session that signed in within the hour", %{
      fresh_conn: conn,
      account: account
    } do
      for path <- [
            ~p"/#{account}/settings/trust_anchors/new",
            ~p"/#{account}/settings/dns/edit",
            ~p"/#{account}/policies/new"
          ] do
        assert {:ok, lv, _html} = live(conn, path)
        render_async(lv)
      end
    end

    test "keep the query string when coming back", %{conn: conn, account: account} do
      path = ~p"/#{account}/policies/new?#{%{"resource_id" => Ecto.UUID.generate()}}"
      conn |> live(path) |> assert_sign_in_again(account, path)
    end
  end

  describe "events for sensitive changes" do
    test "ask a session that signed in over an hour ago to sign in again", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      for {path, event} <- [
            {~p"/#{account}/settings/trust_anchors", "create_trust_anchor"},
            {~p"/#{account}/settings/trust_anchors", "delete_trust_anchor"},
            {~p"/#{account}/settings/authentication", "submit_provider"},
            {~p"/#{account}/settings/authentication", "delete_provider"},
            {~p"/#{account}/settings/authentication", "toggle_provider"},
            {~p"/#{account}/settings/directory_sync", "submit_directory"},
            {~p"/#{account}/settings/directory_sync", "delete_directory"},
            {~p"/#{account}/settings/directory_sync", "toggle_directory"},
            {~p"/#{account}/settings/dns", "submit"},
            {~p"/#{account}/settings/account", "confirm_delete_account"},
            {~p"/#{account}/settings/account", "delete_account"},
            {~p"/#{account}/settings/account", "open_region_transfer"},
            {~p"/#{account}/settings/account", "request_region_transfer"},
            {~p"/#{account}/settings/api_clients", "create_token"},
            {~p"/#{account}/actors/#{actor}", "add_pending_group"},
            {~p"/#{account}/actors/#{actor}", "create_token"},
            {~p"/#{account}/service_accounts", "create_token"},
            {~p"/#{account}/groups", "add_member"},
            {~p"/#{account}/groups", "submit_grant_resource"},
            {~p"/#{account}/groups", "enable_resource_access"},
            {~p"/#{account}/policies", "submit_policy_form"},
            {~p"/#{account}/policies", "enable_policy"},
            {~p"/#{account}/resources", "open_grant_form"},
            {~p"/#{account}/resources", "submit_grant"},
            {~p"/#{account}/resources", "enable_policy"},
            {~p"/#{account}/sites", "deploy_gateway"},
            {~p"/#{account}/sites", "confirm_rotate_gateway_token"},
            {~p"/#{account}/devices", "confirm_rotate_gateway_token"}
          ] do
        {:ok, lv, _html} = live(conn, path)
        lv |> render_hook(event, %{}) |> assert_sign_in_again(account, path)
      end
    end

    test "leave the record alone", %{conn: conn, account: account} do
      anchor = Portal.TrustAnchorFixtures.trust_anchor_fixture(account: account)
      {:ok, lv, _html} = live(conn, ~p"/#{account}/settings/trust_anchors")

      assert {:error, {:redirect, _}} =
               render_hook(lv, "delete_trust_anchor", %{"id" => anchor.id})

      assert Portal.Repo.get_by(Portal.TrustAnchor, account_id: account.id, id: anchor.id)
    end

    test "account slug changes", %{conn: conn, account: account} do
      path = ~p"/#{account}/settings/account"
      {:ok, lv, _html} = live(conn, path)

      lv
      |> render_hook("submit_account", %{"account" => %{"slug" => "renamed_#{account.slug}"}})
      |> assert_sign_in_again(account, path)

      assert Portal.Repo.get_by!(Portal.Account, id: account.id).slug == account.slug
    end

    test "other account changes go through", %{conn: conn, account: account} do
      {:ok, lv, _html} = live(conn, ~p"/#{account}/settings/account")

      assert is_binary(
               render_hook(lv, "submit_account", %{"account" => %{"name" => "Renamed Inc"}})
             )

      assert Portal.Repo.get_by!(Portal.Account, id: account.id).name == "Renamed Inc"
    end
  end

  describe "admins" do
    test "creating one asks for a recent sign-in", %{conn: conn, account: account} do
      path = ~p"/#{account}/actors/new"
      {:ok, lv, _html} = live(conn, path)
      email = "ada-#{System.unique_integer([:positive])}@example.com"

      lv
      |> render_hook("create_user", %{
        "actor" => %{"name" => "Ada", "email" => email, "type" => "account_admin_user"}
      })
      |> assert_sign_in_again(account, path)

      refute Portal.Repo.get_by(Portal.Actor, account_id: account.id, email: email)
    end

    test "creating a regular user does not", %{conn: conn, account: account} do
      {:ok, lv, _html} = live(conn, ~p"/#{account}/actors/new")
      email = "grace-#{System.unique_integer([:positive])}@example.com"

      render_hook(lv, "create_user", %{
        "actor" => %{"name" => "Grace", "email" => email, "type" => "account_user"}
      })

      assert Portal.Repo.get_by(Portal.Actor, account_id: account.id, email: email)
    end

    test "promoting a user asks for a recent sign-in", %{conn: conn, account: account} do
      user = actor_fixture(account: account, type: :account_user)
      path = ~p"/#{account}/actors/#{user}/edit"
      {:ok, lv, _html} = live(conn, path)

      lv
      |> render_hook("save", %{"actor" => %{"type" => "account_admin_user"}})
      |> assert_sign_in_again(account, path)

      assert Portal.Repo.get_by!(Portal.Actor, account_id: account.id, id: user.id).type ==
               :account_user
    end
  end

  describe "actor sign-in settings" do
    test "changing the email asks for a recent sign-in", %{conn: conn, account: account} do
      for type <- [:account_user, :account_admin_user] do
        actor = actor_fixture(account: account, type: type)
        path = ~p"/#{account}/actors/#{actor}/edit"
        {:ok, lv, _html} = live(conn, path)

        lv
        |> render_hook("save", %{"actor" => %{"email" => "new-#{actor.email}"}})
        |> assert_sign_in_again(account, path)

        assert Portal.Repo.get_by!(Portal.Actor, account_id: account.id, id: actor.id).email ==
                 actor.email
      end
    end

    test "confirming an email change after the sign-in gets old asks for a recent sign-in", %{
      fresh_conn: conn,
      account: account
    } do
      user = actor_fixture(account: account, type: :account_user)
      path = ~p"/#{account}/actors/#{user}/edit"
      {:ok, lv, _html} = live(conn, path)
      render_hook(lv, "save", %{"actor" => %{"email" => "new-#{user.email}"}})

      :sys.replace_state(lv.pid, fn state ->
        update_in(
          state.socket.assigns.subject.credential.authenticated_at,
          &DateTime.add(&1, -2, :hour)
        )
      end)

      lv |> render_click("confirm_email_change") |> assert_sign_in_again(account, path)

      assert Portal.Repo.get_by!(Portal.Actor, account_id: account.id, id: user.id).email ==
               user.email
    end

    test "turning on Email OTP sign-in asks for a recent sign-in", %{
      conn: conn,
      account: account
    } do
      user =
        actor_fixture(account: account, type: :account_user, allow_email_otp_sign_in: false)

      path = ~p"/#{account}/actors/#{user}/edit"
      {:ok, lv, _html} = live(conn, path)

      lv
      |> render_hook("save", %{"actor" => %{"allow_email_otp_sign_in" => "true"}})
      |> assert_sign_in_again(account, path)

      refute Portal.Repo.get_by!(Portal.Actor, account_id: account.id, id: user.id).allow_email_otp_sign_in
    end

    test "renaming the actor does not", %{conn: conn, account: account} do
      user = actor_fixture(account: account, type: :account_user)
      {:ok, lv, _html} = live(conn, ~p"/#{account}/actors/#{user}/edit")

      render_hook(lv, "save", %{"actor" => %{"name" => "Renamed", "email" => user.email}})

      assert Portal.Repo.get_by!(Portal.Actor, account_id: account.id, id: user.id).name ==
               "Renamed"
    end
  end

  describe "API token scopes" do
    setup %{account: account} do
      api_client = api_client_fixture(account: account)
      token = Portal.TokenFixtures.api_token_fixture(account: account, actor: api_client)
      scopes = Portal.Scope.expand(["resources:read"])

      Portal.Repo.update_all(
        from(t in Portal.APIToken, where: t.id == ^token.id),
        set: [scopes: scopes]
      )

      %{api_client: api_client, token: token}
    end

    test "changing them asks for a recent sign-in", %{
      conn: conn,
      account: account,
      api_client: api_client,
      token: token
    } do
      path = ~p"/#{account}/settings/api_clients/#{api_client}/edit"
      {:ok, lv, _html} = live(conn, path)

      lv
      |> render_hook("update_actor", %{
        "actor" => %{"name" => api_client.name},
        "api_token" => %{"scopes" => ["resources:write"]}
      })
      |> assert_sign_in_again(account, path)

      assert Portal.Repo.get_by!(Portal.APIToken, account_id: account.id, id: token.id).scopes ==
               Portal.Scope.expand(["resources:read"])
    end

    test "renaming the API client does not", %{
      conn: conn,
      account: account,
      api_client: api_client
    } do
      {:ok, lv, _html} = live(conn, ~p"/#{account}/settings/api_clients/#{api_client}/edit")

      render_hook(lv, "update_actor", %{
        "actor" => %{"name" => "Renamed Client"},
        "api_token" => %{"scopes" => ["resources:read"]}
      })

      assert Portal.Repo.get_by!(Portal.Actor, account_id: account.id, id: api_client.id).name ==
               "Renamed Client"
    end
  end
end
