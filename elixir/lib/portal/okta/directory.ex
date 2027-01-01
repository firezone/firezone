defmodule Portal.Okta.Directory do
  use Ecto.Schema
  import Ecto.Changeset
  import Portal.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  @type t :: %__MODULE__{
          id: Ecto.UUID.t(),
          account_id: Ecto.UUID.t(),
          client_id: String.t(),
          private_key_jwk: map() | nil,
          key_id: String.t() | nil,
          kid: String.t(),
          okta_domain: String.t(),
          webhook_secret: String.t(),
          webhook_verified_at: DateTime.t() | nil,
          webhook_received_at: DateTime.t() | nil,
          name: String.t(),
          errored_at: DateTime.t() | nil,
          is_disabled: boolean(),
          disabled_reason: String.t() | nil,
          synced_at: DateTime.t() | nil,
          error_message: String.t() | nil,
          error_email_count: non_neg_integer(),
          is_verified: boolean(),
          inserted_at: DateTime.t(),
          updated_at: DateTime.t()
        }

  schema "okta_directories" do
    belongs_to :account, Portal.Account

    belongs_to :directory, Portal.Directory,
      foreign_key: :id,
      define_field: false

    field :client_id, :string
    field :private_key_jwk, :map, redact: true
    field :key_id, :string
    field :kid, :string
    field :okta_domain, :string
    field :webhook_secret, :string, redact: true, read_after_writes: true
    field :webhook_verified_at, :utc_datetime_usec
    field :webhook_received_at, :utc_datetime_usec

    field :name, :string, default: "Okta"
    field :errored_at, :utc_datetime_usec
    field :is_disabled, :boolean, default: false, read_after_writes: true
    field :disabled_reason, :string
    field :synced_at, :utc_datetime_usec
    field :error_message, :string
    field :error_email_count, :integer, default: 0, read_after_writes: true
    field :is_verified, :boolean, default: false, read_after_writes: true

    timestamps()
  end

  def changeset(%Ecto.Changeset{} = changeset) do
    changeset
    |> validate_required([
      :name,
      :okta_domain,
      :client_id,
      :kid,
      :is_verified
    ])
    |> validate_key()
    |> validate_length(:okta_domain, min: 1, max: 255)
    |> validate_fqdn(:okta_domain)
    |> validate_public_host(:okta_domain)
    |> validate_length(:name, min: 1, max: 255)
    |> validate_number(:error_email_count, greater_than_or_equal_to: 0)
    |> assoc_constraint(:account)
    |> assoc_constraint(:directory)
    |> check_constraint(:key_id, name: :key_id_or_private_key_jwk)
    |> unique_constraint(:okta_domain,
      name: :okta_directories_account_id_okta_domain_index,
      message: "An Okta directory for this Okta domain already exists."
    )
    |> unique_constraint(:name,
      name: :okta_directories_account_id_name_index,
      message: "An Okta directory with this name already exists."
    )
  end

  # The key is either in this database or in the vault, and the directory cannot sign without it.
  defp validate_key(changeset) do
    if is_nil(get_field(changeset, :private_key_jwk)) and is_nil(get_field(changeset, :key_id)) do
      add_error(changeset, :private_key_jwk, "can't be blank")
    else
      changeset
    end
  end
end
