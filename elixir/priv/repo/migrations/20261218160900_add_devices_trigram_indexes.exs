defmodule Portal.Repo.Migrations.AddDevicesTrigramIndexes do
  use Ecto.Migration

  @disable_ddl_transaction true

  def change do
    create_if_not_exists(
      index(:devices, ["account_id", "immutable_unaccent(name) gin_trgm_ops"],
        using: "gin",
        name: :devices_account_name_trigram_idx,
        concurrently: true
      )
    )

    create_if_not_exists(
      index(:devices, ["account_id", "immutable_unaccent(slug) gin_trgm_ops"],
        using: "gin",
        name: :devices_account_slug_trigram_idx,
        concurrently: true
      )
    )
  end
end
