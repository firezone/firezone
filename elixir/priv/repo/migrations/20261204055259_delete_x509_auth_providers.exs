defmodule Portal.Repo.Migrations.DeleteX509AuthProviders do
  use Ecto.Migration

  def up do
    execute("DELETE FROM auth_providers WHERE type = 'x509'")
    execute("DELETE FROM features WHERE feature = 'x509_auth'")
  end

  def down, do: :ok
end
