defmodule Portal.Repo.Migrations.DeleteP256DeviceCertificateAuthorities do
  use Ecto.Migration

  # Device CAs are now P-384. The P-256 CAs made before have issued nothing, and the backfill makes new ones.
  @p256_curve_oid "decode('06082a8648ce3d030107', 'hex')"

  def up do
    execute("""
    DELETE FROM trust_anchors t
    USING device_certificate_authorities ca
    WHERE t.account_id = ca.account_id
      AND t.system
      AND position(#{@p256_curve_oid} IN ca.certificate) > 0
    """)

    execute(
      "DELETE FROM device_certificate_authorities WHERE position(#{@p256_curve_oid} IN certificate) > 0"
    )
  end

  def down, do: :ok
end
