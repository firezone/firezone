defmodule Portal.Okta.DirectoryTest do
  use Portal.DataCase, async: true

  import Ecto.Changeset
  import Portal.OktaDirectoryFixtures

  alias Portal.Okta.Directory

  defp build_changeset(attrs) do
    %Directory{}
    |> cast(attrs, [
      :name,
      :okta_domain,
      :client_id,
      :private_key_jwk,
      :key_id,
      :kid,
      :is_verified
    ])
    |> Directory.changeset()
  end

  describe "changeset/1 basic validations" do
    test "rejects private IP addresses used as the Okta API host" do
      changeset = build_changeset(%{okta_domain: "169.254.169.254"})

      assert "must not be a private or reserved IP address" in errors_on(changeset).okta_domain
    end

    test "rejects invalid Okta API hosts" do
      changeset = build_changeset(%{okta_domain: "not a valid host"})

      assert "not a valid host is not a valid FQDN" in errors_on(changeset).okta_domain
    end

    test "inserts okta_domain at maximum length" do
      dir = okta_directory_fixture(okta_domain: String.duplicate("a", 255))
      assert String.length(dir.okta_domain) == 255
    end

    test "rejects okta_domain exceeding maximum length" do
      changeset = build_changeset(%{okta_domain: String.duplicate("a", 256)})
      assert %{okta_domain: ["should be at most 255 character(s)"]} = errors_on(changeset)
    end

    test "inserts name at maximum length" do
      dir = okta_directory_fixture(name: String.duplicate("a", 255))
      assert String.length(dir.name) == 255
    end

    test "rejects name exceeding maximum length" do
      changeset = build_changeset(%{name: String.duplicate("a", 256)})
      assert %{name: ["should be at most 255 character(s)"]} = errors_on(changeset)
    end
  end

  describe "changeset/1 key" do
    @attrs %{
      name: "Okta",
      okta_domain: "example.okta.com",
      client_id: "client",
      kid: "kid",
      is_verified: false
    }

    test "accepts a key in the database" do
      changeset = build_changeset(Map.put(@attrs, :private_key_jwk, %{"kty" => "RSA"}))

      refute Map.has_key?(errors_on(changeset), :private_key_jwk)
    end

    test "accepts a key in the vault alone" do
      changeset = build_changeset(Map.put(@attrs, :key_id, "https://vault.test/keys/okta-1/v1"))

      assert errors_on(changeset) == %{}
    end

    test "rejects a directory with no key at all" do
      changeset = build_changeset(@attrs)

      assert "can't be blank" in errors_on(changeset).private_key_jwk
    end
  end
end
