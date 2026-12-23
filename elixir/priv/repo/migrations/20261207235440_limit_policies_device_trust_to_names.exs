defmodule Portal.Repo.Migrations.LimitPoliciesDeviceTrustToNames do
  use Ecto.Migration

  # Nodes of the previous release could still write the replaced strings while it deployed.
  def up do
    execute("SET LOCAL lock_timeout TO '2s'")
    execute("UPDATE policies SET device_trust = 'off' WHERE device_trust = 'none'")
    execute("UPDATE policies SET device_trust = 'selected' WHERE device_trust = 'organization'")
    execute("ALTER TABLE policies DROP CONSTRAINT IF EXISTS policies_device_trust_check")

    create(
      constraint(:policies, :policies_device_trust_check,
        check: "device_trust IN ('off', 'any', 'selected')"
      )
    )
  end

  def down do
    execute("SET LOCAL lock_timeout TO '2s'")
    execute("ALTER TABLE policies DROP CONSTRAINT IF EXISTS policies_device_trust_check")

    create(
      constraint(:policies, :policies_device_trust_check,
        check: "device_trust IN ('none', 'off', 'any', 'organization', 'selected')"
      )
    )
  end
end
