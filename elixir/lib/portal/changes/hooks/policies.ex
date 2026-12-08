defmodule Portal.Changes.Hooks.Policies do
  @behaviour Portal.Changes.Hooks
  alias Portal.{Changes.Change, Policy, PubSub}
  alias __MODULE__.Database
  import Portal.SchemaHelpers

  @impl true
  def on_insert(lsn, data) do
    policy = struct_from_params(Policy, data)
    change = %Change{lsn: lsn, op: :insert, struct: policy}

    PubSub.Changes.broadcast(policy.account_id, :policies, change)
  end

  @impl true

  # Disable - process as delete
  def on_update(lsn, %{"is_disabled" => false} = old_data, %{"is_disabled" => true}) do
    # TODO: Potentially revisit whether this should be handled here
    #       or handled closer to where the PubSub message is received.
    policy = struct_from_params(Policy, old_data)
    Database.delete_policy_authorizations_for_policy(policy)

    on_delete(lsn, old_data)
  end

  # Enable - process as insert
  def on_update(lsn, %{"is_disabled" => true}, %{"is_disabled" => false} = data) do
    on_insert(lsn, data)
  end

  # Group was deleted - process as delete
  def on_update(lsn, %{"group_id" => group_id} = old_data, %{"group_id" => nil} = _data)
      when not is_nil(group_id) do
    on_delete(lsn, old_data)
  end

  # Group was reconnected - process as insert
  def on_update(
        lsn,
        %{"group_id" => nil} = _old_data,
        %{"group_id" => group_id, "is_disabled" => false} = data
      )
      when not is_nil(group_id) do
    on_insert(lsn, data)
  end

  # Regular update
  def on_update(lsn, old_data, data) do
    old_policy = struct_from_params(Policy, old_data)
    policy = struct_from_params(Policy, data)
    change = %Change{lsn: lsn, op: :update, old_struct: old_policy, struct: policy}

    # Breaking updates
    # This is a special case - we need to delete related policy_authorizations because connectivity has changed
    # The Gateway PID will receive policy_authorization deletion messages and process them to potentially reject
    # access. The client PID (if connected) will toggle the resource deleted/created.
    #
    # A flow_log_uploads_enabled flip is breaking too, but for a different
    # reason: ingest tokens snapshot the flag at authorization time and cannot
    # be revoked, so the only way to apply the new value is to expire the
    # policy's authorizations and let clients re-create their flows with
    # freshly minted tokens.
    if old_policy.conditions != policy.conditions or
         old_policy.postures != policy.postures or
         old_policy.device_trust != policy.device_trust or
         old_policy.trust_anchor_ids != policy.trust_anchor_ids or
         old_policy.group_id != policy.group_id or
         old_policy.resource_id != policy.resource_id or
         old_policy.flow_log_uploads_enabled != policy.flow_log_uploads_enabled do
      Database.delete_policy_authorizations_for_policy(old_policy)
    end

    PubSub.Changes.broadcast(policy.account_id, :policies, change)
  end

  @impl true
  def on_delete(lsn, old_data) do
    policy = struct_from_params(Policy, old_data)
    change = %Change{lsn: lsn, op: :delete, old_struct: policy}

    PubSub.Changes.broadcast(policy.account_id, :policies, change)
  end

  defmodule Database do
    import Ecto.Query
    alias Portal.{Safe, Policy, PolicyAuthorization}

    def delete_policy_authorizations_for_policy(%Policy{} = policy) do
      from(f in PolicyAuthorization, as: :policy_authorizations)
      |> where([policy_authorizations: f], f.account_id == ^policy.account_id)
      |> where([policy_authorizations: f], f.policy_id == ^policy.id)
      |> Safe.unscoped()
      |> Safe.delete_all()
    end
  end
end
