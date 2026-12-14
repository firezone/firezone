defmodule Portal.Repo.Migrations.AddLabelDevicesToMetricsRules do
  use Ecto.Migration

  def up do
    execute("SET LOCAL lock_timeout TO '2s'")

    alter table(:metrics_rules) do
      add_if_not_exists(:label_devices, :boolean, null: false, default: false)
    end

    execute("UPDATE metrics_rules SET label_devices = true WHERE match ?| array['actor_id', 'device_id']")
  end

  def down do
    execute("SET LOCAL lock_timeout TO '2s'")

    alter table(:metrics_rules) do
      remove_if_exists(:label_devices, :boolean)
    end
  end
end
