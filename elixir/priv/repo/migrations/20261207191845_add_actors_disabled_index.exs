defmodule Portal.Repo.Migrations.AddActorsDisabledIndex do
  use Ecto.Migration

  @disable_ddl_transaction true

  # Lets the policy authorization sweep start from the disabled actors instead of
  # scanning every actor.
  def change do
    create_if_not_exists(
      index(:actors, [:account_id, :id],
        where: "is_disabled",
        name: :actors_disabled_index,
        concurrently: true
      )
    )
  end
end
