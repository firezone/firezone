defmodule Portal.Repo.Migrations.CreateComponentReleases do
  use Ecto.Migration

  def change do
    create_if_not_exists table(:component_releases, primary_key: false) do
      add(:channel, :string, null: false, primary_key: true)
      add(:component, :string, null: false)
      add(:version, :string, null: false)
      add(:available_since, :timestamptz, null: false)

      timestamps()
    end
  end
end
