defmodule Portal.Repo.Migrations.AddKeyIdToOktaDirectories do
  use Ecto.Migration

  def change do
    alter table(:okta_directories) do
      add(:key_id, :text)
    end

    # Not validated against existing rows: directories made before this have a private key, and
    # the constraint only needs to hold for what is written from here on.
    create(
      constraint(:okta_directories, :key_id_or_private_key_jwk,
        check: "num_nonnulls(key_id, private_key_jwk) >= 1",
        validate: false
      )
    )
  end
end
