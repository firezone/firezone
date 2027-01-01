defmodule Portal.Repo.Migrations.RenamePoliciesDeviceTrustValues do
  use Ecto.Migration

  def up do
    execute("SET LOCAL lock_timeout TO '2s'")
    execute("ALTER TABLE policies ALTER COLUMN device_trust SET DEFAULT 'off'")
    execute("UPDATE policies SET device_trust = 'off' WHERE device_trust = 'none'")
    execute("UPDATE policies SET device_trust = 'selected' WHERE device_trust = 'organization'")
  end

  def down do
    execute("SET LOCAL lock_timeout TO '2s'")
    execute("ALTER TABLE policies ALTER COLUMN device_trust SET DEFAULT 'none'")
    execute("UPDATE policies SET device_trust = 'none' WHERE device_trust = 'off'")
    execute("UPDATE policies SET device_trust = 'organization' WHERE device_trust = 'selected'")
  end
end
