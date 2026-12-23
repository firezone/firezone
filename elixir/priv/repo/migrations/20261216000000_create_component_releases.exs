defmodule Portal.Repo.Migrations.CreateComponentReleases do
  use Ecto.Migration

  def change do
    create_if_not_exists table(:component_releases, primary_key: false) do
      add(:component, :string, null: false, primary_key: true)
      add(:version, :string, null: false, primary_key: true)
      add(:available_since, :timestamptz, null: false)

      timestamps()
    end
  end
end
