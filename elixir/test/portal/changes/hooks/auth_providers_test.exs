defmodule Portal.Changes.Hooks.AuthProvidersTest do
  use Portal.DataCase, async: true

  import Portal.Changes.Hooks.AuthProviders
  import Portal.AccountFixtures
  import Portal.ActorFixtures
  import Portal.AuthProviderFixtures
  import Portal.OAuthFixtures
  import Portal.TokenFixtures
  import Portal.PortalSessionFixtures

  setup do
    account = account_fixture()
    actor = actor_fixture(account: account)
    admin = admin_actor_fixture(account: account)

    provider =
      google_provider_fixture(account: account, workspace_domains: ["a.example", "b.example"])

    token =
      client_token_fixture(%{
        account: account,
        actor: actor,
        auth_provider: provider.auth_provider
      })

    session =
      portal_session_fixture(%{
        account: account,
        actor: actor,
        auth_provider: provider.auth_provider
      })

    {oauth_token, _access, _refresh} =
      oauth_token_fixture(account: account, actor: admin, auth_provider: provider.auth_provider)

    {other_oauth_token, _access, _refresh} = oauth_token_fixture(account: account, actor: admin)

    data = %{
      "id" => provider.id,
      "account_id" => account.id,
      "is_disabled" => false,
      "workspace_domains" => ["a.example", "b.example"]
    }

    %{
      data: data,
      token: token,
      session: session,
      oauth_token: oauth_token,
      other_oauth_token: other_oauth_token
    }
  end

  test "disabling the provider signs out its sessions", %{data: data} = ctx do
    assert :ok = on_update(1, data, %{data | "is_disabled" => true})

    refute Portal.Repo.get_by(Portal.DeviceToken, id: ctx.token.id)
    refute Portal.Repo.get_by(Portal.PortalSession, id: ctx.session.id)
    refute Portal.Repo.get_by(Portal.OAuthToken, id: ctx.oauth_token.id)
    assert Portal.Repo.get_by(Portal.OAuthToken, id: ctx.other_oauth_token.id)
  end

  test "disabling a domain signs out the provider's sessions", %{data: data} = ctx do
    assert :ok = on_update(1, data, %{data | "workspace_domains" => ["a.example"]})

    refute Portal.Repo.get_by(Portal.DeviceToken, id: ctx.token.id)
    refute Portal.Repo.get_by(Portal.PortalSession, id: ctx.session.id)
    refute Portal.Repo.get_by(Portal.OAuthToken, id: ctx.oauth_token.id)
    assert Portal.Repo.get_by(Portal.OAuthToken, id: ctx.other_oauth_token.id)
  end

  test "restricting personal accounts to domains signs out the provider's sessions",
       %{data: data} = ctx do
    old = %{data | "workspace_domains" => nil} |> Map.put("is_legacy_unrestricted", false)
    assert :ok = on_update(1, old, %{old | "workspace_domains" => ["a.example"]})

    assert_signed_out(ctx)
  end

  test "restricting unrestricted accounts signs out the provider's sessions",
       %{data: data} = ctx do
    old = %{data | "workspace_domains" => nil} |> Map.put("is_legacy_unrestricted", true)

    assert :ok =
             on_update(1, old, %{
               old
               | "workspace_domains" => ["a.example"],
                 "is_legacy_unrestricted" => false
             })

    assert_signed_out(ctx)
  end

  test "removing a tenant signs out the provider's sessions", %{data: data} = ctx do
    old = Map.put(data, "tenant_ids", ["t1", "t2"])
    assert :ok = on_update(1, old, %{old | "tenant_ids" => ["t1"]})

    assert_signed_out(ctx)
  end

  test "adding a tenant keeps the provider's sessions", %{data: data} = ctx do
    old = Map.put(data, "tenant_ids", ["t1"])
    assert :ok = on_update(1, old, %{old | "tenant_ids" => ["t1", "t2"]})

    assert_signed_in(ctx)
  end

  test "changing the issuer signs out the provider's sessions", %{data: data} = ctx do
    old = Map.put(data, "issuer", "https://a.example")
    assert :ok = on_update(1, old, %{old | "issuer" => "https://b.example"})

    assert_signed_out(ctx)
  end

  test "limiting the provider to the portal signs out its clients", %{data: data} = ctx do
    old = Map.put(data, "context", "clients_and_portal")
    assert :ok = on_update(1, old, %{old | "context" => "portal_only"})

    refute Portal.Repo.get_by(Portal.DeviceToken, id: ctx.token.id)
    assert Portal.Repo.get_by(Portal.PortalSession, id: ctx.session.id)
    assert Portal.Repo.get_by(Portal.OAuthToken, id: ctx.oauth_token.id)
  end

  test "limiting the provider to clients signs out its portal sessions", %{data: data} = ctx do
    old = Map.put(data, "context", "clients_and_portal")
    assert :ok = on_update(1, old, %{old | "context" => "clients_only"})

    assert Portal.Repo.get_by(Portal.DeviceToken, id: ctx.token.id)
    refute Portal.Repo.get_by(Portal.PortalSession, id: ctx.session.id)
    refute Portal.Repo.get_by(Portal.OAuthToken, id: ctx.oauth_token.id)
    assert Portal.Repo.get_by(Portal.OAuthToken, id: ctx.other_oauth_token.id)
  end

  test "allowing more contexts keeps the provider's sessions", %{data: data} = ctx do
    old = Map.put(data, "context", "portal_only")
    assert :ok = on_update(1, old, %{old | "context" => "clients_and_portal"})

    assert_signed_in(ctx)
  end

  test "enabling a domain keeps the provider's sessions", %{data: data} = ctx do
    assert :ok =
             on_update(1, data, %{
               data
               | "workspace_domains" => ["a.example", "b.example", "c.example"]
             })

    assert Portal.Repo.get_by(Portal.DeviceToken, id: ctx.token.id)
    assert Portal.Repo.get_by(Portal.PortalSession, id: ctx.session.id)
    assert Portal.Repo.get_by(Portal.OAuthToken, id: ctx.oauth_token.id)
  end

  test "other updates keep the provider's sessions", %{data: data} = ctx do
    assert :ok = on_update(1, data, Map.put(data, "name", "Renamed"))

    email = %{
      "id" => data["id"],
      "account_id" => data["account_id"],
      "is_disabled" => false,
      "name" => "Email"
    }

    assert :ok = on_update(1, email, %{email | "name" => "Renamed"})

    assert Portal.Repo.get_by(Portal.DeviceToken, id: ctx.token.id)
    assert Portal.Repo.get_by(Portal.PortalSession, id: ctx.session.id)
    assert Portal.Repo.get_by(Portal.OAuthToken, id: ctx.oauth_token.id)
  end

  test "deleting the provider deletes its OAuth tokens", ctx do
    Portal.AuthProvider
    |> Portal.Repo.get_by!(account_id: ctx.data["account_id"], id: ctx.data["id"])
    |> Portal.Repo.delete!()

    refute Portal.Repo.get_by(Portal.OAuthToken, id: ctx.oauth_token.id)
    assert Portal.Repo.get_by(Portal.OAuthToken, id: ctx.other_oauth_token.id)
  end

  defp assert_signed_out(ctx) do
    refute Portal.Repo.get_by(Portal.DeviceToken, id: ctx.token.id)
    refute Portal.Repo.get_by(Portal.PortalSession, id: ctx.session.id)
    refute Portal.Repo.get_by(Portal.OAuthToken, id: ctx.oauth_token.id)
    assert Portal.Repo.get_by(Portal.OAuthToken, id: ctx.other_oauth_token.id)
  end

  defp assert_signed_in(ctx) do
    assert Portal.Repo.get_by(Portal.DeviceToken, id: ctx.token.id)
    assert Portal.Repo.get_by(Portal.PortalSession, id: ctx.session.id)
    assert Portal.Repo.get_by(Portal.OAuthToken, id: ctx.oauth_token.id)
  end
end
