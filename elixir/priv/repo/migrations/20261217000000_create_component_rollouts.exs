defmodule Portal.Repo.Migrations.CreateComponentRollouts do
  use Ecto.Migration

  def change do
    create table(:component_rollouts, primary_key: false) do
      add(:component, :string, null: false, primary_key: true)
      add(:version, :string, null: false, primary_key: true)
      add(:rollout_started_at, :timestamptz)
      add(:rollout_paused_at, :timestamptz)

      timestamps()
    end
  end
end
