defmodule Portal.Repo.Migrations.AddTokenEnrollmentLimit do
  use Ecto.Migration

  # The constraints are added NOT VALID so both tables are locked only briefly. The next
  # migration validates them without blocking writes.
  def up do
    execute("SET LOCAL lock_timeout TO '2s'")

    alter table(:device_tokens) do
      add_if_not_exists(:enrollment_limit, :integer)
    end

    create(
      constraint(:device_tokens, :device_tokens_enrollment_limit_positive,
        check: "enrollment_limit IS NULL OR enrollment_limit > 0",
        validate: false
      )
    )

    alter table(:devices) do
      add_if_not_exists(:enrolled_token_id, :binary_id)
    end

    execute("""
    ALTER TABLE devices
      ADD CONSTRAINT devices_enrolled_token_id_fkey
        FOREIGN KEY (account_id, enrolled_token_id)
        REFERENCES device_tokens (account_id, id)
        ON DELETE SET NULL (enrolled_token_id)
        NOT VALID
    """)
  end

  def down do
    execute("SET LOCAL lock_timeout TO '2s'")

    alter table(:devices) do
      remove_if_exists(:enrolled_token_id, :binary_id)
    end

    drop_if_exists(constraint(:device_tokens, :device_tokens_enrollment_limit_positive))

    alter table(:device_tokens) do
      remove_if_exists(:enrollment_limit, :integer)
    end
  end
end
