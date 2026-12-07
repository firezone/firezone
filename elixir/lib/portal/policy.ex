defmodule Portal.Policy do
  use Ecto.Schema
  import Ecto.Changeset
  alias Portal.Authentication
  alias __MODULE__.Database

  @primary_key false
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  @type t :: %__MODULE__{
          id: Ecto.UUID.t(),
          description: String.t() | nil,
          conditions: [Portal.Policies.Condition.t()],
          postures: Portal.Policies.Postures.t() | nil,
          group_id: Ecto.UUID.t() | nil,
          group_idp_id: String.t() | nil,
          resource_id: Ecto.UUID.t(),
          account_id: Ecto.UUID.t(),
          flow_log_uploads_enabled: boolean(),
          device_trust: :off | :any | :selected,
          trust_anchor_ids: [Ecto.UUID.t()],
          require_attestation: boolean(),
          is_disabled: boolean(),
          inserted_at: DateTime.t(),
          updated_at: DateTime.t()
        }

  schema "policies" do
    belongs_to :account, Portal.Account, primary_key: true
    field :id, :binary_id, primary_key: true, autogenerate: true

    field :description, :string

    embeds_many :conditions, Portal.Policies.Condition, on_replace: :delete
    field :postures, Portal.Policies.Postures

    belongs_to :group, Portal.Group, foreign_key: :group_id
    field :group_idp_id, :string
    belongs_to :resource, Portal.Resource

    field :flow_log_uploads_enabled, :boolean, default: true
    # What certificate the connection must show: none, any the account trusts, Firezone's
    # included, or one that chains to the selected trust anchors. The stored values predate
    # the names.
    field :device_trust, Ecto.Enum, values: [off: "none", any: "any", selected: "organization"], default: :off
    field :trust_anchor_ids, {:array, :binary_id}, default: []
    # Deprecated: kept in sync with device_trust until the column is dropped.
    field :require_attestation, :boolean, default: false

    field :is_disabled, :boolean, default: false, read_after_writes: true

    timestamps()
  end

  def changeset(%Ecto.Changeset{} = changeset) do
    changeset
    |> validate_length(:description, min: 1, max: 1024)
    |> validate_unique_condition_properties()
    |> validate_trust_anchor_ids()
    |> sync_require_attestation()
    |> check_constraint(:device_trust, name: :policies_device_trust_check)
    |> unique_constraint(
      :base,
      name: :policies_account_id_resource_id_group_id_index,
      message: "Policy for the selected Group and Resource already exists"
    )
    |> assoc_constraint(:account)
    |> assoc_constraint(:resource)
    |> assoc_constraint(:group)
    |> unique_constraint(
      :base,
      name: :policies_group_id_fkey,
      message: "Not allowed to create policies for groups outside of your account"
    )
    |> unique_constraint(
      :base,
      name: :policies_resource_id_fkey,
      message: "Not allowed to create policies for resources outside of your account"
    )
  end

  @doc """
  Defaults `flow_log_uploads_enabled` to false for Internet Resource policies.

  The raw attributes are needed to distinguish an omitted value from an
  explicit value equal to the schema default, which `cast/4` intentionally
  excludes from the changes. `fetch_change/2` limits the resource lookup and
  defaulting to policy creation or an actual resource change.
  """
  def default_flow_log_uploads_for_internet_resource(
        %Ecto.Changeset{} = changeset,
        %{"flow_log_uploads_enabled" => _value},
        %Authentication.Subject{}
      ) do
    changeset
  end

  def default_flow_log_uploads_for_internet_resource(
        %Ecto.Changeset{} = changeset,
        _attrs,
        %Authentication.Subject{} = subject
      ) do
    with {:ok, resource_id} <- fetch_change(changeset, :resource_id),
         %Portal.Resource{type: :internet} <- Database.fetch_resource(resource_id, subject) do
      put_change(changeset, :flow_log_uploads_enabled, false)
    else
      _ -> changeset
    end
  end

  # A policy may carry at most one condition per property. Each operator accepts
  # a list of values, so multiple conditions on the same property are always
  # either reducible to one or contradictory (e.g. is_in and is_not_in the same
  # value), and would never grant access.
  defp validate_unique_condition_properties(%Ecto.Changeset{} = changeset) do
    properties = changeset |> get_field(:conditions) |> List.wrap() |> Enum.map(& &1.property)

    if properties == Enum.uniq(properties) do
      changeset
    else
      add_error(changeset, :base, "must not contain more than one condition per property")
    end
  end

  @doc """
  Maps the deprecated `require_attestation` input to `device_trust` when `device_trust` is not
  given. `true` selects every trust anchor the account has.
  """
  def put_device_trust_from_alias(%Ecto.Changeset{} = changeset, attrs) do
    case {attrs, Map.has_key?(attrs, "device_trust")} do
      {%{"require_attestation" => true}, false} ->
        changeset
        |> put_change(:device_trust, :selected)
        |> put_change(:trust_anchor_ids, Database.trust_anchor_ids(get_field(changeset, :account_id)))

      {%{"require_attestation" => false}, false} ->
        put_change(changeset, :device_trust, :off)

      _other ->
        changeset
    end
  end

  # Anchors count only while the policy selects them. A deleted anchor is left in place, so a
  # policy that selected nothing else stops letting devices in rather than letting all in.
  defp validate_trust_anchor_ids(%Ecto.Changeset{} = changeset) do
    case get_field(changeset, :device_trust) do
      :selected -> validate_selected_trust_anchors(changeset)
      _other -> put_change(changeset, :trust_anchor_ids, [])
    end
  end

  defp validate_selected_trust_anchors(%Ecto.Changeset{} = changeset) do
    account_id = get_field(changeset, :account_id)

    case {get_field(changeset, :trust_anchor_ids), get_change(changeset, :trust_anchor_ids)} do
      {[], _change} ->
        add_error(changeset, :trust_anchor_ids, "must include at least one trust anchor")

      {_ids, nil} ->
        changeset

      {_ids, ids} when is_nil(account_id) ->
        put_change(changeset, :trust_anchor_ids, Enum.uniq(ids))

      {_ids, ids} ->
        ids = Enum.uniq(ids)

        if ids -- Database.trust_anchor_ids(account_id) == [] do
          put_change(changeset, :trust_anchor_ids, ids)
        else
          add_error(changeset, :trust_anchor_ids, "must be trust anchors of this account")
        end
    end
  end

  defp sync_require_attestation(%Ecto.Changeset{} = changeset) do
    put_change(changeset, :require_attestation, get_field(changeset, :device_trust) == :selected)
  end

  @spec reconnect_orphaned_policies(Ecto.UUID.t()) :: non_neg_integer()
  def reconnect_orphaned_policies(account_id) do
    Database.reconnect_orphaned_policies(account_id)
  end

  defmodule Database do
    import Ecto.Query
    alias Portal.Group
    alias Portal.Policy
    alias Portal.Safe

    @spec fetch_resource(Ecto.UUID.t(), Portal.Authentication.Subject.t()) ::
            Portal.Resource.t() | nil
    def fetch_resource(resource_id, subject) do
      from(r in Portal.Resource, where: r.id == ^resource_id)
      |> Safe.scoped(subject)
      |> Safe.one()
    end

    def trust_anchor_ids(nil), do: []

    def trust_anchor_ids(account_id) do
      from(t in Portal.TrustAnchor,
        where: t.account_id == ^account_id and not t.system,
        order_by: t.inserted_at,
        select: t.id
      )
      |> Safe.unscoped()
      |> Safe.all()
    end

    @spec reconnect_orphaned_policies(Ecto.UUID.t()) :: non_neg_integer()
    def reconnect_orphaned_policies(account_id) do
      now = DateTime.utc_now()

      {count, _} =
        from(p in Policy,
          join: g in Group,
          on: g.account_id == p.account_id and g.idp_id == p.group_idp_id,
          where: p.account_id == ^account_id,
          where: is_nil(p.group_id),
          where: not is_nil(p.group_idp_id),
          update: [set: [group_id: g.id, updated_at: ^now]]
        )
        |> Safe.unscoped()
        |> Safe.update_all([])

      count
    end
  end
end
