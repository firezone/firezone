defmodule Portal.Entra.AuthProviderTest do
  use Portal.DataCase, async: true

  import Portal.AccountFixtures
  import Portal.AuthProviderFixtures

  alias Portal.Entra.AuthProvider

  describe "changeset/1" do
    setup do
      account = account_fixture()

      %{account: account}
    end

    test "validates required fields", %{account: account} do
      changeset =
        %AuthProvider{account_id: account.id}
        |> Ecto.Changeset.cast(%{}, [:name, :context, :tenant_ids, :is_verified])
        |> AuthProvider.changeset()

      refute changeset.valid?
      # name and context have defaults, so they won't be blank
      # At least one verified tenant is required
      assert "can't be blank" in errors_on(changeset).tenant_ids
      # is_verified must be explicitly accepted (true)
      assert "must be accepted" in errors_on(changeset).is_verified
    end

    test "validates is_verified must be true", %{account: account} do
      changeset =
        %AuthProvider{account_id: account.id}
        |> Ecto.Changeset.cast(
          %{
            name: "Test Entra",
            context: :clients_and_portal,
            tenant_ids: ["d2b51d74-45ab-481d-87c5-6ad746469ae4"],
            is_verified: false
          },
          [:name, :context, :tenant_ids, :is_verified]
        )
        |> AuthProvider.changeset()

      refute changeset.valid?
      assert "must be accepted" in errors_on(changeset).is_verified
    end

    test "requires at least one tenant ID", %{account: account} do
      for tenant_ids <- [[], nil] do
        changeset =
          %AuthProvider{account_id: account.id}
          |> Ecto.Changeset.cast(%{tenant_ids: tenant_ids, is_verified: true}, [
            :tenant_ids,
            :is_verified
          ])
          |> AuthProvider.changeset()

        refute changeset.valid?
        assert errors_on(changeset).tenant_ids != []
      end
    end

    test "persists multiple tenant IDs and removes duplicates", %{account: account} do
      first = Ecto.UUID.generate()
      second = Ecto.UUID.generate()

      provider =
        entra_provider_fixture(account: account)
        |> Ecto.Changeset.cast(%{tenant_ids: [first, second, first], is_verified: true}, [
          :tenant_ids,
          :is_verified
        ])
        |> AuthProvider.changeset()
        |> Repo.update!()

      assert Repo.reload!(provider).tenant_ids == [first, second]
    end

    test "requires the sign-in tenant to be a verified tenant", %{account: account} do
      verified = Ecto.UUID.generate()
      provider = entra_provider_fixture(account: account, tenant_ids: [verified])

      changeset =
        provider
        |> Ecto.Changeset.cast(%{sign_in_tenant_id: Ecto.UUID.generate(), is_verified: true}, [
          :sign_in_tenant_id,
          :is_verified
        ])
        |> AuthProvider.changeset()

      assert "must be a verified tenant" in errors_on(changeset).sign_in_tenant_id

      provider =
        provider
        |> Ecto.Changeset.cast(%{sign_in_tenant_id: verified, is_verified: true}, [
          :sign_in_tenant_id,
          :is_verified
        ])
        |> AuthProvider.changeset()
        |> Repo.update!()

      assert Repo.reload!(provider).sign_in_tenant_id == verified
    end

    test "rejects a sign-in tenant that is not verified in the database", %{account: account} do
      provider = entra_provider_fixture(account: account)

      assert_raise Ecto.ConstraintError, ~r/sign_in_tenant_id_must_be_verified/, fn ->
        provider
        |> Ecto.Changeset.change(sign_in_tenant_id: Ecto.UUID.generate())
        |> Repo.update()
      end
    end

    test "validates portal_session_lifetime_secs range", %{account: account} do
      # Test below minimum (< 300)
      changeset =
        %AuthProvider{account_id: account.id}
        |> Ecto.Changeset.cast(
          %{
            name: "Test Entra",
            context: :portal_only,
            tenant_ids: ["d2b51d74-45ab-481d-87c5-6ad746469ae4"],
            is_verified: true,
            portal_session_lifetime_secs: 299
          },
          [:name, :context, :tenant_ids, :is_verified, :portal_session_lifetime_secs]
        )
        |> AuthProvider.changeset()

      refute changeset.valid?

      assert "must be greater than or equal to 300" in errors_on(changeset).portal_session_lifetime_secs

      # Test above maximum (> 86400)
      changeset =
        %AuthProvider{account_id: account.id}
        |> Ecto.Changeset.cast(
          %{
            name: "Test Entra",
            context: :portal_only,
            tenant_ids: ["d2b51d74-45ab-481d-87c5-6ad746469ae4"],
            is_verified: true,
            portal_session_lifetime_secs: 86_401
          },
          [:name, :context, :tenant_ids, :is_verified, :portal_session_lifetime_secs]
        )
        |> AuthProvider.changeset()

      refute changeset.valid?

      assert "must be less than or equal to 86400" in errors_on(changeset).portal_session_lifetime_secs
    end

    test "validates client_session_lifetime_secs range", %{account: account} do
      # Test below minimum (< 3600)
      changeset =
        %AuthProvider{account_id: account.id}
        |> Ecto.Changeset.cast(
          %{
            name: "Test Entra",
            context: :clients_only,
            tenant_ids: ["d2b51d74-45ab-481d-87c5-6ad746469ae4"],
            is_verified: true,
            client_session_lifetime_secs: 3599
          },
          [:name, :context, :tenant_ids, :is_verified, :client_session_lifetime_secs]
        )
        |> AuthProvider.changeset()

      refute changeset.valid?

      assert "must be greater than or equal to 3600" in errors_on(changeset).client_session_lifetime_secs

      # Test above maximum (> 7776000)
      changeset =
        %AuthProvider{account_id: account.id}
        |> Ecto.Changeset.cast(
          %{
            name: "Test Entra",
            context: :clients_only,
            tenant_ids: ["d2b51d74-45ab-481d-87c5-6ad746469ae4"],
            is_verified: true,
            client_session_lifetime_secs: 7_776_001
          },
          [:name, :context, :tenant_ids, :is_verified, :client_session_lifetime_secs]
        )
        |> AuthProvider.changeset()

      refute changeset.valid?

      assert "must be less than or equal to 7776000" in errors_on(changeset).client_session_lifetime_secs
    end

    test "validates context enum values", %{account: account} do
      valid_contexts = [:clients_and_portal, :clients_only, :portal_only]

      for context <- valid_contexts do
        changeset =
          %AuthProvider{account_id: account.id}
          |> Ecto.Changeset.cast(
            %{
              name: "Test Entra",
              context: context,
              tenant_ids: ["d2b51d74-45ab-481d-87c5-6ad746469ae4"],
              is_verified: true
            },
            [:name, :context, :tenant_ids, :is_verified]
          )
          |> AuthProvider.changeset()

        assert changeset.valid?, "Expected context #{context} to be valid"
      end

      # Test invalid context
      changeset =
        %AuthProvider{account_id: account.id}
        |> Ecto.Changeset.cast(
          %{
            name: "Test Entra",
            context: :invalid_context,
            tenant_ids: ["d2b51d74-45ab-481d-87c5-6ad746469ae4"],
            is_verified: true
          },
          [:name, :context, :tenant_ids, :is_verified]
        )
        |> AuthProvider.changeset()

      refute changeset.valid?
      assert "is invalid" in errors_on(changeset).context
    end

    test "accepts valid changeset with all required fields", %{account: account} do
      changeset =
        %AuthProvider{account_id: account.id}
        |> Ecto.Changeset.cast(
          %{
            name: "Test Entra",
            context: :clients_and_portal,
            tenant_ids: ["d2b51d74-45ab-481d-87c5-6ad746469ae4"],
            is_verified: true,
            portal_session_lifetime_secs: 28_800,
            client_session_lifetime_secs: 604_800
          },
          [
            :name,
            :context,
            :tenant_ids,
            :is_verified,
            :portal_session_lifetime_secs,
            :client_session_lifetime_secs
          ]
        )
        |> AuthProvider.changeset()

      assert changeset.valid?
    end

    test "sets default values", %{account: account} do
      changeset =
        %AuthProvider{account_id: account.id}
        |> Ecto.Changeset.cast(
          %{
            tenant_ids: ["d2b51d74-45ab-481d-87c5-6ad746469ae4"],
            is_verified: true
          },
          [:tenant_ids, :is_verified]
        )
        |> AuthProvider.changeset()

      # Default values from schema
      assert Ecto.Changeset.get_field(changeset, :name) == "Entra"
      assert Ecto.Changeset.get_field(changeset, :context) == :clients_and_portal
      assert Ecto.Changeset.get_field(changeset, :is_verified) == true
    end
  end

  describe "changeset/1 tenant ID validation" do
    test "rejects values that are not tenant UUIDs" do
      for tenant_ids <- [
            ["test-tenant"],
            ["http://169.254.169.254"],
            "d2b51d74-45ab-481d-87c5-6ad746469ae4"
          ] do
        changeset =
          %AuthProvider{}
          |> Ecto.Changeset.cast(%{tenant_ids: tenant_ids, is_verified: true}, [
            :tenant_ids,
            :is_verified
          ])
          |> AuthProvider.changeset()

        refute changeset.valid?
        assert "is invalid" in errors_on(changeset).tenant_ids
      end
    end
  end

  describe "default_portal_session_lifetime_secs/0" do
    test "returns the default portal session lifetime" do
      assert AuthProvider.default_portal_session_lifetime_secs() == 28_800
    end
  end

  describe "default_client_session_lifetime_secs/0" do
    test "returns the default client session lifetime" do
      assert AuthProvider.default_client_session_lifetime_secs() == 604_800
    end
  end
end
