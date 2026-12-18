defmodule Portal.Changes.Hooks.AuthProviders do
  @behaviour Portal.Changes.Hooks
  alias __MODULE__.Database

  @impl true
  def on_insert(_lsn, _data), do: :ok

  @impl true
  def on_update(_lsn, old_data, %{"account_id" => account_id, "id" => provider_id} = data) do
    cond do
      narrowed?(old_data, data) ->
        Database.delete_client_tokens_for_provider(account_id, provider_id)
        Database.delete_portal_sessions_for_provider(account_id, provider_id)
        Database.delete_oauth_credentials_for_provider(account_id, provider_id)

      data["context"] == "portal_only" and old_data["context"] != "portal_only" ->
        Database.delete_client_tokens_for_provider(account_id, provider_id)

      data["context"] == "clients_only" and old_data["context"] != "clients_only" ->
        Database.delete_portal_sessions_for_provider(account_id, provider_id)
        Database.delete_oauth_credentials_for_provider(account_id, provider_id)

      true ->
        :ok
    end

    :ok
  end

  @impl true
  def on_delete(_lsn, _old_data), do: :ok

  defp narrowed?(old_data, data) do
    (old_data["is_disabled"] == false and data["is_disabled"] == true) or
      old_data["issuer"] != data["issuer"] or
      not subset?(old_data["tenant_ids"], data["tenant_ids"]) or
      google_narrowed?(google_scope(old_data), google_scope(data))
  end

  defp google_scope(%{"workspace_domains" => domains}) when is_list(domains),
    do: {:domains, domains}

  defp google_scope(%{"is_legacy_unrestricted" => true}), do: :unrestricted
  defp google_scope(%{"workspace_domains" => nil}), do: :personal
  defp google_scope(_data), do: nil

  defp google_narrowed?(scope, scope), do: false
  defp google_narrowed?(_old, :unrestricted), do: false
  defp google_narrowed?({:domains, old}, {:domains, new}), do: not subset?(old, new)
  defp google_narrowed?(_old, _new), do: true

  defp subset?(old, new), do: Enum.all?(old || [], &(&1 in (new || [])))

  defmodule Database do
    import Ecto.Query
    alias Portal.DeviceToken
    alias Portal.OAuthAuthorizationCode
    alias Portal.OAuthToken
    alias Portal.PortalSession
    alias Portal.Safe

    # Delete all GUI client tokens for a provider and disconnect their sockets
    # Service Account tokens do not have an auth provider set and will not be affected
    def delete_client_tokens_for_provider(account_id, provider_id) do
      # The DeviceTokens hook will handle disconnecting sockets
      from(t in DeviceToken,
        where: t.account_id == ^account_id and t.auth_provider_id == ^provider_id
      )
      |> Safe.unscoped()
      |> Safe.delete_all()
    end

    def delete_portal_sessions_for_provider(account_id, provider_id) do
      # The PortalSessions hook will handle disconnecting sockets
      from(p in PortalSession,
        where: p.account_id == ^account_id and p.auth_provider_id == ^provider_id
      )
      |> Safe.unscoped()
      |> Safe.delete_all()
    end

    def delete_oauth_credentials_for_provider(account_id, provider_id) do
      for schema <- [OAuthAuthorizationCode, OAuthToken] do
        from(t in schema,
          where: t.account_id == ^account_id and t.auth_provider_id == ^provider_id
        )
        |> Safe.unscoped()
        |> Safe.delete_all()
      end
    end
  end
end
