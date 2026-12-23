defmodule Portal.Repo.Migrations.AddPoliciesTrustAnchorIds do
  use Ecto.Migration

  # A policy that required the organization's certificates now names the anchors it accepts,
  # so each one gets every anchor its account has today. The check allows the names next to the
  # strings they replace, so the rows can move to the names in a later deploy.
  def up do
    execute("SET LOCAL lock_timeout TO '2s'")

    alter table(:policies) do
      add_if_not_exists(:trust_anchor_ids, {:array, :binary_id}, null: false, default: [])
    end

    execute("ALTER TABLE policies DROP CONSTRAINT IF EXISTS policies_device_trust_check")

    create(
      constraint(:policies, :policies_device_trust_check,
        check: "device_trust IN ('none', 'off', 'any', 'organization', 'selected')"
      )
    )

    execute("""
    UPDATE policies p
    SET trust_anchor_ids = ARRAY(
      SELECT t.id FROM trust_anchors t
      WHERE t.account_id = p.account_id AND NOT t.system
      ORDER BY t.inserted_at
    )
    WHERE p.device_trust = 'organization' AND p.trust_anchor_ids = '{}'
    """)
  end

  def down do
    execute("SET LOCAL lock_timeout TO '2s'")
    execute("UPDATE policies SET device_trust = 'none' WHERE device_trust = 'off'")

    execute(
      "UPDATE policies SET device_trust = 'organization' WHERE device_trust IN ('any', 'selected')"
    )

    execute("ALTER TABLE policies DROP CONSTRAINT IF EXISTS policies_device_trust_check")

    create(
      constraint(:policies, :policies_device_trust_check,
        check: "device_trust IN ('none', 'organization')"
      )
    )

    alter table(:policies) do
      remove_if_exists(:trust_anchor_ids, {:array, :binary_id})
    end
  end
end
