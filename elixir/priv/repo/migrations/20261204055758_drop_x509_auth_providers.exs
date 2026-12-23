defmodule Portal.Repo.Migrations.DropX509AuthProviders do
  use Ecto.Migration

  def up do
    execute("DELETE FROM auth_providers WHERE type = 'x509'")

    drop_if_exists(table(:x509_auth_providers))

    drop_if_exists(
      index(:auth_providers, [:account_id], name: :auth_providers_account_id_x509_index)
    )

    drop_if_exists(constraint(:auth_providers, :type_must_be_valid))

    create(
      constraint(:auth_providers, :type_must_be_valid,
        check: "type IN ('google', 'github', 'entra', 'okta', 'email_otp', 'oidc', 'userpass')"
      )
    )
  end

  def down do
    drop_if_exists(constraint(:auth_providers, :type_must_be_valid))

    create(
      constraint(:auth_providers, :type_must_be_valid,
        check:
          "type IN ('google', 'github', 'entra', 'okta', 'email_otp', 'oidc', 'userpass', 'x509')"
      )
    )
  end
end
