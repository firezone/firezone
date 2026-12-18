defmodule Portal.Repo.Migrations.AddRolloutToComponentReleases do
  use Ecto.Migration

  def change do
    alter table(:component_releases) do
      add(:rollout_started_at, :timestamptz)
      add(:rollout_paused_at, :timestamptz)
    end
  end
end
