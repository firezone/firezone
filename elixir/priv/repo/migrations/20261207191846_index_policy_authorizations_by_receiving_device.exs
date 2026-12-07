defmodule Portal.Repo.Migrations.IndexPolicyAuthorizationsByReceivingDevice do
  use Ecto.Migration

  @disable_ddl_transaction true

  # Gateways load the unexpired authorizations they receive, newest expiry first. The new
  # index serves that lookup and the receiving device foreign key, so the single-column
  # receiving device index goes. Expiry cleanup only needs expires_at.
  def up do
    create_if_not_exists(
      index(:policy_authorizations, [:account_id, :receiving_device_id, :expires_at],
        name: :policy_authorizations_receiving_expires_at_index,
        concurrently: true
      )
    )

    create_if_not_exists(index(:policy_authorizations, [:expires_at], concurrently: true))

    drop_if_exists(
      index(:policy_authorizations, [:receiving_device_id],
        name: :policy_authorizations_receiving_device_id_index,
        concurrently: true
      )
    )

    drop_if_exists(
      index(:policy_authorizations, [:expires_at, :account_id, :receiving_device_id],
        name: :policy_authorizations_expires_at_account_id_gateway_id_index,
        concurrently: true
      )
    )
  end

  def down do
    create_if_not_exists(
      index(:policy_authorizations, [:expires_at, :account_id, :receiving_device_id],
        name: :policy_authorizations_expires_at_account_id_gateway_id_index,
        concurrently: true
      )
    )

    create_if_not_exists(
      index(:policy_authorizations, [:receiving_device_id],
        name: :policy_authorizations_receiving_device_id_index,
        where: "receiving_device_id IS NOT NULL",
        concurrently: true
      )
    )

    drop_if_exists(index(:policy_authorizations, [:expires_at], concurrently: true))

    drop_if_exists(
      index(:policy_authorizations, [:account_id, :receiving_device_id, :expires_at],
        name: :policy_authorizations_receiving_expires_at_index,
        concurrently: true
      )
    )
  end
end
