defmodule Portal.Repo.Migrations.AddAutoUpgradeEnabledToDevices do
  use Ecto.Migration

  def change do
    alter table(:devices) do
      add(:auto_upgrade_enabled, :boolean, null: false, default: false)
    end
  end
end
