defmodule PortalWeb.ActorsTest do
  use PortalWeb.ConnCase, async: true

  import Phoenix.LiveViewTest, except: [live: 2]

  # The table loads in an async task, so wait for it before returning.
  defp live(conn, path) do
    case Phoenix.LiveViewTest.live(conn, path) do
      {:ok, lv, _html} -> {:ok, lv, render_async(lv)}
      other -> other
    end
  end

  alias Portal.Actor
  alias Portal.Changes.Change

  import Portal.AccountFixtures
  import Portal.ActorFixtures
  import Portal.AuthProviderFixtures
  import Portal.ClientSessionFixtures
  import Portal.DeviceFixtures
  import Portal.GroupFixtures
  import Portal.IdentityFixtures
  import Portal.MembershipFixtures
  import Portal.PortalSessionFixtures
  import Portal.TokenFixtures

  setup do
    account = account_fixture()
    actor = admin_actor_fixture(account: account)
    %{account: account, actor: actor}
  end

  describe "unauthorized" do
    test "redirects to sign-in when not authenticated", %{conn: conn, account: account} do
      path = ~p"/#{account}/actors"

      assert live(conn, path) ==
               {:error,
                {:redirect,
                 %{
                   to: ~p"/#{account}/sign_in?#{%{redirect_to: path}}",
                   flash: %{"error" => "You must sign in to access that page."}
                 }}}
    end
  end

  describe "index (default action)" do
    test "loads the table only after the socket connects", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      conn = authorize_conn(conn, actor)

      static =
        conn |> get(~p"/#{account}/actors") |> html_response(200) |> Floki.parse_document!()

      assert [_] = Floki.find(static, "#actors-skeleton")
      assert Floki.find(static, "#actors-rows tr") == []

      {:ok, lv, _html} = live(conn, ~p"/#{account}/actors")
      assert has_element?(lv, "#actors-rows tr")
      refute has_element?(lv, "#actors-skeleton")
    end

    test "renders actor list page", %{conn: conn, account: account, actor: actor} do
      {:ok, _lv, html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors")

      assert html =~ "Actors"
      assert html =~ actor.name
    end

    test "loads the directory filter options only after the socket connects", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      directory =
        Portal.EntraDirectoryFixtures.entra_directory_fixture(
          account: account,
          name: "Acme Entra"
        )

      conn = authorize_conn(conn, actor)

      static =
        conn |> get(~p"/#{account}/actors") |> html_response(200) |> Floki.parse_document!()

      assert [_] = Floki.find(static, "select#actors-directory_id")

      assert Floki.find(static, "select#actors-directory_id option[value='#{directory.id}']") ==
               []

      {:ok, lv, _html} = live(conn, ~p"/#{account}/actors")

      assert has_element?(
               lv,
               "select#actors-directory_id option[value='#{directory.id}']",
               "Acme Entra"
             )
    end

    test "opens a filtered deep link with its chips, and removes one filter from its chip", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      directory =
        Portal.EntraDirectoryFixtures.entra_directory_fixture(
          account: account,
          name: "Acme Entra"
        )

      disabled = disabled_actor_fixture(account: account, name: "Dana Disabled")

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(
          ~p"/#{account}/actors?actors_filter[status]=disabled&actors_filter[directory_id]=#{directory.id}"
        )

      assert has_element?(lv, "#actors-filters-button", "· 2")
      assert has_element?(lv, "#actors-filter-chip-status", "Disabled")
      assert has_element?(lv, "#actors-filter-chip-directory_id", "Acme Entra")
      refute has_element?(lv, "#actors-filter-chip-directory_id", directory.id)
      refute has_element?(lv, "#actor-#{disabled.id}")

      lv
      |> element("#actors-filter-chip-directory_id button[aria-label='Remove Directory filter']")
      |> render_click()

      query = lv |> assert_patch() |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
      assert query == %{"actors_filter[status]" => "disabled"}

      render_async(lv)
      refute has_element?(lv, "#actors-filter-chip-directory_id")
      assert has_element?(lv, "#actors-filters-button", "· 1")
      assert has_element?(lv, "#actor-#{disabled.id}", "Dana Disabled")
    end

    test "filters actors by the directory of their identities", %{account: account, actor: actor} do
      subject = Portal.SubjectFixtures.subject_fixture(account: account, actor: actor)

      directory = Portal.EntraDirectoryFixtures.entra_directory_fixture(account: account)
      other_directory = Portal.EntraDirectoryFixtures.entra_directory_fixture(account: account)

      synced = actor_fixture(account: account)
      directory_identity_fixture(directory: directory, actor: synced)

      other_synced = actor_fixture(account: account)
      directory_identity_fixture(directory: other_directory, actor: other_synced)

      with_identity = actor_fixture(account: account)
      identity_fixture(account: account, actor: with_identity)

      directory_identity_fixture(
        directory: Portal.EntraDirectoryFixtures.entra_directory_fixture()
      )

      list = fn directory_id ->
        {:ok, actors, _metadata} =
          PortalWeb.Actors.Database.list_actors(subject, filter: [directory_id: directory_id])

        MapSet.new(actors, & &1.id)
      end

      assert list.(directory.id) == MapSet.new([synced.id])
      assert list.(other_directory.id) == MapSet.new([other_synced.id])

      firezone = list.("firezone")
      assert MapSet.subset?(MapSet.new([actor.id, with_identity.id]), firezone)
      refute MapSet.member?(firezone, synced.id)
      refute MapSet.member?(firezone, other_synced.id)
    end

    test "opens and closes new actor side panel", %{conn: conn, account: account, actor: actor} do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors")

      html = render_click(lv, "open_new_actor_panel")
      assert html =~ "Create User"

      html = render_click(lv, "close_panel")
      refute html =~ "Create User"
    end
  end

  describe ":new action" do
    test "New Actor button patches to /actors/new", %{conn: conn, account: account, actor: actor} do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors")

      render_click(lv, "open_new_actor_panel")
      assert_patch(lv, ~p"/#{account}/actors/new")
    end

    test "renders user creation form when navigating directly to /actors/new", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, _lv, html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/new")

      assert html =~ "Create User"
    end

    test "close panel patches back to /actors/new", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/new")

      render_click(lv, "close_panel")
      assert_patch(lv, ~p"/#{account}/actors")
    end
  end

  describe "create user panel" do
    test "creates user from side panel and assigns pending group memberships", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors")

      render_click(lv, "open_new_actor_panel")
      assert_patch(lv, ~p"/#{account}/actors/new")
      html = render_click(lv, "select_new_actor_type", %{"type" => "user"})

      assert html =~ "Create User"

      lv
      |> form("form[phx-submit='create_user']",
        actor: %{
          name: "John Smith",
          email: "john.smith@example.com",
          type: "account_user",
          allow_email_otp_sign_in: "true"
        }
      )
      |> render_submit()

      html = render(lv)
      assert html =~ "John Smith"
    end

    test "shows flash and does not create user when users limit reached", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      account = update_account(account, %{limits: %{users_count: 1}})

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/new")

      render_click(lv, "select_new_actor_type", %{"type" => "user"})

      html =
        lv
        |> form("form[phx-submit='create_user']",
          actor: %{
            name: "Over Limit User",
            email: "over.limit@example.com",
            type: "account_user",
            allow_email_otp_sign_in: "true"
          }
        )
        |> render_submit()

      assert html =~ "User limit reached for your account"
      refute Portal.Repo.get_by(Portal.Actor, name: "Over Limit User", account_id: account.id)
    end

    test "shows flash and does not create admin when admins limit reached", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      account = update_account(account, %{limits: %{account_admin_users_count: 1}})

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/new")

      render_click(lv, "select_new_actor_type", %{"type" => "user"})

      html =
        lv
        |> form("form[phx-submit='create_user']",
          actor: %{
            name: "Over Limit Admin",
            email: "over.limit.admin@example.com",
            type: "account_admin_user",
            allow_email_otp_sign_in: "true"
          }
        )
        |> render_submit()

      assert html =~ "Admin user limit reached for your account"
      refute Portal.Repo.get_by(Portal.Actor, name: "Over Limit Admin", account_id: account.id)
    end
  end

  describe "create service account panel" do
    test "creates service account from side panel and shows created token", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors")

      render_click(lv, "open_new_actor_panel")
      assert_patch(lv, ~p"/#{account}/actors/new")
      html = render_click(lv, "select_new_actor_type", %{"type" => "service_account"})

      assert html =~ "Create Service Account"

      expiration =
        Date.utc_today()
        |> Date.add(30)
        |> Date.to_iso8601()

      lv
      |> form("form[phx-submit='create_service_account']",
        actor: %{name: "CI Service Account"},
        token_expiration: expiration
      )
      |> render_submit()

      html = render(lv)
      assert html =~ "CI Service Account"
      assert html =~ "Token Created"
    end

    test "creates service account without token when expiration is blank", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors")

      render_click(lv, "open_new_actor_panel")
      render_click(lv, "select_new_actor_type", %{"type" => "service_account"})

      lv
      |> form("form[phx-submit='create_service_account']",
        actor: %{name: "Tokenless SA"},
        token_expiration: ""
      )
      |> render_submit()

      html = render(lv)
      assert html =~ "Tokenless SA"
      refute html =~ "Token Created"
    end

    test "re-renders form when service account name is invalid", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      invalid_name = String.duplicate("a", 256)
      expiration = Date.utc_today() |> Date.add(30) |> Date.to_iso8601()

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors")

      render_click(lv, "open_new_actor_panel")
      render_click(lv, "select_new_actor_type", %{"type" => "service_account"})

      html =
        lv
        |> form("form[phx-submit='create_service_account']",
          actor: %{name: invalid_name},
          token_expiration: expiration
        )
        |> render_submit()

      assert html =~ "Create Service Account"
      assert html =~ "create_service_account"
    end

    test "shows flash error when token expiration is unparsable", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors")

      render_click(lv, "open_new_actor_panel")
      render_click(lv, "select_new_actor_type", %{"type" => "service_account"})

      html =
        lv
        |> form("form[phx-submit='create_service_account']",
          actor: %{name: "Bad Date SA"},
          token_expiration: "not-a-date"
        )
        |> render_submit()

      assert html =~ "A temporary error occurred"
      assert html =~ "Please try again"
    end

    test "shows flash and does not create service account when limit reached", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      account = update_account(account, %{limits: %{service_accounts_count: 0}})

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/new")

      render_click(lv, "select_new_actor_type", %{"type" => "service_account"})

      html =
        lv
        |> form("form[phx-submit='create_service_account']",
          actor: %{name: "Over Limit SA"},
          token_expiration: ""
        )
        |> render_submit()

      assert html =~ "Service account limit reached for your account"
      refute Portal.Repo.get_by(Portal.Actor, name: "Over Limit SA", account_id: account.id)
    end
  end

  describe ":show action" do
    test "renders actor detail panel", %{conn: conn, account: account, actor: actor} do
      other_actor = actor_fixture(account: account)

      {:ok, _lv, html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}")

      assert html =~ other_actor.name
    end

    test "ignores a tab change queued while the actor panel is closing", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_fixture(account: account)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}")

      render_click(lv, "close_panel")
      assert_patch(lv, ~p"/#{account}/actors")

      render_click(lv, "change_tab", %{"tab" => "groups"})

      refute has_element?(lv, "#actor-panel > div")
    end

    test "shows identities tab content", %{conn: conn, account: account, actor: actor} do
      other_actor = actor_fixture(account: account)

      {:ok, _lv, html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}")

      assert html =~ "identities"
    end

    test "shows linked groups in groups tab", %{conn: conn, account: account, actor: actor} do
      other_actor = actor_fixture(account: account)
      group = group_fixture(account: account, name: "Operators")
      membership_fixture(actor: other_actor, group: group)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}")

      html = render_click(lv, "change_tab", %{"tab" => "groups"})
      assert_patch(lv, ~p"/#{account}/actors/#{other_actor}?tab=groups")

      assert html =~ group.name
      assert html =~ "Groups"
    end

    test "revokes identity from actor details", %{conn: conn, account: account, actor: actor} do
      other_actor = actor_fixture(account: account)
      identity = identity_fixture(account: account, actor: other_actor)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}")

      html = render_click(lv, "confirm_delete_identity", %{"id" => identity.id})
      assert html =~ "Delete this identity?"

      html = render_click(lv, "delete_identity", %{"id" => identity.id})
      refute html =~ identity.email
    end

    test "revokes portal session from portal sessions tab", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_fixture(account: account)
      auth_provider = userpass_provider_fixture(account: account).auth_provider

      session =
        portal_session_fixture(account: account, actor: other_actor, auth_provider: auth_provider)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}?tab=portal_sessions")

      html = render_click(lv, "confirm_delete_session", %{"id" => session.id})
      assert html =~ "Revoke this session?"

      render_click(lv, "delete_session", %{"id" => session.id})

      refute Portal.Repo.get_by(Portal.PortalSession, account_id: account.id, id: session.id)
    end

    test "does not revoke an identity of a different actor", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_fixture(account: account)
      identity = identity_fixture(account: account, actor: actor_fixture(account: account))

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}")

      html = render_click(lv, "delete_identity", %{"id" => identity.id})

      assert html =~ "Identity not found"
      assert Portal.Repo.get_by(Portal.ExternalIdentity, account_id: account.id, id: identity.id)
    end

    test "does not revoke a portal session of a different actor", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_fixture(account: account)
      auth_provider = userpass_provider_fixture(account: account).auth_provider

      session =
        portal_session_fixture(
          account: account,
          actor: actor_fixture(account: account),
          auth_provider: auth_provider
        )

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}?tab=portal_sessions")

      html = render_click(lv, "delete_session", %{"id" => session.id})

      assert html =~ "Session not found"
      assert Portal.Repo.get_by(Portal.PortalSession, account_id: account.id, id: session.id)
    end

    test "shows client session details in the client sessions tab", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_fixture(account: account)
      token = client_token_fixture(account: account, actor: other_actor)

      client_session_fixture(
        account: account,
        actor: other_actor,
        token: token,
        remote_ip: {198, 51, 100, 23},
        remote_ip_location_city: "San Francisco",
        remote_ip_location_region: "US",
        user_agent: "iOS/17.0 apple-client/1.4.0",
        version: "1.4.0"
      )

      {:ok, _lv, html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}?tab=client_sessions")

      assert html =~ "IP Address"
      assert html =~ "198.51.100.23"
      assert html =~ "User Agent"
      assert html =~ "iOS/17.0 apple-client/1.4.0"
      assert html =~ "Client Version"
      assert html =~ "1.4.0"
      assert html =~ "San Francisco, US"
      assert html =~ token.id
    end

    test "marks a client token online when its device joins the account presence", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_fixture(account: account)
      token = client_token_fixture(account: account, actor: other_actor)
      client = client_fixture(account: account, actor: other_actor)

      {:ok, lv, html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}?tab=client_sessions")

      assert html =~ "Offline"
      refute html =~ "Online"

      :ok = Portal.Presence.Devices.connect(client, token.id)

      send(lv.pid, %Phoenix.Socket.Broadcast{
        topic: "presences:account_devices:#{account.id}",
        event: "presence_diff",
        payload: %{
          joins: %{client.id => %{metas: [%{actor_id: other_actor.id, token_id: token.id}]}},
          leaves: %{}
        }
      })

      assert render(lv) =~ "Online"
    end

    test "shows portal session details in the portal sessions tab", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_fixture(account: account)
      auth_provider = userpass_provider_fixture(account: account).auth_provider

      session =
        portal_session_fixture(
          account: account,
          actor: other_actor,
          auth_provider: auth_provider,
          remote_ip: %Postgrex.INET{address: {203, 0, 113, 5}},
          remote_ip_location_city: "Berlin",
          remote_ip_location_region: "DE",
          user_agent: "Mozilla/5.0 (Macintosh)"
        )

      {:ok, _lv, html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}?tab=portal_sessions")

      assert html =~ "IP Address"
      assert html =~ "203.0.113.5"
      assert html =~ "User Agent"
      assert html =~ "Mozilla/5.0 (Macintosh)"
      assert html =~ "Berlin, DE"
      assert html =~ "Session ID"
      assert html =~ session.id
    end

    test "opens and cancels actor edit form", %{conn: conn, account: account, actor: actor} do
      other_actor = actor_fixture(account: account)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}")

      html = render_click(lv, "open_actor_edit_form")
      assert_patch(lv, ~p"/#{account}/actors/#{other_actor}/edit")
      assert html =~ "Save Changes"

      html = render_click(lv, "cancel_actor_edit_form")
      assert_patch(lv, ~p"/#{account}/actors/#{other_actor}")
      refute html =~ "Save Changes"
    end

    test "disables and re-enables actor", %{conn: conn, account: account, actor: actor} do
      other_actor = actor_fixture(account: account)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}")

      html = render_click(lv, "confirm_disable_actor")
      assert html =~ "Disable this actor?"
      assert html =~ "Disabling this actor will immediately disconnect all its Clients."
      assert html =~ "Its sessions and tokens are paused, not revoked."

      html = render_click(lv, "cancel_disable_actor")
      refute html =~ "Disable this actor?"

      render_click(lv, "confirm_disable_actor")
      html = render_click(lv, "disable", %{"id" => other_actor.id})
      assert html =~ "Enable"
      refute html =~ "Disable this actor?"

      # The next reload would kill this one mid-query, which breaks the test's sandbox connection
      render_async(lv)

      html = render_click(lv, "enable", %{"id" => other_actor.id})
      refute html =~ "Enable"
      assert html =~ "Disable"
    end

    test "explains that a directory disabled the actor and hands the decision to the admin on enable",
         %{conn: conn, account: account, actor: actor} do
      directory =
        Portal.EntraDirectoryFixtures.entra_directory_fixture(
          account: account,
          name: "Acme Entra"
        )

      identity = directory_identity_fixture(directory: directory, idp_id: "user-1")
      other_actor = mark_created_by_directory(identity.actor_id, directory)

      other_actor
      |> Ecto.Changeset.change(is_disabled: true, disabled_by_directory_id: directory.id)
      |> Portal.Repo.update!()

      {:ok, lv, html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}")

      assert html =~ "Disabled by directory sync"
      assert lv |> element("[data-testid=disabled-by-directory]") |> render() =~ "Acme Entra"

      assert lv |> element("[data-testid=directory-disabled-notice]") |> render() =~
               "Acme Entra disabled this actor"

      render_click(lv, "enable", %{"id" => other_actor.id})
      html = render_async(lv)

      refute html =~ "directory-disabled-notice"
      refute html =~ "Disabled by directory sync"
      assert Portal.Repo.get_by!(Actor, id: other_actor.id).disabled_by_directory_id == nil
    end

    test "shows no directory notice on an actor an admin disabled",
         %{conn: conn, account: account, actor: actor} do
      other_actor = disabled_actor_fixture(account: account)

      {:ok, _lv, html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}")

      assert html =~ "Enable"
      refute html =~ "directory-disabled-notice"
      refute html =~ "disabled-by-directory"
      refute html =~ "Disabled by directory sync"
    end

    test "does not re-enable actor when users limit is reached", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      account = update_account(account, %{limits: %{users_count: 1}})
      other_actor = disabled_actor_fixture(account: account, type: :account_user)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}")

      html = render_click(lv, "enable", %{"id" => other_actor.id})

      assert html =~ "User limit reached for your account"
      assert Portal.Repo.get_by!(Portal.Actor, id: other_actor.id).is_disabled
    end

    test "does not re-enable admin when admins limit is reached", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      account = update_account(account, %{limits: %{account_admin_users_count: 1}})
      other_actor = disabled_actor_fixture(account: account, type: :account_admin_user)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}")

      html = render_click(lv, "enable", %{"id" => other_actor.id})

      assert html =~ "Admin user limit reached for your account"
      assert Portal.Repo.get_by!(Portal.Actor, id: other_actor.id).is_disabled
    end

    test "cancel delete actor returns to detail view", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_fixture(account: account)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}")

      html = render_click(lv, "confirm_delete_actor")
      assert html =~ "Delete this actor?"

      html = render_click(lv, "cancel_delete_actor")
      refute html =~ "Delete this actor?"
      assert html =~ other_actor.name
    end

    test "deletes a token from service account", %{conn: conn, account: account, actor: actor} do
      service_account = service_account_fixture(account: account)
      token = client_token_fixture(account: account, actor: service_account)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{service_account}")

      html = render_click(lv, "confirm_delete_token", %{"id" => token.id})
      assert html =~ "Delete this token?"

      html = render_click(lv, "cancel_delete_token")
      refute html =~ "Delete this token?"

      render_click(lv, "confirm_delete_token", %{"id" => token.id})
      render_click(lv, "delete_token", %{"id" => token.id})

      html = render(lv)
      assert html =~ "No tokens."
    end

    test "does not delete a token of another actor", %{conn: conn, account: account, actor: actor} do
      service_account = service_account_fixture(account: account)
      gateway_token = gateway_token_fixture(account: account)

      other_token =
        client_token_fixture(account: account, actor: service_account_fixture(account: account))

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{service_account}")

      render_click(lv, "delete_token", %{"id" => gateway_token.id})
      render_click(lv, "delete_token", %{"id" => other_token.id})

      assert Portal.Repo.get_by(Portal.DeviceToken, account_id: account.id, id: gateway_token.id)
      assert Portal.Repo.get_by(Portal.DeviceToken, account_id: account.id, id: other_token.id)
    end

    test "sends welcome email", %{conn: conn, account: account, actor: actor} do
      other_actor = actor_with_email_fixture(account: account)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}")

      html = render_click(lv, "send_welcome_email", %{"id" => other_actor.id})
      assert html =~ "Email sent to #{other_actor.email}"
    end

    test "creates and dismisses token for service account", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      service_account = service_account_fixture(account: account)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{service_account}")

      html = render_click(lv, "open_add_token_form")
      assert html =~ "New Token"

      expiration =
        Date.utc_today()
        |> Date.add(30)
        |> Date.to_iso8601()

      html =
        render_submit(element(lv, "form[phx-submit='create_token']"), %{
          "token_expiration" => expiration
        })

      assert html =~ "Token Created"

      html = render_click(lv, "dismiss_created_token")
      refute html =~ "Token Created"
    end

    test "does not create token for a user actor", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      user = actor_fixture(account: account, type: :account_user)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{user}")

      expiration =
        Date.utc_today()
        |> Date.add(30)
        |> Date.to_iso8601()

      html = render_click(lv, "create_token", %{"token_expiration" => expiration})

      assert html =~ "Tokens can only be created for service accounts"
      refute html =~ "Token Created"
      refute Portal.Repo.get_by(Portal.DeviceToken, actor_id: user.id)
    end

    test "redirects to actor list when actor does not exist", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      fake_id = Ecto.UUID.generate()

      assert {:error, {:live_redirect, %{to: path, flash: flash}}} =
               conn
               |> authorize_conn(actor)
               |> live(~p"/#{account}/actors/#{fake_id}")

      assert path == ~p"/#{account}/actors"
      assert flash["error"] == "Actor not found"
    end

    test "redirects to actor list for the legacy Gateway actor", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      legacy = legacy_gateway_actor_fixture(account: account)

      assert {:error, {:live_redirect, %{to: path, flash: flash}}} =
               conn
               |> authorize_conn(actor)
               |> live(~p"/#{account}/actors/#{legacy}")

      assert path == ~p"/#{account}/actors"
      assert flash["error"] == "Actor not found"
    end

    test "redirects to actor list when actor belongs to a different account", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_account = account_fixture()
      other_actor = actor_fixture(account: other_account)

      assert {:error, {:live_redirect, %{to: path, flash: flash}}} =
               conn
               |> authorize_conn(actor)
               |> live(~p"/#{account}/actors/#{other_actor}")

      assert path == ~p"/#{account}/actors"
      assert flash["error"] == "Actor not found"
    end
  end

  describe ":edit action" do
    test "renders edit form pre-populated with actor name", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_fixture(account: account)

      {:ok, _lv, html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}/edit")

      assert html =~ "Save Changes"
      assert html =~ other_actor.name
    end

    test "shows flash and does not promote user when admins limit reached", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      account = update_account(account, %{limits: %{account_admin_users_count: 1}})
      other_actor = actor_fixture(account: account, type: :account_user)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}/edit")

      html =
        lv
        |> form("form[phx-submit='save']",
          actor: %{
            name: other_actor.name,
            email: other_actor.email,
            type: "account_admin_user",
            allow_email_otp_sign_in: "true"
          }
        )
        |> render_submit()

      assert html =~ "Admin user limit reached for your account"

      assert Portal.Repo.get_by!(Portal.Actor, id: other_actor.id, account_id: account.id).type ==
               :account_user
    end

    test "searches groups and removes pending addition in edit form", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_fixture(account: account)
      group = group_fixture(account: account, name: "Searchable Group")

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}/edit")

      html =
        lv
        |> element("input[placeholder='Search to add groups...']")
        |> render_change(%{"value" => group.name})

      assert html =~ group.name

      html = render_click(lv, "add_pending_group", %{"group_id" => group.id})
      assert html =~ "To Add"

      html = render_click(lv, "remove_pending_group_addition", %{"group_id" => group.id})

      refute html =~ group.name

      refute has_element?(
               lv,
               "button[phx-click='remove_pending_group_addition'][phx-value-group_id='#{group.id}']"
             )
    end

    test "does not offer synced groups in the group search", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_fixture(account: account)
      group = group_fixture(account: account, name: "Sales Local")
      synced_group = synced_group_fixture(account: account, name: "Sales Synced")

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}/edit")

      lv
      |> element("input[placeholder='Search to add groups...']")
      |> render_change(%{"value" => "Sales"})

      assert has_element?(lv, "button[phx-value-group_id='#{group.id}']")
      refute has_element?(lv, "button[phx-value-group_id='#{synced_group.id}']")

      html = render_click(lv, "add_pending_group", %{"group_id" => synced_group.id})
      refute html =~ synced_group.name
    end

    test "shows synced groups without allowing their removal", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_fixture(account: account)
      synced_group = synced_group_fixture(account: account, name: "Synced Group")
      membership_fixture(actor: other_actor, group: synced_group)

      {:ok, lv, html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}/edit")

      assert html =~ synced_group.name
      refute has_element?(lv, "button[phx-value-group_id='#{synced_group.id}']")

      render_click(lv, "add_pending_group_removal", %{"group_id" => synced_group.id})

      refute has_element?(
               lv,
               "button[phx-click='undo_pending_group_removal'][phx-value-group_id='#{synced_group.id}']"
             )
    end

    test "undoes pending group removal in edit form", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_fixture(account: account)
      group = group_fixture(account: account, name: "Existing Group")
      membership_fixture(actor: other_actor, group: group)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}/edit")

      html = render_click(lv, "add_pending_group_removal", %{"group_id" => group.id})
      assert html =~ "To Remove"

      render_click(lv, "undo_pending_group_removal", %{"group_id" => group.id})

      refute has_element?(
               lv,
               "button[phx-click='undo_pending_group_removal'][phx-value-group_id='#{group.id}']"
             )

      assert has_element?(
               lv,
               "button[phx-click='add_pending_group_removal'][phx-value-group_id='#{group.id}']"
             )

      lv
      |> form("form[phx-submit='save']",
        actor: %{
          name: other_actor.name,
          email: other_actor.email,
          type: "account_user",
          allow_email_otp_sign_in: "true"
        }
      )
      |> render_submit()

      assert Portal.Repo.get_by(Portal.Membership,
               actor_id: other_actor.id,
               group_id: group.id
             )
    end

    test "prevents disabling OTP when it is the only sign-in method", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_with_email_fixture(account: account, allow_email_otp_sign_in: true)

      {:ok, lv, html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}/edit")

      assert html =~ "This actor has no SSO identity. Disabling Email OTP will lock them out."

      html =
        render_click(lv, "save", %{
          "actor" => %{
            "name" => other_actor.name,
            "email" => other_actor.email,
            "type" => "account_user",
            "allow_email_otp_sign_in" => "false"
          }
        })

      assert html =~ "Cannot disable Email OTP. It is this actor&#39;s only sign-in method."

      assert Portal.Repo.get_by!(Portal.Actor,
               id: other_actor.id,
               account_id: account.id
             ).allow_email_otp_sign_in
    end

    test "prevents changing role of last admin", %{conn: conn, account: account, actor: actor} do
      {:ok, lv, html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{actor}/edit")

      assert html =~ "Cannot change role. At least one admin must remain in the account."
      assert has_element?(lv, "input[value='account_user'][disabled]")
      assert has_element?(lv, "label.opacity-50.cursor-not-allowed", "User")

      # User radio is disabled; verify server-side guard by submitting the event directly
      html =
        render_click(lv, "save", %{
          "actor" => %{
            "name" => actor.name,
            "email" => actor.email,
            "type" => "account_user",
            "allow_email_otp_sign_in" => "true"
          }
        })

      assert html =~ "Cannot change role. At least one admin must remain in the account."

      assert Portal.Repo.get_by!(Portal.Actor, id: actor.id, account_id: account.id).type ==
               :account_admin_user
    end

    test "prevents changing a user to a service account via forged save event", %{
      conn: conn,
      account: account,
      actor: admin
    } do
      target = actor_fixture(account: account, type: :account_user)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(admin)
        |> live(~p"/#{account}/actors/#{target}/edit")

      render_click(lv, "save", %{
        "actor" => %{
          "name" => target.name,
          "email" => target.email,
          "type" => "service_account",
          "allow_email_otp_sign_in" => "true"
        }
      })

      assert Portal.Repo.get_by!(Portal.Actor, id: target.id, account_id: account.id).type ==
               :account_user
    end

    test "prevents changing a user to an api_client via forged save event", %{
      conn: conn,
      account: account,
      actor: admin
    } do
      target = actor_fixture(account: account, type: :account_user)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(admin)
        |> live(~p"/#{account}/actors/#{target}/edit")

      render_click(lv, "save", %{
        "actor" => %{
          "name" => target.name,
          "email" => target.email,
          "type" => "api_client",
          "allow_email_otp_sign_in" => "true"
        }
      })

      assert Portal.Repo.get_by!(Portal.Actor, id: target.id, account_id: account.id).type ==
               :account_user
    end

    test "prevents changing a service account via forged save event", %{
      conn: conn,
      account: account,
      actor: admin
    } do
      target = actor_fixture(account: account, type: :service_account)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(admin)
        |> live(~p"/#{account}/actors/#{target}/edit")

      render_click(lv, "save", %{
        "actor" => %{
          "name" => target.name,
          "type" => "account_admin_user"
        }
      })

      assert Portal.Repo.get_by!(Portal.Actor, id: target.id, account_id: account.id).type ==
               :service_account
    end

    test "prompts for confirmation before clearing identities on email change", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_with_email_fixture(account: account)
      identity = identity_fixture(account: account, actor: other_actor)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}/edit")

      html =
        lv
        |> form("form[phx-submit='save']",
          actor: %{
            name: other_actor.name,
            email: "changed-#{other_actor.email}",
            type: "account_user",
            allow_email_otp_sign_in: "true"
          }
        )
        |> render_submit()

      assert html =~ "Changing this actor&#39;s email will remove ALL external identities"
      assert has_element?(lv, "button[phx-click='confirm_email_change']")
      assert has_element?(lv, "button[phx-click='cancel_email_change']")

      assert Portal.Repo.get_by!(Portal.Actor, id: other_actor.id, account_id: account.id).email ==
               other_actor.email

      assert Portal.Repo.get_by(Portal.ExternalIdentity, id: identity.id, account_id: account.id)
    end

    test "cancel from confirmation returns to edit form without saving", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_with_email_fixture(account: account)
      identity = identity_fixture(account: account, actor: other_actor)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}/edit")

      lv
      |> form("form[phx-submit='save']",
        actor: %{
          name: other_actor.name,
          email: "changed-#{other_actor.email}",
          type: "account_user",
          allow_email_otp_sign_in: "true"
        }
      )
      |> render_submit()

      html = render_click(lv, "cancel_email_change")

      refute html =~ "Changing this actor&#39;s email will remove ALL external identities"
      assert has_element?(lv, "button[type='submit']", "Save Changes")

      assert Portal.Repo.get_by!(Portal.Actor, id: other_actor.id, account_id: account.id).email ==
               other_actor.email

      assert Portal.Repo.get_by(Portal.ExternalIdentity, id: identity.id, account_id: account.id)
    end

    test "clears external identities when email change is confirmed", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_with_email_fixture(account: account)
      identity1 = identity_fixture(account: account, actor: other_actor)
      identity2 = identity_fixture(account: account, actor: other_actor)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}/edit")

      lv
      |> form("form[phx-submit='save']",
        actor: %{
          name: other_actor.name,
          email: "changed-#{other_actor.email}",
          type: "account_user",
          allow_email_otp_sign_in: "true"
        }
      )
      |> render_submit()

      render_click(lv, "confirm_email_change")

      assert render(lv) =~
               "All external identities, active sessions, and client tokens for this actor were removed"

      refute Portal.Repo.get_by(Portal.ExternalIdentity, id: identity1.id, account_id: account.id)
      refute Portal.Repo.get_by(Portal.ExternalIdentity, id: identity2.id, account_id: account.id)

      assert Portal.Repo.get_by!(Portal.Actor, id: other_actor.id, account_id: account.id).email ==
               "changed-#{other_actor.email}"
    end

    test "deletes sessions, tokens and passcodes when email change is confirmed", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_with_email_fixture(account: account)
      auth_provider = userpass_provider_fixture(account: account).auth_provider

      portal_session =
        portal_session_fixture(account: account, actor: other_actor, auth_provider: auth_provider)

      client_token = client_token_fixture(account: account, actor: other_actor)
      {:ok, passcode} = Portal.Authentication.create_one_time_passcode(account, other_actor)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}/edit")

      lv
      |> form("form[phx-submit='save']",
        actor: %{
          name: other_actor.name,
          email: "changed-#{other_actor.email}",
          type: "account_user",
          allow_email_otp_sign_in: "true"
        }
      )
      |> render_submit()

      render_click(lv, "confirm_email_change")

      refute Portal.Repo.get_by(Portal.PortalSession,
               id: portal_session.id,
               account_id: account.id
             )

      refute Portal.Repo.get_by(Portal.DeviceToken, id: client_token.id, account_id: account.id)

      refute Portal.Repo.get_by(Portal.OneTimePasscode,
               id: passcode.id,
               account_id: account.id
             )
    end

    test "re-runs role validation on confirmation (rejects if state changed mid-flow)", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      account = update_account(account, %{limits: %{account_admin_users_count: 5}})

      target = actor_with_email_fixture(account: account, type: :account_user)
      identity_fixture(account: account, actor: target)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{target}/edit")

      lv
      |> form("form[phx-submit='save']",
        actor: %{
          name: target.name,
          email: "changed-#{target.email}",
          type: "account_admin_user",
          allow_email_otp_sign_in: "true"
        }
      )
      |> render_submit()

      assert render(lv) =~ "Changing this actor&#39;s email will remove ALL external identities"

      update_account(account, %{limits: %{account_admin_users_count: 1}})

      html = render_click(lv, "confirm_email_change")

      assert html =~ "Admin user limit reached for your account"

      reloaded = Portal.Repo.get_by!(Portal.Actor, id: target.id, account_id: account.id)
      assert reloaded.type == :account_user
      assert reloaded.email == target.email
    end

    test "prompts for confirmation on email change even when actor has no identities", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_with_email_fixture(account: account)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}/edit")

      html =
        lv
        |> form("form[phx-submit='save']",
          actor: %{
            name: other_actor.name,
            email: "changed-#{other_actor.email}",
            type: "account_user",
            allow_email_otp_sign_in: "true"
          }
        )
        |> render_submit()

      assert html =~ "Changing this actor&#39;s email will remove ALL external identities"
      assert has_element?(lv, "button[phx-click='confirm_email_change']")

      assert Portal.Repo.get_by!(Portal.Actor, id: other_actor.id, account_id: account.id).email ==
               other_actor.email
    end

    test "does not clear identities when email is unchanged", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_with_email_fixture(account: account)
      identity = identity_fixture(account: account, actor: other_actor)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}/edit")

      lv
      |> form("form[phx-submit='save']",
        actor: %{
          name: "Renamed Actor",
          email: other_actor.email,
          type: "account_user",
          allow_email_otp_sign_in: "true"
        }
      )
      |> render_submit()

      assert render(lv) =~ "Actor updated successfully."

      refute render(lv) =~
               "All external identities, active sessions, and client tokens for this actor were removed"

      assert Portal.Repo.get_by(Portal.ExternalIdentity, id: identity.id, account_id: account.id)
    end

    test "does not clear identities when only whitespace differs in email", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_with_email_fixture(account: account)
      identity = identity_fixture(account: account, actor: other_actor)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}/edit")

      lv
      |> form("form[phx-submit='save']",
        actor: %{
          name: other_actor.name,
          email: "  #{other_actor.email}  ",
          type: "account_user",
          allow_email_otp_sign_in: "true"
        }
      )
      |> render_submit()

      refute render(lv) =~
               "All external identities, active sessions, and client tokens for this actor were removed"

      assert Portal.Repo.get_by(Portal.ExternalIdentity, id: identity.id, account_id: account.id)
    end

    test "saves edited actor name and group membership changes", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_fixture(account: account)
      current_group = group_fixture(account: account, name: "Current Group")
      added_group = group_fixture(account: account, name: "Added Group")
      membership_fixture(actor: other_actor, group: current_group)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}/edit")

      html = render_click(lv, "add_pending_group_removal", %{"group_id" => current_group.id})
      assert html =~ "To Remove"

      html =
        lv
        |> element("input[placeholder='Search to add groups...']")
        |> render_change(%{"value" => "Added Group"})

      assert html =~ added_group.name

      html = render_click(lv, "add_pending_group", %{"group_id" => added_group.id})
      assert html =~ "To Add"

      lv
      |> form("form[phx-submit='save']",
        actor: %{
          name: "Edited Actor Name",
          email: other_actor.email,
          type: "account_user",
          allow_email_otp_sign_in: "true"
        }
      )
      |> render_submit()

      html = render(lv)
      assert html =~ "Actor updated successfully."
      assert html =~ "Edited Actor Name"

      assert Portal.Repo.get_by(Portal.Membership,
               actor_id: other_actor.id,
               group_id: added_group.id
             )

      refute Portal.Repo.get_by(Portal.Membership,
               actor_id: other_actor.id,
               group_id: current_group.id
             )
    end

    test "shows updated group list without full refresh after saving edits", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_fixture(account: account)
      current_group = group_fixture(account: account, name: "Current Group")
      added_group = group_fixture(account: account, name: "Added Group")
      membership_fixture(actor: other_actor, group: current_group)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}?tab=groups")

      assert render(lv) =~ current_group.name

      render_click(lv, "open_actor_edit_form")
      assert_patch(lv, ~p"/#{account}/actors/#{other_actor}/edit")

      render_click(lv, "add_pending_group_removal", %{"group_id" => current_group.id})

      html =
        lv
        |> element("input[placeholder='Search to add groups...']")
        |> render_change(%{"value" => added_group.name})

      assert html =~ added_group.name

      render_click(lv, "add_pending_group", %{"group_id" => added_group.id})

      lv
      |> form("form[phx-submit='save']",
        actor: %{
          name: other_actor.name,
          email: other_actor.email,
          type: "account_user",
          allow_email_otp_sign_in: "true"
        }
      )
      |> render_submit()

      render_click(lv, "change_tab", %{"tab" => "groups"})

      html = render(lv)
      assert html =~ added_group.name
      refute html =~ current_group.name
    end

    test "saves successfully when a pending group removal was already deleted in another tab",
         %{conn: conn, account: account, actor: actor} do
      other_actor = actor_fixture(account: account)
      current_group = group_fixture(account: account, name: "Current Group")
      membership = membership_fixture(actor: other_actor, group: current_group)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}/edit")

      render_click(lv, "add_pending_group_removal", %{"group_id" => current_group.id})

      Portal.Repo.delete!(membership)

      lv
      |> form("form[phx-submit='save']",
        actor: %{
          name: other_actor.name,
          email: other_actor.email,
          type: "account_user",
          allow_email_otp_sign_in: "true"
        }
      )
      |> render_submit()

      html = render(lv)
      assert html =~ "Actor updated successfully."
      refute html =~ "Failed to update some group memberships."

      refute Portal.Repo.get_by(Portal.Membership,
               actor_id: other_actor.id,
               group_id: current_group.id
             )
    end

    test "shows error flash when adding a group membership fails", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_fixture(account: account)
      group = group_fixture(account: account, name: "Target Group")

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}/edit")

      lv
      |> element("input[placeholder='Search to add groups...']")
      |> render_change(%{"value" => group.name})

      render_click(lv, "add_pending_group", %{"group_id" => group.id})

      # Create the membership directly in the DB to cause a unique constraint failure on save
      membership_fixture(actor: other_actor, group: group)

      lv
      |> form("form[phx-submit='save']",
        actor: %{
          name: other_actor.name,
          email: other_actor.email,
          type: "account_user",
          allow_email_otp_sign_in: "true"
        }
      )
      |> render_submit()

      assert render(lv) =~ "Failed to update some group memberships."
    end

    test "redirects to actor list when actor does not exist", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      fake_id = Ecto.UUID.generate()

      assert {:error, {:live_redirect, %{to: path, flash: flash}}} =
               conn
               |> authorize_conn(actor)
               |> live(~p"/#{account}/actors/#{fake_id}/edit")

      assert path == ~p"/#{account}/actors"
      assert flash["error"] == "Actor not found"
    end

    test "redirects to actor list when actor belongs to a different account", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_account = account_fixture()
      other_actor = actor_fixture(account: other_account)

      assert {:error, {:live_redirect, %{to: path, flash: flash}}} =
               conn
               |> authorize_conn(actor)
               |> live(~p"/#{account}/actors/#{other_actor}/edit")

      assert path == ~p"/#{account}/actors"
      assert flash["error"] == "Actor not found"
    end
  end

  describe "keydown Escape" do
    test "pressing Escape while viewing actor detail closes the panel", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_fixture(account: account)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}")

      render_click(lv, "handle_keydown", %{"key" => "Escape"})
      assert_patch(lv, ~p"/#{account}/actors")
    end

    test "pressing Escape while editing actor returns to actor detail view", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_fixture(account: account)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}/edit")

      render_click(lv, "handle_keydown", %{"key" => "Escape"})
      assert_patch(lv, ~p"/#{account}/actors/#{other_actor}")
    end
  end

  describe "confirm_delete_actor event" do
    test "shows delete confirmation UI", %{conn: conn, account: account, actor: actor} do
      other_actor = actor_fixture(account: account)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}")

      html = render_click(lv, "confirm_delete_actor")

      assert html =~ "Delete"
    end
  end

  describe "delete event" do
    test "deletes actor and removes from list", %{conn: conn, account: account, actor: actor} do
      other_actor = actor_fixture(account: account)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}")

      render_click(lv, "delete", %{"id" => other_actor.id})

      html = render_async(lv)
      refute html =~ other_actor.name
    end

    test "deletes an actor and keeps their client devices", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_fixture(account: account)
      client = client_fixture(account: account, actor: other_actor)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{other_actor}")

      render_click(lv, "delete", %{"id" => other_actor.id})

      assert is_nil(Portal.Repo.get_by(Portal.Actor, account_id: account.id, id: other_actor.id))

      assert %Portal.Device{actor_id: nil} =
               Portal.Repo.get_by(Portal.Device, account_id: account.id, id: client.id)
    end
  end

  describe "avatars" do
    setup %{account: account} do
      Portal.Config.put_env_override(
        :avatars_container_url,
        "https://avatars.example.com/avatars"
      )

      %{directory: Portal.EntraDirectoryFixtures.entra_directory_fixture(account: account)}
    end

    test "shows the icon when photos are off", %{
      conn: conn,
      account: account,
      actor: actor,
      directory: directory
    } do
      Portal.Config.put_env_override(:avatars_container_url, nil)
      user = actor_fixture(account: account, type: :account_user)
      directory_identity_fixture(directory: directory, actor: user, avatar_etag: "etag-1")

      {:ok, lv, _html} = conn |> authorize_conn(actor) |> live(~p"/#{account}/actors")

      refute has_element?(lv, "#actor-#{user.id} img[src*='/avatars/']")
    end

    test "shows the directory photo of a user", %{
      conn: conn,
      account: account,
      actor: actor,
      directory: directory
    } do
      user = actor_fixture(account: account, type: :account_user)

      identity =
        directory_identity_fixture(directory: directory, actor: user, avatar_etag: "etag-1")

      src = ~p"/#{account}/avatars/#{identity.id}?#{[v: Portal.Avatars.version("etag-1")]}"

      {:ok, lv, _html} = conn |> authorize_conn(actor) |> live(~p"/#{account}/actors")

      assert has_element?(lv, "#actor-#{user.id} img[src='#{src}']")
      refute has_element?(lv, "#actor-#{user.id} [title='Admin']")
    end

    test "prefers a directory photo over a newer sign-in photo", %{
      conn: conn,
      account: account,
      actor: actor,
      directory: directory
    } do
      user = actor_fixture(account: account, type: :account_user)

      synced =
        directory_identity_fixture(
          directory: directory,
          actor: user,
          avatar_source: :directory,
          avatar_etag: "graph"
        )

      identity_fixture(account: account, actor: user, avatar_source: :picture, avatar_etag: "sha")

      {:ok, lv, _html} = conn |> authorize_conn(actor) |> live(~p"/#{account}/actors")

      assert has_element?(
               lv,
               "#actor-#{user.id} img[src^='/#{account.slug}/avatars/#{synced.id}?v=']"
             )
    end

    test "shows the user icon and a shield on an admin without a photo", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, _html} = conn |> authorize_conn(actor) |> live(~p"/#{account}/actors")

      assert has_element?(lv, "#actor-#{actor.id} [title='Admin'].bg-purple-800")
      refute has_element?(lv, "#actor-#{actor.id} .font-mono", actor.id)
      assert has_element?(lv, "#actor-#{actor.id} .ri-user-line")
      refute has_element?(lv, "#actor-#{actor.id} .ri-shield-check-line")
      refute has_element?(lv, "#actor-#{actor.id} img[src*='/avatars/']")
    end

    test "shows one logo per identity provider next to the name", %{
      conn: conn,
      account: account,
      actor: actor,
      directory: directory
    } do
      user = actor_fixture(account: account, type: :account_user)
      directory_identity_fixture(directory: directory, actor: user)
      google = Portal.GoogleDirectoryFixtures.google_directory_fixture(account: account)
      directory_identity_fixture(directory: google, actor: user)

      {:ok, lv, _html} = conn |> authorize_conn(actor) |> live(~p"/#{account}/actors")

      assert has_element?(lv, "#actor-#{user.id} img[alt='Microsoft Entra']")
      assert has_element?(lv, "#actor-#{user.id} img[alt='Google']")
    end

    test "shows the photo in the detail panel", %{
      conn: conn,
      account: account,
      actor: actor,
      directory: directory
    } do
      user = actor_fixture(account: account, type: :account_user)

      identity =
        directory_identity_fixture(directory: directory, actor: user, avatar_etag: "etag-1")

      {:ok, lv, _html} = conn |> authorize_conn(actor) |> live(~p"/#{account}/actors/#{user}")

      assert has_element?(
               lv,
               "#actor-panel .size-24 img[src^='/#{account.slug}/avatars/#{identity.id}?v=']"
             )
    end

    test "shows each identity with its own photo and name", %{
      conn: conn,
      account: account,
      actor: actor,
      directory: directory
    } do
      user = actor_fixture(account: account, type: :account_user)

      named =
        directory_identity_fixture(
          directory: directory,
          actor: user,
          name: "Ada Lovelace",
          avatar_etag: "etag-1"
        )

      unnamed =
        identity_fixture(
          account: account,
          actor: user,
          name: nil,
          given_name: "Grace",
          family_name: "Hopper"
        )

      {:ok, lv, _html} =
        conn |> authorize_conn(actor) |> live(~p"/#{account}/actors/#{user}?tab=identities")

      html = lv |> element("#actor-panel") |> render()

      assert has_element?(
               lv,
               "#actor-panel li img[src^='/#{account.slug}/avatars/#{named.id}?v=']"
             )

      refute has_element?(lv, "#actor-panel li img[src*='/avatars/#{unnamed.id}']")
      assert html =~ "Ada Lovelace"
      assert html =~ "Grace Hopper"
      assert has_element?(lv, "#actor-panel details dd", named.issuer)
    end
  end

  describe "count badge" do
    test "shows total actor count after async load", %{conn: conn, account: account, actor: actor} do
      {:ok, lv, html} =
        conn
        |> authorize_conn(actor)
        |> Phoenix.LiveViewTest.live(~p"/#{account}/actors")

      assert html =~ "Loading..."

      html = render_async(lv)

      assert html =~ "1"
      assert html =~ "Total"
      refute html =~ "Loading..."
    end

    test "increments count on actor insert change", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors")

      render_async(lv)

      send(lv.pid, %Change{op: :insert, struct: %Actor{type: :account_user}})

      html = render(lv)
      assert html =~ "2"
      assert html =~ "Total"
    end

    test "decrements count on actor delete change", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors")

      render_async(lv)

      send(lv.pid, %Change{op: :delete, old_struct: %Actor{type: :account_user}})

      html = render(lv)
      assert html =~ "0"
      assert html =~ "Total"
    end

    test "ignores user actor update changes without warning", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors")

      render_async(lv)

      send(lv.pid, %Change{op: :update, struct: %Actor{type: :account_user}})
      render(lv)

      html = render(lv)
      assert html =~ "1"
      assert html =~ "Total"
    end

    test "quietly ignores other actor types on the shared topic", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors")

      render_async(lv)

      send(lv.pid, %Change{op: :insert, struct: %Actor{type: :service_account}})
      send(lv.pid, %Change{op: :update, struct: %Actor{type: :api_client}})
      send(lv.pid, %Change{op: :delete, old_struct: %Actor{type: :service_account}})
      render(lv)

      html = render(lv)
      assert html =~ "1"
      assert html =~ "Total"
    end

    test "does not crash on unexpected messages", %{conn: conn, account: account, actor: actor} do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors")

      pid = lv.pid
      ref = Process.monitor(pid)

      send(pid, :directories_changed)
      send(pid, {:unknown_tuple_message, "some data"})
      send(pid, {})

      render(lv)

      refute_receive {:DOWN, ^ref, :process, ^pid, _reason}, 500
    end
  end

  describe "live table filters across panel operations" do
    setup %{account: account} do
      matching = actor_fixture(account: account, name: "Johnny Appleseed")
      other = actor_fixture(account: account, name: "Zelda Fitzgerald")
      filter = %{"actors_filter[name_or_email]" => "johnny"}
      %{matching: matching, other: other, filter: filter}
    end

    test "are kept when creating a user", %{
      conn: conn,
      account: account,
      actor: actor,
      other: other,
      filter: filter
    } do
      {:ok, lv, html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors?#{filter}")

      refute html =~ other.name

      render_click(lv, "open_new_actor_panel")
      assert_patch(lv, ~p"/#{account}/actors/new?#{filter}")

      render_click(lv, "close_panel")
      assert_patch(lv, ~p"/#{account}/actors?#{filter}")

      render_click(lv, "open_new_actor_panel")
      render_click(lv, "select_new_actor_type", %{"type" => "user"})

      lv
      |> form("form[phx-submit='create_user']",
        actor: %{
          name: "Johnny Cash",
          email: "johnny.cash@example.com",
          type: "account_user",
          allow_email_otp_sign_in: "true"
        }
      )
      |> render_submit()

      created = Portal.Repo.get_by!(Actor, account_id: account.id, name: "Johnny Cash")
      assert_patch(lv, ~p"/#{account}/actors/#{created.id}?#{filter}")

      html = render(lv)
      assert html =~ "Johnny Cash"
      refute html =~ other.name
    end

    test "are kept when editing a user", %{
      conn: conn,
      account: account,
      actor: actor,
      matching: matching,
      other: other,
      filter: filter
    } do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors/#{matching}?#{filter}")

      render_click(lv, "open_actor_edit_form")
      assert_patch(lv, ~p"/#{account}/actors/#{matching}/edit?#{filter}")

      render_click(lv, "cancel_actor_edit_form")
      assert_patch(lv, ~p"/#{account}/actors/#{matching}?#{filter}")

      render_click(lv, "open_actor_edit_form")

      lv
      |> form("form[phx-submit='save']",
        actor: %{
          name: "Johnny Renamed",
          email: matching.email,
          type: "account_user",
          allow_email_otp_sign_in: "true"
        }
      )
      |> render_submit()

      assert_patch(lv, ~p"/#{account}/actors/#{matching}?#{filter}")

      html = render(lv)
      assert html =~ "Johnny Renamed"
      refute html =~ other.name
    end
  end

  describe "events queued after the panel closes" do
    for {event, params} <- [
          {"open_actor_edit_form", %{}},
          {"cancel_actor_edit_form", %{}},
          {"validate", %{"actor" => %{"name" => "Late"}}},
          {"save", %{"actor" => %{"name" => "Late"}}},
          {"create_user",
           %{
             "actor" => %{
               "name" => "Late",
               "email" => "late@example.com",
               "type" => "account_user"
             }
           }},
          {"create_service_account", %{"actor" => %{"name" => "Late"}, "token_expiration" => ""}},
          {"delete_token", %{"id" => :token_id}},
          {"delete_session", %{"id" => :session_id}},
          {"delete_identity", %{"id" => :identity_id}},
          {"send_welcome_email", %{"id" => :other_actor_id}}
        ] do
      test "ignores #{event}", %{conn: conn, account: account, actor: actor} do
        other_actor = actor_fixture(account: account)
        auth_provider = userpass_provider_fixture(account: account).auth_provider

        session =
          portal_session_fixture(
            account: account,
            actor: other_actor,
            auth_provider: auth_provider
          )

        identity = identity_fixture(account: account, actor: other_actor)
        token = client_token_fixture(account: account, actor: other_actor)

        ids = %{
          other_actor_id: other_actor.id,
          session_id: session.id,
          identity_id: identity.id,
          token_id: token.id
        }

        {:ok, lv, _html} =
          conn |> authorize_conn(actor) |> live(~p"/#{account}/actors/#{other_actor}")

        render_click(lv, "close_panel")
        assert_patch(lv, ~p"/#{account}/actors")

        params = Map.new(unquote(Macro.escape(params)), fn {k, v} -> {k, Map.get(ids, v, v)} end)
        render_click(lv, unquote(event), params)

        assert render(lv) =~ other_actor.name

        assert Portal.Repo.get_by(Actor, account_id: account.id, id: other_actor.id).name ==
                 other_actor.name

        refute Portal.Repo.get_by(Actor, account_id: account.id, name: "Late")
        assert Portal.Repo.get_by(Portal.PortalSession, account_id: account.id, id: session.id)

        assert Portal.Repo.get_by(Portal.ExternalIdentity,
                 account_id: account.id,
                 id: identity.id
               )

        assert Portal.Repo.get_by(Portal.DeviceToken, account_id: account.id, id: token.id)
      end
    end
  end

  describe "subject re-check" do
    test "refuses enable on the signed-in actor", %{conn: conn, account: account, actor: actor} do
      {:ok, lv, _html} = conn |> authorize_conn(actor) |> live(~p"/#{account}/actors/#{actor}")

      html = render_click(lv, "enable", %{"id" => actor.id})

      assert html =~ "You cannot enable yourself"
    end

    test "signs out a disabled admin on the next event", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_fixture(account: account)

      {:ok, lv, _html} =
        conn |> authorize_conn(actor) |> live(~p"/#{account}/actors/#{other_actor}")

      actor |> Ecto.Changeset.change(is_disabled: true) |> Portal.Repo.update!()

      assert {:error, {:redirect, %{to: to}}} =
               render_click(lv, "disable", %{"id" => other_actor.id})

      assert to == ~p"/#{account}/sign_in"
      refute Portal.Repo.get_by!(Actor, id: other_actor.id).is_disabled
    end

    test "signs out a demoted admin on the next event", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_fixture(account: account)

      {:ok, lv, _html} =
        conn |> authorize_conn(actor) |> live(~p"/#{account}/actors/#{other_actor}")

      actor |> Ecto.Changeset.change(type: :account_user) |> Portal.Repo.update!()

      assert {:error, {:redirect, %{to: to}}} =
               render_click(lv, "disable", %{"id" => other_actor.id})

      assert to == ~p"/#{account}/sign_in"
      refute Portal.Repo.get_by!(Actor, id: other_actor.id).is_disabled
    end

    test "signs out an admin whose session is gone on the next event", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_fixture(account: account)

      {:ok, lv, _html} =
        conn |> authorize_conn(actor) |> live(~p"/#{account}/actors/#{other_actor}")

      Portal.Repo.delete_all(Portal.PortalSession)

      assert {:error, {:redirect, %{to: to}}} =
               render_click(lv, "disable", %{"id" => other_actor.id})

      assert to == ~p"/#{account}/sign_in"
      refute Portal.Repo.get_by!(Actor, id: other_actor.id).is_disabled
    end

    test "signs out a demoted admin on the next patch", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_actor = actor_fixture(account: account)

      {:ok, lv, _html} = conn |> authorize_conn(actor) |> live(~p"/#{account}/actors")

      actor |> Ecto.Changeset.change(type: :account_user) |> Portal.Repo.update!()

      assert {:error, {:redirect, %{to: to}}} =
               render_patch(lv, ~p"/#{account}/actors/#{other_actor}")

      assert to == ~p"/#{account}/sign_in"
    end
  end
end
