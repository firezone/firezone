defmodule Portal.Entra.AuthProvider do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  @portal_session_lifetime_min 300
  @portal_session_lifetime_max 86_400
  @default_portal_session_lifetime_secs 28_800

  @client_session_lifetime_min 3_600
  @client_session_lifetime_max 7_776_000
  @default_client_session_lifetime_secs 604_800

  schema "entra_auth_providers" do
    # Allows setting the ID manually in changesets
    field :id, :binary_id, primary_key: true

    belongs_to :account, Portal.Account

    belongs_to :auth_provider, Portal.AuthProvider,
      foreign_key: :id,
      define_field: false

    field :tenant_ids, {:array, Ecto.UUID}
    field :sign_in_tenant_id, Ecto.UUID

    field :context, Ecto.Enum,
      values: ~w[clients_and_portal clients_only portal_only]a,
      default: :clients_and_portal

    field :client_session_lifetime_secs, :integer
    field :portal_session_lifetime_secs, :integer

    field :is_verified, :boolean, virtual: true, default: false

    field :is_disabled, :boolean, read_after_writes: true, default: false
    field :is_default, :boolean, read_after_writes: true, default: false

    field :name, :string, default: "Entra"
    field :email_claim, :string, default: "upn"

    timestamps()
  end

  def changeset(%Ecto.Changeset{} = changeset) do
    changeset
    |> validate_required([:name, :context, :tenant_ids, :is_verified])
    |> validate_acceptance(:is_verified)
    |> update_change(:tenant_ids, &Enum.uniq/1)
    |> validate_length(:tenant_ids, min: 1)
    |> check_constraint(:tenant_ids, name: :tenant_ids_must_not_be_empty)
    |> exclusion_constraint(:tenant_ids,
      name: :entra_auth_providers_tenant_ids_excl,
      message:
        "A tenant is already verified on another Entra authentication provider in this account."
    )
    |> validate_sign_in_tenant_id()
    |> check_constraint(:sign_in_tenant_id,
      name: :sign_in_tenant_id_must_be_verified,
      message: "must be a verified tenant"
    )
    |> validate_number(:portal_session_lifetime_secs,
      greater_than_or_equal_to: @portal_session_lifetime_min,
      less_than_or_equal_to: @portal_session_lifetime_max
    )
    |> validate_number(:client_session_lifetime_secs,
      greater_than_or_equal_to: @client_session_lifetime_min,
      less_than_or_equal_to: @client_session_lifetime_max
    )
    |> assoc_constraint(:account)
    |> assoc_constraint(:auth_provider)
    |> unique_constraint(:name,
      name: :entra_auth_providers_account_id_name_index,
      message: "An Entra authentication provider with this name already exists."
    )
    |> validate_inclusion(:email_claim, ~w[email upn preferred_username])
    |> check_constraint(:context, name: :context_must_be_valid)
  end

  def default_portal_session_lifetime_secs, do: @default_portal_session_lifetime_secs
  def default_client_session_lifetime_secs, do: @default_client_session_lifetime_secs

  defp validate_sign_in_tenant_id(changeset) do
    tenant_id = get_field(changeset, :sign_in_tenant_id)

    if is_nil(tenant_id) or tenant_id in (get_field(changeset, :tenant_ids) || []) do
      changeset
    else
      add_error(changeset, :sign_in_tenant_id, "must be a verified tenant")
    end
  end
end
