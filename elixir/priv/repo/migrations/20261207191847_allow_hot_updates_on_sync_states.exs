defmodule Portal.Repo.Migrations.AllowHotUpdatesOnSyncStates do
  use Ecto.Migration

  @disable_ddl_transaction true

  @tables [:group_sync_states, :external_identity_sync_states, :membership_sync_states]

  # Every directory sync rewrites synced_at on each of these rows, and nothing looks them up
  # by synced_at alone. With no index on it and room left on each page, those rewrites are
  # heap-only (HOT) updates that write no index entries. Existing pages pick up the free
  # space as their rows are next updated and vacuumed.
  def up do
    for table <- @tables do
      drop_if_exists(index(table, [:synced_at], concurrently: true))
      execute("ALTER TABLE #{table} SET (fillfactor = 50)")
    end
  end

  def down do
    for table <- @tables do
      execute("ALTER TABLE #{table} RESET (fillfactor)")
      create_if_not_exists(index(table, [:synced_at], concurrently: true))
    end
  end
end
