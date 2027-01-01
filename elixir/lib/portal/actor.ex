defmodule Portal.Actor do
  use Ecto.Schema
  import Ecto.Changeset
  import Portal.Changeset
  alias Portal.Email

  @primary_key false
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  @type t :: %__MODULE__{}

  schema "actors" do
    belongs_to :account, Portal.Account, primary_key: true
    field :id, :binary_id, primary_key: true, autogenerate: true

    # `legacy_gateway` owns the Gateway tokens issued before Gateways became
    # devices. The portal creates it; admins never see or change it.
    field :type, Ecto.Enum,
      values: [:account_user, :account_admin_user, :service_account, :api_client, :legacy_gateway]

    field :email, :string
    field :password_hash, :string, redact: true
    field :allow_email_otp_sign_in, :boolean, default: false

    field :name, :string

    has_many :identities, Portal.ExternalIdentity, references: :id
    has_many :pending_identities, Portal.PendingIdentity, references: :id

    has_many :one_time_passcodes, Portal.OneTimePasscode, references: :id
    has_many :memberships, Portal.Membership, on_replace: :delete, references: :id
    has_many :groups, through: [:memberships, :group]

    embeds_one :preferences, Portal.Actor.Preferences, on_replace: :update

    field :last_seen_at, :utc_datetime_usec, virtual: true
    field :avatar_identity_id, :binary_id, virtual: true
    field :avatar_etag, :string, virtual: true
    field :identity_issuers, {:array, :string}, virtual: true, default: []
    field :is_disabled, :boolean, default: false, read_after_writes: true

    belongs_to :directory, Portal.Directory, foreign_key: :created_by_directory_id

    # Set only by directory sync, which writes raw SQL. Any other change to
    # is_disabled clears it, see `track_disabling_directory/1`.
    belongs_to :disabling_directory, Portal.Directory, foreign_key: :disabled_by_directory_id

    timestamps()
  end

  def changeset(%Ecto.Changeset{} = changeset) do
    changeset
    |> validate_required(~w[name type]a)
    |> trim_change(~w[name email]a)
    |> validate_length(:name, max: 255)
    |> validate_type_transition()
    |> validate_legacy_gateway()
    |> track_disabling_directory()
    |> normalize_email(:email)
    |> validate_email(:email)
    |> assoc_constraint(:account)
    |> assoc_constraint(:directory, name: :actors_created_by_directory_id_fkey)
    |> assoc_constraint(:disabling_directory, name: :actors_disabled_by_directory_id_fkey)
    |> check_constraint(:disabled_by_directory_id, name: :disabled_by_directory_requires_disabled)
    |> unique_constraint(:email, name: :actors_account_id_email_index)
    |> unique_constraint(:type, name: :actors_account_id_legacy_gateway_index)
    |> check_constraint(:type, name: :type_is_valid)
  end

  def email_meaningfully_changed?(%Ecto.Changeset{} = changeset) do
    case fetch_change(changeset, :email) do
      {:ok, new_email} ->
        normalize_for_compare(new_email) != normalize_for_compare(changeset.data.email)

      :error ->
        false
    end
  end

  @doc "True when the change lets someone sign in as the actor in a new way."
  @spec sign_in_widened?(Ecto.Changeset.t()) :: boolean()
  def sign_in_widened?(%Ecto.Changeset{} = changeset) do
    email_meaningfully_changed?(changeset) or
      get_change(changeset, :allow_email_otp_sign_in) == true
  end

  defp validate_type_transition(changeset) do
    old_type = changeset.data.type
    new_type = get_change(changeset, :type)

    cond do
      is_nil(new_type) ->
        changeset

      is_nil(old_type) ->
        changeset

      old_type == :api_client ->
        add_error(changeset, :type, "cannot change the type of an API client")

      old_type == :service_account ->
        add_error(changeset, :type, "cannot change the type of a service account")

      old_type in [:account_user, :account_admin_user] and
          new_type in [:api_client, :service_account] ->
        add_error(changeset, :type, "cannot change a user to a service account or API client")

      true ->
        changeset
    end
  end

  # Only the portal creates a legacy Gateway actor, by building the struct, so
  # no cast can produce one and nothing may change one once stored.
  defp validate_legacy_gateway(
         %Ecto.Changeset{data: %__MODULE__{type: :legacy_gateway}} = changeset
       ) do
    if changeset.data.__meta__.state == :loaded and changeset.changes != %{} do
      add_error(changeset, :type, "legacy Gateway actors cannot be changed")
    else
      changeset
    end
  end

  defp validate_legacy_gateway(changeset) do
    if get_change(changeset, :type) == :legacy_gateway do
      add_error(changeset, :type, "is invalid")
    else
      changeset
    end
  end

  # A directory re-enables only the actors it disabled itself, so any disable or
  # enable made outside directory sync takes the decision away from it.
  defp track_disabling_directory(changeset) do
    if changed?(changeset, :is_disabled) and not changed?(changeset, :disabled_by_directory_id) do
      put_change(changeset, :disabled_by_directory_id, nil)
    else
      changeset
    end
  end

  defp normalize_for_compare(nil), do: ""

  defp normalize_for_compare(value) when is_binary(value) do
    case Email.normalize_for_match(value) do
      {:ok, email} -> email
      :error -> value |> String.trim() |> String.downcase()
    end
  end

  defp normalize_email(changeset, field) do
    update_change(changeset, field, fn
      nil ->
        nil

      email when is_binary(email) ->
        case Email.normalize(email) do
          {:ok, encoded} ->
            encoded

          :error ->
            add_error(changeset, field, "has an invalid domain")
            email
        end

      other ->
        other
    end)
  end
end
