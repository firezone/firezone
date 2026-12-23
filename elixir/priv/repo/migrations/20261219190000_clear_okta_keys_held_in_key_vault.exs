defmodule Portal.Repo.Migrations.ClearOktaKeysHeldInKeyVault do
  use Ecto.Migration

  def up do
    # A directory with a key_id signs in the vault and never reads its private key, so the copy
    # in this table is only a liability.
    execute("UPDATE okta_directories SET private_key_jwk = NULL WHERE key_id IS NOT NULL")
    execute("ALTER TABLE okta_directories VALIDATE CONSTRAINT key_id_or_private_key_jwk")
  end

  # The private keys cannot be restored, and nothing needs them to be.
  def down, do: :ok
end
