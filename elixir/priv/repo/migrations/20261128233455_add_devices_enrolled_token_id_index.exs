defmodule Portal.Repo.Migrations.AddDevicesEnrolledTokenIdIndex do
  use Ecto.Migration

  @disable_ddl_transaction true

  def up do
    create_if_not_exists(
      index(:devices, [:account_id, :enrolled_token_id],
        where: "enrolled_token_id IS NOT NULL",
        concurrently: true
      )
    )

    execute("ALTER TABLE devices VALIDATE CONSTRAINT devices_enrolled_token_id_fkey")

    execute(
      "ALTER TABLE device_tokens VALIDATE CONSTRAINT device_tokens_enrollment_limit_positive"
    )
  end

  def down do
    drop_if_exists(index(:devices, [:account_id, :enrolled_token_id], concurrently: true))
  end
end
