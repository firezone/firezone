defmodule Portal.Authentication.Subject do
  alias Portal.Authentication.Context
  alias Portal.Authentication.Credential

  @type actor :: %Portal.Actor{}

  @typedoc """
  Present fields from the device's last attestation. The issuer is base64-encoded
  DER and the timestamp is ISO 8601; absent values are omitted rather than nil.
  """
  @type attestation :: %{
          optional(:attested_device_serial) => String.t(),
          optional(:attested_device_uuid) => String.t(),
          optional(:attested_mdm_device_id) => String.t(),
          optional(:attested_cert_serial) => String.t(),
          optional(:attested_cert_fingerprint) => String.t(),
          optional(:attested_cert_issuer) => String.t(),
          optional(:attested_at) => String.t()
        }

  @typedoc "The JSON-safe subject snapshot written to logs."
  @type snapshot :: %{
          :actor_id => Ecto.UUID.t(),
          :actor_name => String.t(),
          :actor_email => String.t() | nil,
          :actor_type => String.t(),
          :auth_provider_id => Ecto.UUID.t() | nil,
          :ip => String.t() | nil,
          :ip_region => String.t() | nil,
          :ip_city => String.t() | nil,
          :ip_lat => float() | nil,
          :ip_lon => float() | nil,
          :user_agent => String.t() | nil,
          optional(:attested_device_serial) => String.t(),
          optional(:attested_device_uuid) => String.t(),
          optional(:attested_mdm_device_id) => String.t(),
          optional(:attested_cert_serial) => String.t(),
          optional(:attested_cert_fingerprint) => String.t(),
          optional(:attested_cert_issuer) => String.t(),
          optional(:attested_at) => String.t()
        }

  @type t :: %__MODULE__{
          actor: actor(),
          account: %Portal.Account{},
          credential: Credential.t(),
          expires_at: DateTime.t() | nil,
          context: Context.t(),
          attestation: attestation()
        }

  @enforce_keys [:actor, :account, :credential, :expires_at, :context]
  defstruct actor: nil,
            account: nil,
            credential: nil,
            expires_at: nil,
            context: nil,
            attestation: %{}

  @attestation_fields [
    last_attested_device_serial: :attested_device_serial,
    last_attested_device_uuid: :attested_device_uuid,
    last_attested_mdm_device_id: :attested_mdm_device_id,
    last_attested_cert_serial: :attested_cert_serial,
    last_attested_cert_fingerprint: :attested_cert_fingerprint,
    last_attested_cert_issuer: :attested_cert_issuer,
    last_attested_at: :attested_at
  ]

  @doc "Snapshots the device's last attestation, omitting absent fields."
  @spec with_device(t(), Portal.Device.t()) :: t()
  def with_device(%__MODULE__{} = subject, %Portal.Device{} = device) do
    attestation =
      for {field, key} <- @attestation_fields,
          value = Map.fetch!(device, field),
          not is_nil(value),
          into: %{} do
        {key, encode_attestation(key, value)}
      end

    %{subject | attestation: attestation}
  end

  @recent_sign_in_secs 60 * 60

  @doc """
  How long after signing in to the portal a person may make sensitive changes
  before they have to sign in again.
  """
  @spec recent_sign_in_secs() :: pos_integer()
  def recent_sign_in_secs, do: @recent_sign_in_secs

  @doc """
  True for a portal session that signed in too long ago to make a sensitive
  change. Other credentials never sign in to the portal, so they never need to.
  """
  @spec reauthentication_required?(t()) :: boolean()
  def reauthentication_required?(%__MODULE__{
        credential: %Credential.PortalSession{authenticated_at: %DateTime{} = authenticated_at}
      }) do
    DateTime.diff(DateTime.utc_now(), authenticated_at, :second) >= @recent_sign_in_secs
  end

  def reauthentication_required?(%__MODULE__{credential: %Credential.PortalSession{}}), do: true
  def reauthentication_required?(%__MODULE__{}), do: false

  # The issuer is a DER-encoded X.509 Name and must be safe for JSON logs.
  defp encode_attestation(:attested_cert_issuer, value), do: Base.encode64(value)
  defp encode_attestation(:attested_at, value), do: DateTime.to_iso8601(value)
  defp encode_attestation(_key, value), do: value

  @spec to_map(t()) :: snapshot()
  def to_map(%__MODULE__{} = subject) do
    %{
      actor_id: subject.actor.id,
      actor_name: subject.actor.name,
      actor_email: subject.actor.email,
      actor_type: to_string(subject.actor.type),
      auth_provider_id: Credential.auth_provider_id(subject.credential),
      ip: format_ip(subject.context.remote_ip),
      ip_region: subject.context.remote_ip_location_region,
      ip_city: subject.context.remote_ip_location_city,
      ip_lat: subject.context.remote_ip_location_lat,
      ip_lon: subject.context.remote_ip_location_lon,
      user_agent: subject.context.user_agent
    }
    |> Map.merge(subject.attestation)
  end

  defp format_ip(nil), do: nil
  defp format_ip(ip), do: to_string(:inet.ntoa(ip))
end
