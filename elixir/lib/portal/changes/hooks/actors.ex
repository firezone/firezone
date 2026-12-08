defmodule Portal.Changes.Hooks.Actors do
  @behaviour Portal.Changes.Hooks
  alias Portal.{Changes.Change, PubSub}
  alias __MODULE__.Database
  import Portal.SchemaHelpers

  @impl true
  def on_insert(lsn, data) do
    actor = struct_from_params(Portal.Actor, data)
    change = %Change{lsn: lsn, op: :insert, struct: actor}
    PubSub.Changes.broadcast(actor.account_id, :actors, change)
  end

  @impl true
  def on_update(lsn, old_data, data) do
    :ok = handle_update_side_effects(old_data, data)
    :ok = handle_password_change(old_data, data)
    :ok = handle_email_change(old_data, data)

    old_actor = struct_from_params(Portal.Actor, old_data)
    actor = struct_from_params(Portal.Actor, data)
    change = %Change{lsn: lsn, op: :update, old_struct: old_actor, struct: actor}
    PubSub.Changes.broadcast(actor.account_id, :actors, change)
  end

  @impl true
  def on_delete(lsn, old_data) do
    actor = struct_from_params(Portal.Actor, old_data)
    change = %Change{lsn: lsn, op: :delete, old_struct: actor}
    PubSub.Changes.broadcast(actor.account_id, :actors, change)
  end

  # Client tokens are kept: a disabled actor cannot use them, and its clients
  # connect again when the actor is enabled. Deleting its policy authorizations
  # makes Gateways reject the access they hold.
  defp handle_update_side_effects(
         %{
           "is_disabled" => false,
           "account_id" => account_id,
           "id" => actor_id
         },
         %{"is_disabled" => true}
       ) do
    Database.delete_portal_sessions_for_actor(account_id, actor_id)
    Database.delete_oauth_grants_for_actor(account_id, actor_id)
    Database.delete_policy_authorizations_for_actor(account_id, actor_id)

    :ok
  end

  # Delete portal_sessions and OAuth grants when an account_admin_user loses
  # the admin role. Only an admin can grant an MCP client access, so the grant
  # and every token issued under it go with the role.
  defp handle_update_side_effects(
         %{"type" => "account_admin_user"},
         %{
           "type" => type,
           "account_id" => account_id,
           "id" => actor_id
         }
       )
       when type != "account_admin_user" do
    Database.delete_portal_sessions_for_actor(account_id, actor_id)
    Database.delete_oauth_grants_for_actor(account_id, actor_id)

    :ok
  end

  defp handle_update_side_effects(_old_data, _new_data), do: :ok

  defp handle_password_change(
         %{"password_hash" => old_password_hash},
         %{
           "password_hash" => password_hash,
           "account_id" => account_id,
           "id" => actor_id
         }
       )
       when old_password_hash != password_hash do
    Database.delete_client_tokens_for_actor(account_id, actor_id)
    Database.delete_portal_sessions_for_actor(account_id, actor_id)
    Database.delete_oauth_grants_for_actor(account_id, actor_id)

    :ok
  end

  defp handle_password_change(_old_data, _new_data), do: :ok

  defp handle_email_change(
         %{"email" => old_email},
         %{"email" => email, "account_id" => account_id, "id" => actor_id}
       )
       when old_email != email do
    Database.delete_oauth_grants_for_actor(account_id, actor_id)

    :ok
  end

  defp handle_email_change(_old_data, _new_data), do: :ok

  defmodule Database do
    alias Portal.DeviceToken
    alias Portal.OAuthGrant
    alias Portal.PolicyAuthorization
    alias Portal.PortalSession
    alias Portal.Safe
    import Ecto.Query

    def delete_client_tokens_for_actor(account_id, actor_id) do
      from(t in DeviceToken,
        where: t.account_id == ^account_id and t.actor_id == ^actor_id
      )
      |> Safe.unscoped()
      |> Safe.delete_all()
    end

    def delete_portal_sessions_for_actor(account_id, actor_id) do
      from(p in PortalSession,
        where: p.account_id == ^account_id and p.actor_id == ^actor_id
      )
      |> Safe.unscoped()
      |> Safe.delete_all()
    end

    # Authorization codes and tokens cascade with their grant.
    def delete_oauth_grants_for_actor(account_id, actor_id) do
      from(g in OAuthGrant,
        where: g.account_id == ^account_id and g.actor_id == ^actor_id
      )
      |> Safe.unscoped()
      |> Safe.delete_all()
    end

    def delete_policy_authorizations_for_actor(account_id, actor_id) do
      token_ids =
        from(t in DeviceToken,
          where: t.account_id == ^account_id and t.actor_id == ^actor_id,
          select: t.id
        )

      from(pa in PolicyAuthorization,
        where: pa.account_id == ^account_id and pa.token_id in subquery(token_ids)
      )
      |> Safe.unscoped()
      |> Safe.delete_all()
    end
  end
end
