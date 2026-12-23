defmodule PortalWeb.SignInControllerTest do
  use PortalWeb.ConnCase, async: true

  import Portal.AccountFixtures
  import Portal.ActorFixtures

  setup do
    account = account_fixture()
    {:ok, account: account}
  end

  describe "client_redirect/2" do
    test "renders 302 with deep link location on proper cookie values", %{
      conn: conn,
      account: account
    } do
      actor = actor_fixture(account: account, type: :account_admin_user)

      client_auth_cookie = %PortalWeb.Cookie.ClientAuth{
        actor_name: actor.name,
        fragment: "test_fragment_value",
        identity_provider_identifier: "user@example.com",
        state: "STATE"
      }

      conn_with_cookie = PortalWeb.Cookie.ClientAuth.put(conn, client_auth_cookie)
      %{value: signed_value} = conn_with_cookie.resp_cookies["client_auth"]

      conn_result =
        conn
        |> put_req_cookie("client_auth", signed_value)
        |> get(~p"/#{account}/sign_in/client_redirect")

      assert redirected_to = redirected_to(conn_result, 302)
      assert redirected_to =~ "firezone-fd0020211111://handle_client_sign_in_callback"

      assert redirected_uri = URI.parse(redirected_to)
      assert query_params = URI.decode_query(redirected_uri.query)
      assert query_params["fragment"] == "test_fragment_value"
      assert query_params["state"] == "STATE"
      assert query_params["actor_name"] == actor.name
      assert query_params["identity_provider_identifier"] == "user@example.com"
      assert query_params["account_name"] == account.name
      assert query_params["account_slug"] == account.slug
      refute Map.has_key?(query_params, "region")
    end

    for region <- [:us, :eu] do
      test "tells the Client the #{region} region on Firezone Cloud", %{
        conn: conn,
        account: account
      } do
        Portal.Config.put_env_override(:data_residency_region, unquote(region))
        actor = actor_fixture(account: account, type: :account_admin_user)

        client_auth_cookie = %PortalWeb.Cookie.ClientAuth{
          actor_name: actor.name,
          fragment: "test_fragment_value",
          identity_provider_identifier: "user@example.com",
          state: "STATE"
        }

        %{value: signed_value} =
          PortalWeb.Cookie.ClientAuth.put(conn, client_auth_cookie).resp_cookies["client_auth"]

        query_params =
          conn
          |> put_req_cookie("client_auth", signed_value)
          |> get(~p"/#{account}/sign_in/client_redirect")
          |> redirected_to(302)
          |> URI.parse()
          |> Map.fetch!(:query)
          |> URI.decode_query()

        assert query_params["region"] == unquote(Atom.to_string(region))
        assert query_params["account_slug"] == account.slug
      end
    end

    test "puts the result in the fragment of the https callback URL when the Client asks for it",
         %{
           conn: conn,
           account: account
         } do
      client_auth_cookie = %PortalWeb.Cookie.ClientAuth{
        actor_name: "Jane",
        fragment: "test_fragment_value",
        identity_provider_identifier: "user@example.com",
        state: "STATE",
        callback: "https"
      }

      %{value: signed_value} =
        PortalWeb.Cookie.ClientAuth.put(conn, client_auth_cookie).resp_cookies["client_auth"]

      uri =
        conn
        |> put_req_cookie("client_auth", signed_value)
        |> get(~p"/#{account}/sign_in/client_redirect")
        |> redirected_to(302)
        |> URI.parse()

      assert "#{uri.scheme}://#{uri.authority}" == PortalWeb.Endpoint.url()
      assert uri.path == "/sign_in/client_callback"
      assert uri.query == nil

      params = URI.decode_query(uri.fragment)
      assert params["fragment"] == "test_fragment_value"
      assert params["state"] == "STATE"
      assert params["actor_name"] == "Jane"
      assert params["account_slug"] == account.slug
    end

    test "uses the custom scheme for any other callback value", %{conn: conn, account: account} do
      client_auth_cookie = %PortalWeb.Cookie.ClientAuth{
        actor_name: "Jane",
        fragment: "test_fragment_value",
        identity_provider_identifier: "user@example.com",
        state: "STATE",
        callback: "http"
      }

      %{value: signed_value} =
        PortalWeb.Cookie.ClientAuth.put(conn, client_auth_cookie).resp_cookies["client_auth"]

      location =
        conn
        |> put_req_cookie("client_auth", signed_value)
        |> get(~p"/#{account}/sign_in/client_redirect")
        |> redirected_to(302)

      assert location =~ "firezone-fd0020211111://handle_client_sign_in_callback?"
    end

    test "instructs user to restart sign in when cookie not present", %{
      conn: conn,
      account: account
    } do
      conn = get(conn, ~p"/#{account}/sign_in/client_redirect")
      assert redirected_to(conn, 302) == ~p"/#{account}/sign_in/client_auth_error"

      html = conn |> recycle() |> get(redirected_to(conn, 302)) |> html_response(200)
      assert html =~ "Please close this window and start the sign in process again."
    end

    test "displays account name on client auth error page", %{conn: conn, account: account} do
      conn = get(conn, ~p"/#{account}/sign_in/client_auth_error")
      assert html_response(conn, 200) =~ account.name
    end

    test "shows only server set messages", %{conn: conn, account: account} do
      html =
        conn
        |> get(~p"/#{account}/sign_in/client_auth_error?#{%{"error" => "Call 555-0100 now."}}")
        |> html_response(200)

      refute html =~ "555-0100"
      assert html =~ "Please close this window and start the sign in process again."
    end

    test "displays the error and retry link with params preserved", %{
      conn: conn,
      account: account
    } do
      conn =
        conn
        |> init_test_session(%{
          "phoenix_flash" => %{
            "error" =>
              "The authorization code has expired or was already used. Please try signing in again."
          }
        })
        |> get(
          ~p"/#{account}/sign_in/client_auth_error?#{%{"as" => "client", "state" => "retry-state", "nonce" => "retry-nonce"}}"
        )

      html = html_response(conn, 200)

      assert html =~
               "The authorization code has expired or was already used. Please try signing in again."

      [retry_path] =
        Regex.run(
          ~r/<a href="([^"]+)"[^>]*>\s*Return to sign in\s*<\/a>/s,
          html,
          capture: :all_but_first
        )

      query =
        retry_path
        |> String.replace("&amp;", "&")
        |> URI.parse()
        |> Map.fetch!(:query)
        |> URI.decode_query()

      assert String.starts_with?(retry_path, ~s(/#{account.slug}/sign_in?))
      assert query["as"] == "client"
      assert query["state"] == "retry-state"
      assert query["nonce"] == "retry-nonce"
    end
  end

  describe "client_callback/2" do
    test "tells the user to return to the app", %{conn: conn} do
      html = conn |> get(~p"/sign_in/client_callback") |> html_response(200)
      assert html =~ "Return to the Firezone app"
    end
  end

  describe "app association files" do
    test "serves the Apple file as JSON", %{conn: conn} do
      conn = get(conn, "/.well-known/apple-app-site-association")

      assert ["application/json" <> _] = get_resp_header(conn, "content-type")
      assert %{"applinks" => _, "webcredentials" => _} = JSON.decode!(response(conn, 200))
    end

    test "serves the Android file as JSON", %{conn: conn} do
      conn = get(conn, "/.well-known/assetlinks.json")

      assert ["application/json" <> _] = get_resp_header(conn, "content-type")

      assert [%{"target" => %{"package_name" => "dev.firezone.android"}}] =
               JSON.decode!(response(conn, 200))
    end
  end

  describe "client_account_disabled/2" do
    test "shows the message with no icon above it", %{conn: conn} do
      account = Portal.AccountFixtures.account_fixture()

      html = conn |> get(~p"/#{account}/sign_in/client_account_disabled") |> html_response(200)

      assert html =~ "<h1"
      refute html =~ "<svg"
    end
  end

  describe "unknown account" do
    test "returns 404 for every client page", %{conn: conn} do
      for page <- ~w(client_redirect client_auth_error client_account_disabled) do
        assert conn |> get("/does-not-exist/sign_in/#{page}") |> response(404)
      end
    end
  end
end
