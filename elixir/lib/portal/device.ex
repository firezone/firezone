defmodule Portal.Device do
  use Ecto.Schema
  import Ecto.Changeset
  import Portal.Changeset

  # Reserved address ranges that must not overlap with user-configurable resources or DNS.
  @reserved_ipv4_cidr %Postgrex.INET{address: {100, 64, 0, 0}, netmask: 10}
  @reserved_ipv6_cidr %Postgrex.INET{address: {64_768, 8_225, 4_369, 0, 0, 0, 0, 0}, netmask: 48}

  @primary_key false
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  # Columns rewritten by the connect flush; WAL consumers skip device updates
  # that touch nothing else so connects don't flood audit logs and broadcasts.
  @latest_session_fields ~w[
    public_key
    last_seen_user_agent
    last_seen_remote_ip
    last_seen_remote_ip_location_region
    last_seen_remote_ip_location_city
    last_seen_remote_ip_location_lat
    last_seen_remote_ip_location_lon
    last_seen_version
    last_seen_at
    last_attested_at
    token_id
  ]a

  @latest_session_columns Enum.map(@latest_session_fields, &Atom.to_string/1)

  @type t :: %__MODULE__{
          id: Ecto.UUID.t(),
          type: :client | :gateway | nil,
          # nil for pre-created gateways until they first connect and report one
          firezone_id: String.t() | nil,
          name: String.t(),
          slug: String.t(),
          psk_base: binary(),
          ipv4: Postgrex.INET.t(),
          ipv6: Postgrex.INET.t(),
          online?: boolean(),
          proto_range: Portal.Version.proto_range() | nil,
          attested?: boolean(),
          attested_until: DateTime.t() | nil,
          certificate_until: DateTime.t() | nil,
          trust_anchor_ids: [Ecto.UUID.t()],
          firezone_id_merged?: boolean(),
          public_key: String.t() | nil,
          last_seen_user_agent: String.t() | nil,
          last_seen_remote_ip: Postgrex.INET.t() | nil,
          last_seen_remote_ip_location_region: String.t() | nil,
          last_seen_remote_ip_location_city: String.t() | nil,
          last_seen_remote_ip_location_lat: float() | nil,
          last_seen_remote_ip_location_lon: float() | nil,
          last_seen_version: String.t() | nil,
          last_seen_at: DateTime.t() | nil,
          token_id: Ecto.UUID.t() | nil,
          account_id: Ecto.UUID.t(),
          actor_id: Ecto.UUID.t() | nil,
          device_serial: String.t() | nil,
          device_uuid: String.t() | nil,
          identifier_for_vendor: String.t() | nil,
          firebase_installation_id: String.t() | nil,
          hostname: String.t() | nil,
          auto_upgrade_enabled: boolean(),
          last_attested_device_serial: String.t() | nil,
          last_attested_device_uuid: String.t() | nil,
          last_attested_mdm_device_id: String.t() | nil,
          last_attested_cert_serial: String.t() | nil,
          last_attested_cert_fingerprint: String.t() | nil,
          last_attested_cert_issuer: binary() | nil,
          last_attested_at: DateTime.t() | nil,
          verified_at: DateTime.t() | nil,
          key_hash: binary() | nil,
          enrolled_token_id: Ecto.UUID.t() | nil,
          inserted_at: DateTime.t(),
          updated_at: DateTime.t()
        }

  schema "devices" do
    belongs_to :account, Portal.Account, primary_key: true
    field :id, :binary_id, primary_key: true, autogenerate: true

    # Legacy: a client or gateway record from a binary older than 1.7. A device that a 1.7 or
    # later binary enrolled has no type.
    field :type, Ecto.Enum, values: [:client, :gateway]

    field :firezone_id, :string
    field :name, :string
    field :slug, :string
    field :psk_base, :binary, read_after_writes: true, redact: true

    field :ipv4, Portal.Types.IP, read_after_writes: true
    field :ipv6, Portal.Types.IP, read_after_writes: true

    # Self-reported hardware metadata
    field :device_serial, :string
    field :device_uuid, :string

    # Mobile client-only
    field :identifier_for_vendor, :string
    field :firebase_installation_id, :string

    # Client-only
    # Who uses a device is in device_actors. A connection sets these to the
    # actor of its token, and pages set them to the most recent user.
    field :actor_id, :binary_id, virtual: true
    field :actor, :any, virtual: true
    field :hostname, :string

    # Device trust. Enforced client-only today, but gateways may adopt
    # cert-based verification too, hence no client_ prefix on the cert columns.
    field :last_attested_device_serial, :string
    field :last_attested_device_uuid, :string
    field :last_attested_mdm_device_id, :string
    field :last_attested_cert_serial, :string
    field :last_attested_cert_fingerprint, :string
    # Who issued that certificate, DER-encoded exactly as the certificate
    # carries the name. A serial only identifies a certificate together with
    # its issuer, so both are needed to match a device against a revocation
    # learned after it connected.
    field :last_attested_cert_issuer, :binary
    # When the device last proved possession of an MDM-provisioned client
    # certificate. Point-in-time history, never cleared by the flush; whether
    # the CURRENT session proved possession is live connection state (the
    # `attested?` presence attribute).
    field :last_attested_at, :utc_datetime_usec
    field :verified_at, :utc_datetime_usec

    # Device identity: the SHA-256 of the key that the device's certificates carry.
    field :key_hash, :binary
    # The token whose connect made this row. Counts against that token's enrollment limit.
    field :enrolled_token_id, :binary_id

    # Gateway-only
    field :auto_upgrade_enabled, :boolean, default: false
    has_one :site_device, Portal.SiteDevice, foreign_key: :device_id, references: :id
    has_one :site, through: [:site_device, :site]

    # Latest-session fields, written by the connect flush. The flush probes
    # the token columns' referents and fails entries whose token was deleted;
    # the FKs nilify on token delete so the columns never dangle.
    field :public_key, :string
    field :last_seen_user_agent, :string
    field :last_seen_remote_ip, Portal.Types.IP
    field :last_seen_remote_ip_location_region, :string
    field :last_seen_remote_ip_location_city, :string
    field :last_seen_remote_ip_location_lat, :float
    field :last_seen_remote_ip_location_lon, :float
    field :last_seen_version, :string
    field :last_seen_at, :utc_datetime_usec
    field :token_id, :binary_id

    # Virtual fields
    # The token minted with a Gateway, carried only on the provisioning response.
    field :provisioned_token, :any, virtual: true
    field :online?, :boolean, virtual: true, default: false
    field :proto_range, :map, virtual: true

    # Whether THIS connection proved possession of an MDM-issued certificate.
    # Live connection state, unlike last_attested_at, which is the row's
    # point-in-time history. Policy conditions read this, so it must describe
    # the session being evaluated and never the device's past.
    field :attested?, :boolean, virtual: true, default: false

    # When the certificate that attested THIS connection expires.
    field :attested_until, :utc_datetime_usec, virtual: true

    # When the certificate THIS connection presented expires, whether Firezone's CA or one of
    # the account's trust anchors issued it.
    field :certificate_until, :utc_datetime_usec, virtual: true

    # The trust anchors that certificate chains to. Empty for a certificate from Firezone's CA.
    field :trust_anchor_ids, {:array, :binary_id}, virtual: true, default: []

    # Posture provider rows matched to this device, by provider type. Live
    # connection state loaded at connect, read by policy postures.
    field :posture, :map, virtual: true, default: %{}

    # rotated_at of the gateway_token this device last connected with,
    # populated by queries that select_merge it (see
    # PortalAPI.GatewayController). Non-nil means a replacement token has
    # been minted and this one is inside its grace period - the signal an
    # operator needs to tell "rotation pending" from "rotation complete".
    field :gateway_token_rotated_at, :utc_datetime_usec, virtual: true

    # Set when this connect adopted a new firezone_id (attested-first merge).
    # The session flush persists firezone_id only for merged connects, so the
    # steady state adds no conflict-probe query to the flush.
    field :firezone_id_merged?, :boolean, virtual: true, default: false

    timestamps()
  end

  def changeset(%Ecto.Changeset{} = changeset) do
    changeset
    |> trim_change(~w[name slug firezone_id hostname]a)
    |> normalize_hostname()
    |> validate_required([:type, :name])
    |> validate_inclusion(:type, [:client, :gateway])
    |> validate_length(:name, min: 1, max: 255)
    |> validate_format(:slug, ~r/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/,
      message: "must be 1 to 63 lowercase letters, digits or hyphens"
    )
    |> validate_length(:firezone_id, max: 255)
    |> validate_length(:hostname, min: 3, max: 255)
    |> assoc_constraint(:account)
    |> validate_identifiers()
    |> validate_type_rules()
    |> check_constraint(:type, name: :devices_type_check)
    |> unique_constraint(:firezone_id, name: :devices_account_id_unkeyed_client_firezone_id_index)
    |> unique_constraint(:firezone_id,
      name: :devices_account_id_unkeyed_gateway_firezone_id_index
    )
    |> unique_constraint(:key_hash, name: :devices_account_id_key_hash_index)
    |> unique_constraint(:ipv4, name: :devices_account_id_ipv4_index)
    |> unique_constraint(:ipv6, name: :devices_account_id_ipv6_index)
    |> unique_constraint(:hostname, name: :devices_account_id_hostname_index)
    |> unique_constraint(:slug,
      name: :devices_account_id_slug_index,
      message: "is already used by another device in this account"
    )
    |> check_constraint(:hostname, name: :devices_hostname_length)
  end

  @domain "firezone.network"

  @doc "True when `error` is a unique violation on the index of device keys."
  def key_hash_taken?(%Postgrex.Error{
        postgres: %{code: :unique_violation, constraint: constraint}
      }),
      do: constraint == "devices_account_id_key_hash_index"

  def key_hash_taken?(_error), do: false

  @doc "The domain every client device is reached under, the same in every deployment."
  @spec domain() :: String.t()
  def domain, do: @domain

  @doc "The name other clients reach this device at."
  @spec fqdn(t()) :: String.t()
  def fqdn(%__MODULE__{slug: slug}), do: fqdn_for_slug(slug)

  @spec fqdn_for_slug(String.t()) :: String.t()
  def fqdn_for_slug(slug) when is_binary(slug), do: "#{slug}.#{@domain}"

  @doc """
    Folds a device update broadcast from the WAL onto the copy a socket holds.

    On top of what `Portal.SchemaHelpers.merge_broadcast/3` keeps, the
    latest-session columns are preserved: they are written by the batched
    connect flush, so the WAL row still carries the previous session's values
    (or NULL) for the seconds between connect and flush. Taking the broadcast
    struct wholesale would drop this connection's public key, silently breaking
    every payload derived from it.

    `actor_id` is preserved too: a connection acts as the actor of its token,
    whatever actor the row last recorded.
  """
  def merge_broadcast(%__MODULE__{id: id} = current, %__MODULE__{id: id} = broadcast) do
    Portal.SchemaHelpers.merge_broadcast(current, broadcast, @latest_session_fields)
  end

  def reserved_ipv4_cidr, do: @reserved_ipv4_cidr
  def reserved_ipv6_cidr, do: @reserved_ipv6_cidr

  def latest_session_columns, do: @latest_session_columns

  defp validate_identifiers(changeset) do
    changeset
    |> validate_length(:device_serial, max: 255)
    |> validate_length(:device_uuid, max: 255)
    |> validate_length(:identifier_for_vendor, max: 255)
    |> validate_length(:firebase_installation_id, max: 255)
    |> validate_length(:last_attested_device_serial, max: 255)
    |> validate_length(:last_attested_device_uuid, max: 255)
    |> validate_length(:last_attested_mdm_device_id, max: 255)
    |> validate_length(:last_attested_cert_serial, max: 255)
    |> validate_length(:last_attested_cert_fingerprint, max: 255)
    # Bounded so an absurd distinguished name cannot push the index row it
    # shares with the certificate serial past what a btree entry holds.
    |> validate_length(:last_attested_cert_issuer, max: 1024, count: :bytes)
    |> unique_constraint(:last_attested_mdm_device_id,
      name: :devices_account_id_last_attested_mdm_device_id_index
    )
    |> unique_constraint(:last_attested_cert_serial,
      name: :devices_account_id_cert_issuer_serial_index
    )
  end

  # Rules of the legacy device types; they go with the type column.
  defp validate_type_rules(changeset) do
    case get_field(changeset, :type) do
      :client -> validate_client_firezone_id(changeset)
      :gateway -> validate_gateway_verification(changeset)
      _ -> changeset
    end
  end

  # An attested client is identified by what its certificate proved, so it
  # carries no firezone_id at all: the column stays NULL and can never resolve
  # the row back to a client-supplied value. Every attested row pins a
  # certificate fingerprint, whether or not its certificate also carried an MDM
  # device id, so that is what marks the row as certificate-identified. A client
  # enrolled with the device CA is identified by its key in the same way.
  # Other clients still require a firezone_id.
  defp validate_client_firezone_id(changeset) do
    if is_nil(get_field(changeset, :last_attested_cert_fingerprint)) and
         is_nil(get_field(changeset, :key_hash)) do
      validate_required(changeset, [:firezone_id])
    else
      changeset
    end
  end

  defp validate_gateway_verification(changeset) do
    if is_nil(get_field(changeset, :verified_at)) do
      changeset
    else
      add_error(changeset, :verified_at, "can only be set for client devices")
    end
  end

  # Empty / whitespace-only inputs collapse to nil so users can clear the field by
  # sending "" rather than having to send `null`. Casing is preserved — the underlying
  # column is `citext`, so equality/uniqueness already fold case at the DB layer.
  defp normalize_hostname(changeset) do
    update_change(changeset, :hostname, fn
      nil -> nil
      "" -> nil
      hostname -> hostname
    end)
  end

  # Gateway device helpers

  def gateway_outdated?(gateway) do
    latest_release = Portal.ComponentReleases.gateway_version()
    version = gateway.last_seen_version

    if version do
      case Version.compare(version, latest_release) do
        :lt -> true
        _ -> false
      end
    else
      false
    end
  end
end
