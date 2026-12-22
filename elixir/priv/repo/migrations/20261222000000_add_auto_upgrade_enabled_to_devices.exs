defmodule Portal.Repo.Migrations.AddAutoUpgradeEnabledToDevices do
  use Ecto.Migration

  def up do
    execute("SET LOCAL lock_timeout TO '2s'")

    alter table(:devices) do
      add(:auto_upgrade_enabled, :boolean, null: false, default: false)
    end
  end

  def down do
    execute("SET LOCAL lock_timeout TO '2s'")

    alter table(:devices) do
      remove(:auto_upgrade_enabled)
    end
  end
end
