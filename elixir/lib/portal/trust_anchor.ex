defmodule Portal.TrustAnchor do
  use Ecto.Schema
  import Ecto.Changeset
  import Portal.Changeset, only: [trim_change: 2]

  alias Portal.Authentication.Subject
  alias Portal.Crypto.X509
  alias Portal.TrustAnchorCertificate
  alias __MODULE__.Database

  @primary_key false
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  # Reject obviously bad inputs before attempting ASN.1/X.509 decoding. The
  # lower bound filters out trivial garbage, while the upper bound keeps a
  # single uploaded certificate from consuming excessive memory or CPU.
  @cert_min_bytes 64
  @cert_max_bytes 16_384

  # Caps on what an account can hold, so the anchors and certificates checked
  # on every connect and sent with each account stay bounded. One anchor may
  # carry a whole bundle, so certificates are capped account-wide as well as
  # anchors. The system anchor is Firezone's and never counts.
  @max_trust_anchors 10
  @max_certificates 20

  @type t :: %__MODULE__{
          id: Ecto.UUID.t(),
          account_id: Ecto.UUID.t(),
          name: String.t(),
          system: boolean(),
          certs: [binary()],
          certificates: [TrustAnchorCertificate.t()],
          inserted_at: DateTime.t(),
          updated_at: DateTime.t()
        }

  schema "trust_anchors" do
    belongs_to :account, Portal.Account, primary_key: true
    field :id, :binary_id, primary_key: true, autogenerate: true

    field :name, :string
    # The account's Firezone device CA. Firezone creates and keeps it; nobody edits it.
    field :system, :boolean, default: false

    # Write-only input: raw PEM/base64/DER blobs as pasted or uploaded by the
    # admin. Normalized at write time into individual `certificates` rows
    # (one DER cert per row, deduped account-wide by fingerprint), since
    # Postgres can't put a plain unique index on values up to 16KB.
    field :certs, {:array, :binary}, virtual: true, default: []
    has_many :certificates, TrustAnchorCertificate, references: :id, on_replace: :delete

    timestamps()
  end

  def changeset(%Ecto.Changeset{} = changeset) do
    changeset
    |> validate_not_system()
    |> trim_change(:name)
    |> validate_required([:name])
    |> validate_length(:name, max: 255)
    |> normalize_certs(:certs)
    |> validate_cert_presence(:certs)
    |> unique_constraint(:name, name: :trust_anchors_account_id_name_index)
    |> assoc_constraint(:account)
  end

  @doc """
  Inserts the trust anchor in `changeset` into the subject's account, refusing
  it when it would take the account past the anchor or certificate cap.
  """
  @spec insert(Ecto.Changeset.t(), Subject.t()) ::
          {:ok, t()} | {:error, Ecto.Changeset.t() | :unauthorized | :reauthentication_required}
  def insert(%Ecto.Changeset{} = changeset, %Subject{} = subject) do
    Database.with_limits_lock(subject, fn ->
      changeset
      |> validate_limits(subject)
      |> Database.insert(subject)
    end)
  end

  @doc """
  Updates the trust anchor in `changeset`, refusing an edit that adds
  certificates past the account's certificate cap.
  """
  @spec update(Ecto.Changeset.t(), Subject.t()) ::
          {:ok, t()} | {:error, Ecto.Changeset.t() | :unauthorized | :reauthentication_required}
  def update(%Ecto.Changeset{} = changeset, %Subject{} = subject) do
    Database.with_limits_lock(subject, fn ->
      changeset
      |> validate_limits(subject)
      |> Database.update(subject)
    end)
  end

  @doc """
  Adds an error to `changeset` when saving it would take the subject's account
  past the anchor or certificate cap. Only `insert/2` and `update/2` check this
  under the account's lock; call it directly only to show the errors early.

  An account that is already over a cap keeps working: only a new anchor, or an
  edit that adds certificates, is refused.
  """
  @spec validate_limits(Ecto.Changeset.t(), Subject.t()) :: Ecto.Changeset.t()
  def validate_limits(%Ecto.Changeset{} = changeset, %Subject{} = subject) do
    if get_field(changeset, :system) do
      changeset
    else
      changeset
      |> validate_trust_anchor_limit(subject)
      |> validate_certificate_limit(subject)
    end
  end

  defp validate_trust_anchor_limit(
         %Ecto.Changeset{data: %__MODULE__{} = data} = changeset,
         subject
       )
       when data.__meta__.state == :built do
    if Database.count_trust_anchors(subject) >= @max_trust_anchors do
      add_error(
        changeset,
        :name,
        "an account may have at most #{@max_trust_anchors} trust anchors"
      )
    else
      changeset
    end
  end

  defp validate_trust_anchor_limit(changeset, _subject), do: changeset

  defp validate_certificate_limit(
         %Ecto.Changeset{data: %__MODULE__{} = data} = changeset,
         subject
       ) do
    case get_change(changeset, :certs) do
      certs when is_list(certs) ->
        trust_anchor_id = if data.__meta__.state == :loaded, do: data.id
        {others, own} = Database.count_certificates(subject, trust_anchor_id)

        if length(certs) > own and others + length(certs) > @max_certificates do
          add_error(
            changeset,
            :certs,
            "an account may have at most #{@max_certificates} CA certificates"
          )
        else
          changeset
        end

      _other ->
        changeset
    end
  end

  defp validate_not_system(%Ecto.Changeset{data: %__MODULE__{system: true} = data} = changeset)
       when data.__meta__.state == :loaded do
    add_error(changeset, :base, "is managed by Firezone")
  end

  defp validate_not_system(changeset), do: changeset

  defp validate_cert_presence(changeset, field) do
    if field_has_errors?(changeset, field) do
      changeset
    else
      case get_field(changeset, field, []) do
        certs when is_list(certs) and certs != [] ->
          changeset

        _other ->
          add_error(changeset, field, "must contain at least one CA certificate")
      end
    end
  end

  defp normalize_certs(changeset, field) do
    case {field_has_errors?(changeset, field), fetch_change(changeset, field)} do
      {true, _field_value} ->
        changeset

      {false, {:ok, values}} when is_list(values) ->
        values
        |> normalize_certificates()
        |> apply_normalize_certs_result(changeset, field)

      {false, _other} ->
        changeset
    end
  end

  defp normalize_certificates(values) do
    with {:ok, certs} <-
           Enum.reduce_while(values, {:ok, []}, &normalize_certificates_from_value/2) do
      {:ok, Enum.uniq(certs)}
    end
  end

  defp normalize_certificates_from_value(value, {:ok, certs}) when is_binary(value) do
    case normalize_certificates_from_value(value) do
      {:ok, normalized_certs} -> {:cont, {:ok, certs ++ normalized_certs}}
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  defp normalize_certificates_from_value(_value, {:ok, _certs}) do
    {:halt, {:error, :invalid}}
  end

  defp normalize_certificates_from_value(value) when is_binary(value) do
    value = maybe_trim_string(value)

    cond do
      value == "" ->
        {:ok, []}

      X509.pem_encoded?(value) ->
        normalize_pem_certificates(value)

      String.valid?(value) ->
        normalize_base64_or_der_certificate(value)

      true ->
        normalize_der_certificate(value)
    end
  end

  defp normalize_pem_certificates(pem) do
    with {:ok, entries} <- X509.pem_decode(pem) do
      entries
      |> classify_pem_entries()
      |> apply_pem_entries_result()
    end
  end

  defp normalize_base64_or_der_certificate(value) do
    case Base.decode64(value, ignore: :whitespace) do
      {:ok, der} -> normalize_der_certificate(der)
      :error -> normalize_der_certificate(value)
    end
  end

  defp normalize_der_certificate(der) when is_binary(der) do
    with :ok <- validate_cert_byte_length(der),
         {:ok, otp_cert} <- X509.decode_der_certificate(der),
         :ok <- validate_ca_certificate(otp_cert) do
      {:ok, [der]}
    end
  end

  defp normalize_der_certificates(ders) do
    Enum.reduce_while(ders, {:ok, []}, fn der, {:ok, certs} ->
      case normalize_der_certificate(der) do
        {:ok, [cert]} -> {:cont, {:ok, certs ++ [cert]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp validate_cert_byte_length(der) when is_binary(der) do
    cond do
      byte_size(der) < @cert_min_bytes -> {:error, :too_small}
      byte_size(der) > @cert_max_bytes -> {:error, :too_large}
      true -> :ok
    end
  end

  defp classify_pem_entries(entries) do
    cert_entries = Enum.filter(entries, &X509.certificate_entry?/1)

    cond do
      entries == [] ->
        {:error, :invalid}

      Enum.any?(entries, &X509.private_key_entry?/1) ->
        {:error, :private_key}

      cert_entries == [] ->
        {:error, :invalid}

      # A trust anchor upload must contain certificates only. Reject mixed PEM
      # bundles so we never silently ignore extra material like CSRs or keys.
      length(cert_entries) != length(entries) ->
        {:error, :non_certificate_pem_entry}

      true ->
        {:ok, cert_entries}
    end
  end

  defp apply_pem_entries_result({:ok, cert_entries}) do
    cert_entries
    |> Enum.map(fn {_entry_type, der, _headers} -> der end)
    |> normalize_der_certificates()
  end

  defp apply_pem_entries_result({:error, reason}), do: {:error, reason}

  defp validate_ca_certificate(otp_cert) do
    # Upload-time validation is intentionally narrow: every stored certificate
    # must be a CA, and if Key Usage is present it must permit certificate
    # signing. Leaf-specific checks such as clientAuth belong in the runtime
    # validation path for the presented certificate, not in trust anchor
    # ingestion.
    with true <- X509.ca_certificate?(otp_cert) or {:error, :not_ca},
         true <- X509.key_cert_sign_allowed?(otp_cert) or {:error, :missing_key_cert_sign} do
      :ok
    end
  end

  defp apply_normalize_certs_result({:ok, normalized_certs}, changeset, field) do
    changeset
    |> put_change(field, normalized_certs)
    |> put_assoc(:certificates, build_certificate_changesets(changeset, normalized_certs))
  end

  defp apply_normalize_certs_result({:error, :not_ca}, changeset, field) do
    add_error(changeset, field, "all certificates must be CA certificates")
  end

  defp apply_normalize_certs_result({:error, :missing_key_cert_sign}, changeset, field) do
    add_error(changeset, field, "all CA certificates must allow certificate signing")
  end

  defp apply_normalize_certs_result({:error, reason}, changeset, field)
       when reason in [:private_key, :non_certificate_pem_entry, :too_small, :too_large, :invalid] do
    add_error(changeset, field, "invalid certificate")
  end

  # Certificates that are already on the anchor keep their rows, so an edit that
  # does not remove a certificate does not delete one either.
  defp build_certificate_changesets(changeset, normalized_certs) do
    account_id = resolve_account_id(changeset)
    existing = existing_certificates_by_fingerprint(changeset.data)

    Enum.map(normalized_certs, fn der ->
      fingerprint = Base.encode16(:crypto.hash(:sha256, der), case: :lower)

      case Map.fetch(existing, fingerprint) do
        {:ok, certificate} ->
          certificate

        :error ->
          %TrustAnchorCertificate{}
          |> cast(
            %{
              pem: X509.pem_encode(der),
              fingerprint: fingerprint,
              account_id: account_id,
              system: get_field(changeset, :system)
            },
            [:pem, :fingerprint, :account_id, :system]
          )
          |> TrustAnchorCertificate.changeset()
      end
    end)
  end

  defp existing_certificates_by_fingerprint(%__MODULE__{certificates: certificates})
       when is_list(certificates) do
    Map.new(certificates, &{&1.fingerprint, &1})
  end

  defp existing_certificates_by_fingerprint(_trust_anchor), do: %{}

  defp resolve_account_id(changeset) do
    case get_field(changeset, :account_id) do
      nil ->
        case get_field(changeset, :account) do
          %{id: id} -> id
          _other -> nil
        end

      account_id ->
        account_id
    end
  end

  defp maybe_trim_string(value) when is_binary(value) do
    if String.valid?(value), do: String.trim(value), else: value
  end

  defp field_has_errors?(changeset, field) do
    Keyword.has_key?(changeset.errors, field)
  end

  defmodule Database do
    import Ecto.Query
    alias Portal.{Safe, TrustAnchor, TrustAnchorCertificate}

    # The counts are only good while nobody else can add an anchor or a
    # certificate to the account, so every capped save in the account takes this
    # lock first and holds it until it commits.
    def with_limits_lock(subject, fun) do
      Safe.transact(fn ->
        {:ok, _} =
          Safe.unscoped()
          |> Safe.query("SELECT pg_advisory_xact_lock($1)", [limits_lock_key(subject.account.id)])

        fun.()
      end)
    end

    defp limits_lock_key(account_id) do
      <<key::signed-64, _::binary>> = :crypto.hash(:sha256, "trust_anchor_limits:" <> account_id)
      key
    end

    def insert(changeset, subject), do: changeset |> Safe.scoped(subject) |> Safe.insert()

    def update(changeset, subject), do: changeset |> Safe.scoped(subject) |> Safe.update()

    def count_trust_anchors(subject) do
      from(t in TrustAnchor, where: not t.system)
      |> Safe.scoped(subject)
      |> Safe.aggregate(:count)
    end

    # The account's certificates on other anchors, and those on the anchor
    # being saved, which its new certificates replace rather than add to.
    def count_certificates(subject, nil), do: {count_other_certificates(subject, nil), 0}

    def count_certificates(subject, trust_anchor_id) do
      own =
        from(c in TrustAnchorCertificate, where: c.trust_anchor_id == ^trust_anchor_id)
        |> Safe.scoped(subject)
        |> Safe.aggregate(:count)

      {count_other_certificates(subject, trust_anchor_id), own}
    end

    defp count_other_certificates(subject, trust_anchor_id) do
      from(c in TrustAnchorCertificate, where: not c.system)
      |> exclude_trust_anchor(trust_anchor_id)
      |> Safe.scoped(subject)
      |> Safe.aggregate(:count)
    end

    defp exclude_trust_anchor(queryable, nil), do: queryable

    defp exclude_trust_anchor(queryable, trust_anchor_id),
      do: where(queryable, [c], c.trust_anchor_id != ^trust_anchor_id)
  end
end
