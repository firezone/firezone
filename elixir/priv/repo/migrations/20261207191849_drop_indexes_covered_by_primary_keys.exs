defmodule Portal.Repo.Migrations.DropIndexesCoveredByPrimaryKeys do
  use Ecto.Migration

  @disable_ddl_transaction true

  # Both tables have primary keys on (account_id, id), which already serve lookups by
  # account_id alone.
  def up do
    drop_if_exists(
      index(:actors, [:account_id], name: :actors_account_id_index, concurrently: true)
    )

    drop_if_exists(
      index(:groups, [:account_id], name: :groups_account_id_index, concurrently: true)
    )
  end

  def down do
    create_if_not_exists(
      index(:actors, [:account_id], name: :actors_account_id_index, concurrently: true)
    )

    create_if_not_exists(
      index(:groups, [:account_id], name: :groups_account_id_index, concurrently: true)
    )
  end
end
