defmodule PortalAPI.DeviceCertificateController do
  @moduledoc """
  Enrolls a device and issues its certificate before the device connects, as an MDM does for
  the devices it manages. The device sends its token and a CSR for its key. The key finds the
  device row, or makes a new one, and the certificate names that row by its id.

  A Client that sends the request on the mutual-TLS host with its MDM certificate proves both
  identities at once, so the MDM's device and the key end up on the same row.
  """
  use PortalAPI, :controller
  import Ecto.Changeset
  alias Portal.{Authentication, Device, DeviceCA}
  alias PortalAPI.Client.DeviceTrust
  alias PortalAPI.ProblemDetails
  alias PortalAPI.Sockets.DeviceIdentity
  alias __MODULE__.Database

  # The vault answers in seconds, and a missing CA appears within minutes.
  @vault_retry_after_seconds 10
  @no_ca_retry_after_seconds 300

  def create(conn, params) do
    with {:ok, token} <- bearer_token(conn),
         :ok <- rate_limit(conn, token_key(token), :token_refill_rate, :token_capacity),
         {:ok, owner, subject} <- authenticate(conn, token),
         account_id = subject.account.id,
         :ok <-
           rate_limit(
             conn,
             "device_certificate:account:" <> account_id,
             :account_refill_rate,
             :account_capacity
           ),
         {:ok, csr} <- decode_csr(params),
         {:ok, point} <- DeviceCA.verify_csr(csr),
         {:ok, attestation} <- attest(owner, conn, subject),
         {:ok, device} <- enroll(owner, DeviceCA.key_hash(point), attestation, params, subject),
         {:ok, issued} <- DeviceCA.issue(account_id, device.id, point) do
      json(conn, %{
        certificate: Portal.Crypto.X509.pem_encode(issued.certificate),
        ca_certificate: Portal.Crypto.X509.pem_encode(issued.ca_certificate)
      })
    else
      {:halt, conn} -> conn
      {:error, reason} -> error(conn, reason)
    end
  end

  defp bearer_token(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] when token != "" -> {:ok, token}
      _other -> {:error, :missing_token}
    end
  end

  # Gateway and Client tokens share a format, so the token itself says which one it is.
  defp authenticate(conn, token) do
    if Authentication.gateway_token?(token) do
      context =
        Authentication.Context.build(conn.remote_ip, user_agent(conn), conn.req_headers, :gateway)

      with {:ok, gateway_token} <- Authentication.verify_gateway_token(token),
           {:ok, subject} <- Authentication.build_subject(gateway_token, context) do
        {:ok, gateway_token, subject}
      else
        {:error, _reason} -> {:error, :invalid_token}
      end
    else
      context =
        Authentication.Context.build(conn.remote_ip, user_agent(conn), conn.req_headers, :client)

      case Authentication.authenticate(token, context) do
        {:ok, %{credential: %Authentication.Credential.ClientToken{}} = subject} ->
          {:ok, :client, subject}

        _other ->
          {:error, :invalid_token}
      end
    end
  end

  # A certificate from the account's device CA proves nothing the key does not.
  defp attest(:client, conn, subject) do
    connect_info = %{uri: %URI{host: conn.host, port: conn.port}, peer_data: get_peer_data(conn)}

    case DeviceIdentity.verify(connect_info, subject.account.id) do
      {:error, :not_device_ca_certificate} -> attest_mdm(connect_info, subject)
      _other -> {:ok, nil}
    end
  end

  defp attest(_gateway_token, _conn, _subject), do: {:ok, nil}

  defp attest_mdm(connect_info, subject) do
    case DeviceTrust.attest(connect_info, subject) do
      {:ok, attestation} -> {:ok, attestation}
      {:error, :certificate_revoked} -> {:error, :certificate_revoked}
      {:error, _reason} -> {:error, :device_untrusted}
    end
  end

  # A key that has a device keeps it: renewal and a certificate lost by the device both land on
  # the same row. A key belongs to the machine, so any user of the account renews a Client.
  defp enroll(:client, key_hash, nil, params, subject) do
    case Database.find_by_key_hash(key_hash, subject) do
      %Device{type: :client} = client -> {:ok, client}
      %Device{} -> {:error, :device_key_conflict}
      nil -> insert_client(key_hash, nil, params, subject)
    end
  end

  # The MDM certificate and the key are both proven, so they lead to one row. The MDM's device
  # takes the key, and the key's device takes the MDM's identifiers.
  defp enroll(:client, key_hash, attestation, params, subject) do
    case {Database.find_by_key_hash(key_hash, subject), attestation.device} do
      {%Device{type: :client, id: id} = client, %Device{id: id}} ->
        {:ok, client}

      {%Device{type: :client} = client, nil} ->
        Database.update(client, DeviceTrust.attested_fields(attestation))

      {nil, %Device{} = client} ->
        Database.update(client, %{key_hash: key_hash})

      {nil, nil} ->
        insert_client(key_hash, attestation, params, subject)

      {%Device{type: :client}, %Device{}} ->
        {:error, :device_identity_conflict}

      {%Device{}, _client} ->
        {:error, :device_key_conflict}
    end
  end

  # A token that names one Gateway binds that Gateway's first key.
  defp enroll(%Portal.DeviceToken{device_id: device_id}, key_hash, _attestation, _params, subject)
       when not is_nil(device_id) do
    with {:ok, gateway} <- Database.fetch_gateway(device_id, subject) do
      case gateway do
        %Device{key_hash: ^key_hash} -> {:ok, gateway}
        %Device{key_hash: nil} -> Database.bind_key(gateway, key_hash, subject)
        %Device{} -> {:error, :device_key_conflict}
      end
    end
  end

  # A key never moves a Gateway to another site.
  defp enroll(%Portal.DeviceToken{site_id: site_id}, key_hash, _attestation, params, subject) do
    with {:ok, site} <- Database.fetch_site(site_id, subject) do
      site_id = site.id

      case Database.find_by_key_hash(key_hash, subject) do
        %Device{type: :gateway, site_device: %{site_id: ^site_id}} = gateway -> {:ok, gateway}
        %Device{} -> {:error, :device_key_conflict}
        nil -> insert_gateway(site, key_hash, params, subject)
      end
    end
  end

  defp insert_client(key_hash, attestation, params, subject) do
    %Device{}
    |> cast(params, [:name])
    |> put_default_name(&Portal.NameGenerator.generate/0)
    |> put_change(:type, :client)
    |> put_change(:account_id, subject.account.id)
    |> put_change(:key_hash, key_hash)
    |> put_attested_fields(attestation)
    |> Device.changeset()
    |> Database.insert(Portal.Devices.owner_name(subject.actor), key_hash, subject)
  end

  defp insert_gateway(site, key_hash, params, subject) do
    %Device{}
    |> cast(params, [:name])
    |> put_default_name(fn -> Portal.Crypto.random_token(5, encoder: :user_friendly) end)
    |> put_change(:type, :gateway)
    |> put_change(:account_id, site.account_id)
    |> put_change(:key_hash, key_hash)
    |> put_assoc(:site_device, Portal.Devices.site_device_changeset(site))
    |> Device.changeset()
    |> Database.insert(nil, key_hash, subject)
  end

  defp put_attested_fields(changeset, nil), do: changeset

  defp put_attested_fields(changeset, attestation),
    do: change(changeset, DeviceTrust.attested_fields(attestation))

  defp put_default_name(changeset, generate) do
    if get_field(changeset, :name), do: changeset, else: put_change(changeset, :name, generate.())
  end

  defp rate_limit(conn, key, refill_rate_key, capacity_key) do
    config = Portal.Config.fetch_env!(:portal, __MODULE__)
    refill_rate = Keyword.fetch!(config, refill_rate_key)
    capacity = Keyword.fetch!(config, capacity_key)

    case PortalAPI.RateLimit.hit(key, refill_rate, capacity, 1) do
      {:allow, _count} -> :ok
      {:deny, retry_after_ms} -> {:halt, ProblemDetails.rate_limited(conn, retry_after_ms)}
    end
  end

  # The token is a secret, so only a prefix of its hash names the bucket.
  defp token_key(token) do
    "device_certificate:token:" <>
      (:crypto.hash(:sha256, token) |> Base.encode16(case: :lower) |> binary_part(0, 32))
  end

  defp decode_csr(%{"csr" => csr}) when is_binary(csr) do
    case Base.decode64(csr) do
      {:ok, der} -> {:ok, der}
      :error -> {:error, :invalid_csr}
    end
  end

  defp decode_csr(_params), do: {:error, :invalid_csr}

  defp user_agent(conn) do
    case get_req_header(conn, "user-agent") do
      [user_agent | _rest] -> user_agent
      [] -> nil
    end
  end

  defp error(conn, :missing_token),
    do: ProblemDetails.send_with_code(conn, 401, :missing_token, "Missing token")

  defp error(conn, :invalid_token),
    do: ProblemDetails.send_with_code(conn, 401, :invalid_token, "Invalid token")

  # The token's Site or Gateway was deleted.
  defp error(conn, :not_found),
    do: ProblemDetails.send_with_code(conn, 401, :invalid_token, "Invalid token")

  defp error(conn, :invalid_csr),
    do:
      ProblemDetails.send_with_code(
        conn,
        400,
        :invalid_csr,
        "The CSR is not a valid, signed request"
      )

  defp error(conn, :unsupported_key),
    do:
      ProblemDetails.send_with_code(
        conn,
        400,
        :unsupported_key,
        "The CSR must be for a P-256 key signed with SHA-256"
      )

  defp error(conn, %Ecto.Changeset{} = changeset),
    do: PortalAPI.Error.handle(conn, {:error, changeset})

  defp error(conn, :device_key_conflict),
    do:
      ProblemDetails.send_with_code(
        conn,
        409,
        :device_key_conflict,
        "This key belongs to another device"
      )

  defp error(conn, :device_identity_conflict),
    do:
      ProblemDetails.send_with_code(
        conn,
        409,
        :device_identity_conflict,
        "The MDM certificate and the key belong to different devices"
      )

  defp error(conn, :device_untrusted),
    do:
      ProblemDetails.send_with_code(
        conn,
        403,
        :device_untrusted,
        "The device certificate is not trusted"
      )

  defp error(conn, :certificate_revoked),
    do:
      ProblemDetails.send_with_code(
        conn,
        403,
        :certificate_revoked,
        "The device certificate was revoked"
      )

  defp error(conn, :device_in_use),
    do:
      ProblemDetails.send_with_code(
        conn,
        409,
        :device_in_use,
        "The device is connected without a key"
      )

  defp error(conn, :enrollment_limit_reached),
    do:
      ProblemDetails.send_with_code(
        conn,
        409,
        :enrollment_limit_reached,
        "The token has enrolled all the devices it can"
      )

  defp error(conn, {:rate_limit, retry_after_ms}),
    do: ProblemDetails.rate_limited(conn, retry_after_ms)

  defp error(conn, :throttled),
    do: ProblemDetails.rate_limited(conn, @vault_retry_after_seconds * 1000)

  defp error(conn, :no_key_storage), do: unavailable(conn, @no_ca_retry_after_seconds)
  defp error(conn, _reason), do: unavailable(conn, @vault_retry_after_seconds)

  defp unavailable(conn, retry_after) do
    conn
    |> put_resp_header("retry-after", Integer.to_string(retry_after))
    |> ProblemDetails.send_with_code(503, :device_certificate_unavailable, "Try again later", %{
      retry_after_seconds: retry_after
    })
  end

  defmodule Database do
    @moduledoc false
    import Ecto.Query
    alias Portal.{Authentication, Device, Safe, Site}

    def find_by_key_hash(key_hash, subject) do
      from(d in Device,
        left_join: sd in assoc(d, :site_device),
        on: sd.account_id == d.account_id,
        where: d.key_hash == ^key_hash,
        preload: [site_device: sd]
      )
      |> Safe.scoped(subject)
      |> Safe.one()
    end

    def fetch_gateway(id, subject) do
      from(d in Device, where: d.id == ^id and d.type == :gateway)
      |> Safe.scoped(subject)
      |> Safe.one()
      |> found()
    end

    def fetch_site(id, subject) do
      from(s in Site, where: s.id == ^id)
      |> Safe.scoped(subject)
      |> Safe.one()
      |> found()
    end

    # A Gateway connected without a key keeps that connection. A racing request that bound
    # another key first, or gave this key to another device first, leaves the row unchanged.
    def bind_key(gateway, key_hash, subject) do
      if Portal.PG.members(gateway.id) == [] do
        from(d in Device,
          where:
            d.account_id == ^gateway.account_id and d.id == ^gateway.id and is_nil(d.key_hash),
          select: d,
          update: [set: [key_hash: ^key_hash]]
        )
        |> Safe.unscoped()
        |> Safe.update_all([])
        |> case do
          {1, [gateway]} -> {:ok, gateway}
          {0, []} -> bound_meanwhile(gateway.id, key_hash, subject)
        end
      else
        {:error, :device_in_use}
      end
    rescue
      error in Postgrex.Error ->
        if Device.key_hash_taken?(error),
          do: {:error, :device_key_conflict},
          else: reraise(error, __STACKTRACE__)
    end

    # A request with the same key that ran at the same time won.
    defp bound_meanwhile(id, key_hash, subject) do
      case fetch_gateway(id, subject) do
        {:ok, %Device{key_hash: ^key_hash} = gateway} -> {:ok, gateway}
        {:ok, %Device{}} -> {:error, :device_key_conflict}
        error -> error
      end
    end

    # A racing request may give the key or the MDM's identity to another device first.
    def update(device, changes) do
      device
      |> Ecto.Changeset.change(changes)
      |> Device.changeset()
      |> Safe.unscoped()
      |> Safe.update()
      |> case do
        {:ok, device} ->
          {:ok, device}

        {:error, %Ecto.Changeset{errors: errors} = changeset} ->
          {:error, conflict(errors) || changeset}
      end
    end

    defp conflict(errors) do
      cond do
        Keyword.has_key?(errors, :key_hash) -> :device_key_conflict
        attested_taken?(errors) -> :device_identity_conflict
        true -> nil
      end
    end

    defp attested_taken?(errors),
      do:
        Keyword.has_key?(errors, :last_attested_mdm_device_id) or
          Keyword.has_key?(errors, :last_attested_cert_serial)

    # A request with the same key that ran at the same time may insert first, and two devices
    # with the same name may race for a slug.
    def insert(changeset, owner_name, key_hash, subject, attempt \\ 1) do
      with :ok <- Portal.Devices.RegistrationRateLimit.check(subject.account) do
        changeset
        |> Portal.Devices.put_free_slug(subject.account.id, owner_name)
        |> Portal.Devices.enroll(subject)
        |> inserted(changeset, owner_name, key_hash, subject, attempt)
      end
    end

    defp inserted({:ok, device}, _changeset, _owner_name, _key_hash, subject, _attempt) do
      insert_device_actor(device, subject)
      {:ok, device}
    end

    defp inserted(
           {:error, %Ecto.Changeset{errors: errors}} = error,
           changeset,
           owner_name,
           key_hash,
           subject,
           attempt
         ) do
      cond do
        Keyword.has_key?(errors, :key_hash) ->
          {:ok, find_by_key_hash(key_hash, subject)} |> same_type(changeset)

        Keyword.has_key?(errors, :slug) and attempt < 3 ->
          insert(changeset, owner_name, key_hash, subject, attempt + 1)

        attested_taken?(errors) ->
          {:error, :device_identity_conflict}

        true ->
          error
      end
    end

    defp inserted(error, _changeset, _owner_name, _key_hash, _subject, _attempt), do: error

    defp same_type({:ok, %Device{type: type} = device}, changeset) do
      if type == Ecto.Changeset.get_field(changeset, :type),
        do: {:ok, device},
        else: {:error, :device_key_conflict}
    end

    defp same_type({:ok, nil}, _changeset), do: {:error, :device_key_conflict}

    # Gateways have no users.
    defp insert_device_actor(%Device{type: :gateway}, _subject), do: :ok

    defp insert_device_actor(device, %Authentication.Subject{actor: actor}) do
      now = DateTime.utc_now()

      Safe.unscoped()
      |> Safe.insert_all(
        Portal.DeviceActor,
        [
          %{
            account_id: device.account_id,
            device_id: device.id,
            actor_id: actor.id,
            first_seen_at: now,
            last_seen_at: now
          }
        ],
        on_conflict: :nothing
      )

      :ok
    end

    defp found(nil), do: {:error, :not_found}
    defp found({:error, _reason} = error), do: error
    defp found(record), do: {:ok, record}
  end
end
