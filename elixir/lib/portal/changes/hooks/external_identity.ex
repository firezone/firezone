defmodule Portal.Changes.Hooks.ExternalIdentities do
  @behaviour Portal.Changes.Hooks
  alias __MODULE__.Database

  @impl true
  def on_insert(_lsn, _data), do: :ok

  @impl true
  def on_update(_lsn, _old_data, _new_data), do: :ok

  @impl true
  def on_delete(_lsn, %{
        "account_id" => account_id,
        "issuer" => issuer,
        "actor_id" => actor_id
      }) do
    Database.delete_client_tokens(account_id, actor_id, issuer)
    Database.delete_portal_sessions(account_id, actor_id, issuer)
    Database.delete_oauth_credentials(account_id, actor_id, issuer)

    :ok
  end

  defmodule Database do
    alias Portal.DeviceToken
    alias Portal.OAuthAuthorizationCode
    alias Portal.OAuthToken
    alias Portal.PortalSession
    alias Portal.Safe
    import Ecto.Query

    def delete_client_tokens(account_id, actor_id, issuer) do
      auth_provider_ids = auth_provider_ids_for_issuer(issuer)

      from(t in DeviceToken,
        where:
          t.account_id == ^account_id and
            t.actor_id == ^actor_id and
            t.auth_provider_id in subquery(auth_provider_ids)
      )
      |> Safe.unscoped()
      |> Safe.delete_all()
    end

    def delete_portal_sessions(account_id, actor_id, issuer) do
      auth_provider_ids = auth_provider_ids_for_issuer(issuer)

      from(p in PortalSession,
        where:
          p.account_id == ^account_id and
            p.actor_id == ^actor_id and
            p.auth_provider_id in subquery(auth_provider_ids)
      )
      |> Safe.unscoped()
      |> Safe.delete_all()
    end

    def delete_oauth_credentials(account_id, actor_id, issuer) do
      auth_provider_ids = auth_provider_ids_for_issuer(issuer)

      for schema <- [OAuthAuthorizationCode, OAuthToken] do
        from(t in schema,
          where:
            t.account_id == ^account_id and
              t.actor_id == ^actor_id and
              t.auth_provider_id in subquery(auth_provider_ids)
        )
        |> Safe.unscoped()
        |> Safe.delete_all()
      end
    end

    defp auth_provider_ids_for_issuer(issuer) do
      from(g in Portal.Google.AuthProvider, where: g.issuer == ^issuer, select: g.id)
      |> union(
        ^from(gh in Portal.GitHub.AuthProvider, where: gh.issuer == ^issuer, select: gh.id)
      )
      |> union(^from(o in Portal.Okta.AuthProvider, where: o.issuer == ^issuer, select: o.id))
      |> union(
        ^from(e in Portal.Entra.AuthProvider,
          where:
            fragment(
              "? = ANY(SELECT 'https://login.microsoftonline.com/' || unnest(?)::text || '/v2.0')",
              ^issuer,
              e.tenant_ids
            ),
          select: e.id
        )
      )
      |> union(
        ^from(oidc in Portal.OIDC.AuthProvider, where: oidc.issuer == ^issuer, select: oidc.id)
      )
    end
  end
end
