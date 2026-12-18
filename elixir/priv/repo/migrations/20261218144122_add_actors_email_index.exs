defmodule Portal.Repo.Migrations.AddActorsEmailIndex do
  use Ecto.Migration

  @disable_ddl_transaction true

  def change do
    create_if_not_exists(
      index(:actors, [:email],
        where: "email IS NOT NULL",
        name: :actors_email_index,
        concurrently: true
      )
    )
  end
end
