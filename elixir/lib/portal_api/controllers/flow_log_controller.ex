defmodule PortalAPI.FlowLogController do
  # The request carries a single per-authorization ingest token (see
  # `Portal.FlowLogToken`) in the `Authorization: Bearer` header. It both
  # authenticates the request and supplies the authoritative attribution fields
  # (account, policy authorization, policy, resource, actor, both endpoint
  # devices + which of them is reporting) for every record. The body supplies
  # the network fields: the inner tunnel tuple, the ordered outer (WireGuard)
  # paths, the flow window, and the byte/packet counters.
  #
  # The uploader keeps any batch that is not answered with a 2xx and retries it
  # until its token expires, so a record that fails validation is logged and
  # dropped and the request still gets a 2xx: 200 when every record is stored,
  # 202 when some are dropped. A 413 makes the uploader split the batch and
  # send each half.
  use PortalAPI, :controller
  use OpenApiSpex.ControllerSpecs
  import Ecto.Changeset
  require Logger
  alias OpenApiSpex.Schema
  alias Portal.Accounts.Limits
  alias Portal.FlowLog
  alias Portal.Types.LogId
  alias PortalAPI.ProblemDetails
  alias PortalAPI.Schemas.ProblemDetails, as: ProblemDetailsSchema
  alias __MODULE__.Database

  # ApiSpec resolves this operation to retain its request schemas as a versioned
  # contract, then removes the private ingestion path from the published API.
  # coveralls-ignore-start - OpenApiSpex operation specs are compile-time, not executable
  operation :create,
    summary: "Ingest Flow Logs",
    request_body:
      {"Flow Log batch", "application/json", PortalAPI.Schemas.FlowLogIngest.Request,
       required: true},
    responses:
      [
        ok:
          {"Flow Logs accepted", "application/json",
           %Schema{
             type: :object,
             required: [:data],
             properties: %{
               data: %Schema{
                 type: :object,
                 required: [:status],
                 properties: %{status: %Schema{type: :string, enum: ["ok"]}}
               }
             }
           }},
        accepted:
          {"Flow Logs accepted, some dropped", "application/json",
           %Schema{
             type: :object,
             required: [:data],
             properties: %{
               data: %Schema{
                 type: :object,
                 required: [:status, :dropped, :validation_errors],
                 properties: %{
                   status: %Schema{type: :string, enum: ["accepted"]},
                   dropped: %Schema{type: :integer, minimum: 1},
                   validation_errors: %Schema{
                     type: :object,
                     description: "Errors keyed by the index of each dropped record",
                     additionalProperties: %Schema{type: :object}
                   }
                 }
               }
             }
           }}
      ] ++
        ProblemDetailsSchema.responses([
          :unauthorized,
          :request_entity_too_large,
          :too_many_requests
        ])

  # coveralls-ignore-stop

  # Schema fields we cast/persist. `log_id` is server-assigned per record (a
  # fresh flow_log log_id is minted here, not trusted from the body); on a
  # slot conflict the existing row keeps its own log_id. Attribution fields
  # come from the token; the rest are reported in the body.
  @cast_fields ~w[account_id log_id initiator_device_id responder_device_id role
                  policy_authorization_id policy_id
                  initiator_auth_provider_id resource_id
                  resource_name resource_address initiator_actor_id initiator_actor_email
                  initiator_actor_name authorized_at
                  authorization_expires_at
                  initiator_client_version
                  initiator_device_os_name initiator_device_os_version initiator_device_serial
                  initiator_device_uuid initiator_device_identifier_for_vendor
                  initiator_device_firebase_installation_id protocol
                  inner_src_ip inner_dst_ip inner_src_port inner_dst_port domain
                  outers flow_start flow_end
                  last_packet rx_packets tx_packets rx_bytes tx_bytes inserted_at]a

  @scalar_cast_fields @cast_fields -- [:outers]

  @max_batch_size 10_000

  # A record may start this long after its authorization expired, for clock
  # skew between the device and the portal.
  @expiry_skew_seconds 300

  def create(conn, %{"flow_logs" => records})
      when is_list(records) and length(records) > @max_batch_size do
    ProblemDetails.send(conn, 413, "Batch size exceeds maximum of #{@max_batch_size}")
  end

  def create(conn, %{"flow_logs" => records}) when is_list(records) do
    claims = conn.assigns.flow_log_claims

    case charge_rows(conn.assigns.flow_log_account, claims, length(records)) do
      :ok ->
        now = DateTime.utc_now()

        {valid, errors} =
          records
          |> Enum.with_index()
          |> Enum.reduce({[], []}, fn {record, index}, acc ->
            validate_record(record, index, claims, now, acc)
          end)

        valid
        |> Enum.map(fn {_index, entry} -> entry end)
        |> Database.upsert_flow_logs()

        respond_stored(conn, claims, errors)

      {:error, {:rate_limit, retry_after_ms}} ->
        retry_after = max(ceil(retry_after_ms / 1000), 1)

        conn
        |> put_resp_header("retry-after", Integer.to_string(retry_after))
        |> ProblemDetails.send(429, "Rate limit exceeded, retry after #{retry_after}s")
    end
  end

  def create(conn, _params) do
    ProblemDetails.send(conn, 400, "Expected a \"flow_logs\" array")
  end

  defp respond_stored(conn, _claims, []) do
    conn
    |> put_status(200)
    |> json(%{data: %{status: "ok"}})
  end

  defp respond_stored(conn, claims, errors) do
    validation_errors = render_validation_errors(errors)

    Logger.info("Dropped invalid flow log records",
      account_id: claims["account_id"],
      policy_authorization_id: claims["policy_authorization_id"],
      role: claims["role"],
      dropped: length(errors),
      errors: validation_errors
    )

    conn
    |> put_status(202)
    |> json(%{
      data: %{status: "accepted", dropped: length(errors), validation_errors: validation_errors}
    })
  end

  # The device is charged first so a device over its own allowance never spends
  # the account's. A responder reports a row for every client it serves, so it
  # has its own, larger bucket. The account's allowance grows with its device
  # allowance, the same sizing as relay allocations; an unlimited device
  # allowance has no account bucket. The account's `flow_log_*` limits, set from
  # Stripe metadata, override each value.
  defp charge_rows(account, claims, rows) do
    config = Portal.Config.fetch_env!(:portal, __MODULE__)
    limits = account.limits || %Limits{}
    role = reporting_role(claims)
    device_id = reporting_device_id(role, claims)
    {refill_rate, capacity} = device_bucket(role, limits, config)

    with :ok <- hit(:device, "ingestion:#{role}:#{device_id}", refill_rate, capacity, rows),
         :ok <- charge_account(account, limits, config, rows) do
      :ok
    else
      {:error, {bucket, retry_after_ms}} ->
        Portal.Telemetry.flow_log_upload_denied(bucket, role)
        {:error, {:rate_limit, retry_after_ms}}
    end
  end

  defp charge_account(account, limits, config, rows) do
    case account_bucket(limits, config) do
      nil ->
        :ok

      {refill_rate, capacity} ->
        hit(:account, "ingestion:account:#{account.id}", refill_rate, capacity, rows)
    end
  end

  defp device_bucket(:initiator, limits, config) do
    {limits.flow_log_initiator_refill_rate || Keyword.fetch!(config, :initiator_refill_rate),
     limits.flow_log_initiator_capacity || Keyword.fetch!(config, :initiator_capacity)}
  end

  defp device_bucket(:responder, limits, config) do
    {limits.flow_log_responder_refill_rate || Keyword.fetch!(config, :responder_refill_rate),
     limits.flow_log_responder_capacity || Keyword.fetch!(config, :responder_capacity)}
  end

  defp account_bucket(limits, config) do
    devices = Limits.device_allowance(limits)

    refill_rate =
      limits.flow_log_account_refill_rate ||
        (devices && devices * Keyword.fetch!(config, :account_refill_rate_per_device))

    capacity =
      limits.flow_log_account_capacity ||
        (devices && devices * Keyword.fetch!(config, :account_capacity_per_device))

    if refill_rate && capacity do
      {refill_rate, capacity}
    end
  end

  defp hit(bucket, key, refill_rate, capacity, cost) do
    case PortalAPI.RateLimit.hit(key, refill_rate, capacity, cost) do
      {:allow, _remaining} -> :ok
      {:deny, retry_after_ms} -> {:error, {bucket, retry_after_ms}}
    end
  end

  defp reporting_role(%{"role" => "responder"}), do: :responder
  defp reporting_role(_claims), do: :initiator

  defp reporting_device_id(:responder, claims), do: claims["responder_device_id"]
  defp reporting_device_id(:initiator, claims), do: claims["initiator_device_id"]

  # Threads {valid, errors}: valid is a list of {index, entry} and errors a list
  # of {index, reason}. Attribution comes from the request token (claims), so a
  # record needs body validation through the schema changeset.
  defp validate_record(record, index, _claims, _now, {valid, invalid})
       when not is_map(record) do
    {valid, [{index, :not_a_map} | invalid]}
  end

  defp validate_record(record, index, claims, now, {valid, invalid}) do
    changeset =
      record
      |> to_attrs(claims, now)
      |> changeset(claims, record)

    if changeset.valid? do
      entry =
        @cast_fields
        |> Map.new(&{&1, get_field(changeset, &1)})
        |> Map.put(:outers, outers_for_storage(changeset))

      {[{index, entry} | valid], invalid}
    else
      {valid, [{index, changeset} | invalid]}
    end
  end

  defp changeset(attrs, claims, record) do
    # Ecto represents a missing embeds_many value as an empty list but rejects
    # an explicit JSON null. Both forms mean "not reported yet" on a flow-start
    # record, so normalize null to omission before casting. A close still fails
    # validation below when the resulting outer list is empty.
    attrs = if is_nil(attrs["outers"]), do: Map.delete(attrs, "outers"), else: attrs

    %FlowLog{}
    |> cast(attrs, @scalar_cast_fields)
    |> FlowLog.changeset()
    |> validate_authorization(record, claims)
    |> validate_flow_start_before_expiry()
    |> validate_initiator_ip(claims)
    |> validate_resource_ip(claims)
  end

  # The token names exactly one policy authorization. A record omitting the id
  # is attributed to it.
  defp validate_authorization(changeset, record, claims) do
    case Map.get(record, "policy_authorization_id") do
      nil ->
        changeset

      id ->
        if id == claims["policy_authorization_id"] do
          changeset
        else
          add_error(changeset, :policy_authorization_id, "must match the token")
        end
    end
  end

  defp validate_flow_start_before_expiry(changeset) do
    with %DateTime{} = flow_start <- get_field(changeset, :flow_start),
         %DateTime{} = expires_at <- get_field(changeset, :authorization_expires_at),
         :gt <- DateTime.compare(flow_start, DateTime.add(expires_at, @expiry_skew_seconds)) do
      add_error(changeset, :flow_start, "must not be after the authorization expired")
    else
      _ -> changeset
    end
  end

  # Tokens minted before these claims existed skip the check.
  defp validate_initiator_ip(changeset, %{"initiator_ips" => ips}) when is_list(ips) do
    with %Postgrex.INET{} = src_ip <- get_field(changeset, :inner_src_ip),
         false <- Enum.any?(ips, &(cast_ip(&1) == src_ip)) do
      add_error(changeset, :inner_src_ip, "must be a tunnel address of the initiator")
    else
      _ -> changeset
    end
  end

  defp validate_initiator_ip(changeset, _claims), do: changeset

  defp validate_resource_ip(changeset, %{"resource_type" => type, "resource_address" => address})
       when type in ["cidr", "ip"] and is_binary(address) do
    with %Postgrex.INET{} = dst_ip <- get_field(changeset, :inner_dst_ip),
         false <- resource_contains?(type, address, dst_ip) do
      add_error(changeset, :inner_dst_ip, "must be inside the resource address")
    else
      _ -> changeset
    end
  end

  defp validate_resource_ip(changeset, _claims), do: changeset

  defp resource_contains?("ip", address, dst_ip), do: cast_ip(address) == dst_ip

  defp resource_contains?("cidr", address, dst_ip) do
    case Portal.Types.CIDR.cast(address) do
      {:ok, cidr} -> Portal.Types.CIDR.contains?(cidr, dst_ip)
      _error -> false
    end
  end

  defp cast_ip(ip) do
    case Portal.Types.IP.cast(ip) do
      {:ok, inet} -> inet
      _error -> nil
    end
  end

  defp outers_for_storage(changeset) do
    case get_field(changeset, :outers) do
      [] -> nil
      outers -> outers
    end
  end

  defp render_validation_errors(errors) do
    Map.new(errors, fn
      {index, :not_a_map} ->
        {index, %{record: ["must be a JSON object"]}}

      {index, changeset} ->
        {index, Ecto.Changeset.traverse_errors(changeset, &translate_error/1)}
    end)
  end

  defp translate_error({msg, opts}) do
    Enum.reduce(opts, msg, fn {key, value}, acc ->
      String.replace(acc, "%{#{key}}", fn _ -> to_string(value) end)
    end)
  end

  # The only fields a reporter may supply: the network tuples, flow window, and
  # counters. Everything else (attribution, log_id, inserted_at) is set from
  # the verified token or the server below.
  @body_fields ~w[protocol inner_src_ip inner_dst_ip inner_src_port inner_dst_port domain
                  outers
                  flow_start flow_end last_packet rx_packets tx_packets rx_bytes tx_bytes]

  # Attribution comes from the verified token (authoritative); the network
  # fields, flow window, and counters come from the body. Taking the body fields
  # as an explicit whitelist means a record can never supply its own attribution
  # (account, either endpoint device, role, policy, resource, actor) or the
  # server-assigned log_id, regardless of what keys it sends. Both endpoint
  # devices come from the token, so the two rows of a flow name the same pair
  # and only `role` says which side wrote which.
  defp to_attrs(record, claims, now) do
    record
    |> Map.take(@body_fields)
    |> Map.merge(%{
      "account_id" => claims["account_id"],
      "log_id" => LogId.build_flow_log(),
      "initiator_device_id" => claims["initiator_device_id"],
      "responder_device_id" => claims["responder_device_id"],
      "role" => claims["role"],
      "policy_authorization_id" => claims["policy_authorization_id"],
      "policy_id" => claims["policy_id"],
      "resource_id" => claims["resource_id"],
      "resource_name" => claims["resource_name"],
      "resource_address" => claims["resource_address"],
      "authorized_at" => claims["authorized_at"],
      "authorization_expires_at" => claims["authorization_expires_at"],
      "initiator_actor_id" => claims["initiator_actor_id"],
      "initiator_actor_email" => claims["initiator_actor_email"],
      "initiator_actor_name" => claims["initiator_actor_name"],
      "initiator_auth_provider_id" => claims["initiator_auth_provider_id"],
      "initiator_client_version" => claims["initiator_client_version"],
      "initiator_device_os_name" => claims["initiator_device_os_name"],
      "initiator_device_os_version" => claims["initiator_device_os_version"],
      "initiator_device_serial" => claims["initiator_device_serial"],
      "initiator_device_uuid" => claims["initiator_device_uuid"],
      "initiator_device_identifier_for_vendor" =>
        claims["initiator_device_identifier_for_vendor"],
      "initiator_device_firebase_installation_id" =>
        claims["initiator_device_firebase_installation_id"],
      "inserted_at" => now
    })
  end

  defmodule Database do
    import Ecto.Query
    alias Portal.FlowLog
    alias Portal.Safe

    @identity_columns [
      :account_id,
      :initiator_device_id,
      :role,
      :flow_start,
      :protocol,
      :inner_src_ip,
      :inner_src_port,
      :inner_dst_ip,
      :inner_dst_port,
      :resource_id
    ]

    def upsert_flow_logs([]), do: :ok

    def upsert_flow_logs(entries) do
      Safe.unscoped()
      |> Safe.insert_all(FlowLog, dedup_by_identity(entries),
        on_conflict: on_conflict_query(),
        conflict_target: @identity_columns
      )
    end

    # The conflict target is the full flow identity, so a collision is always a
    # re-report of the same flow. The update runs once, on the open->close
    # transition (a still-open row receiving its close) reported under the
    # row's own authorization and responder; a replayed open, a replayed close,
    # a late open arriving after the close, or a close under another
    # authorization all leave the row untouched, so an open never churns the
    # row and a closed flow is immutable.
    # The attribution snapshot, inner tunnel tuple, and domain are stable for the
    # life of a flow and are only ever set on insert. A close replaces `outers`
    # because it may contain paths accumulated after an older open report.
    defp on_conflict_query do
      # The close takes a fresh seq so cursor-based consumers that already
      # delivered the open row see it again and deliver the close; start_seq
      # records the open-state seq so they can tell whether they did.
      from(f in FlowLog,
        update: [
          set: [
            seq: fragment("nextval('flow_logs_seq_seq')"),
            start_seq: f.seq,
            outers: fragment("EXCLUDED.outers"),
            flow_end: fragment("EXCLUDED.flow_end"),
            last_packet: fragment("EXCLUDED.last_packet"),
            rx_packets: fragment("EXCLUDED.rx_packets"),
            tx_packets: fragment("EXCLUDED.tx_packets"),
            rx_bytes: fragment("EXCLUDED.rx_bytes"),
            tx_bytes: fragment("EXCLUDED.tx_bytes")
          ]
        ],
        where:
          is_nil(f.flow_end) and fragment("EXCLUDED.flow_end IS NOT NULL") and
            f.policy_authorization_id == fragment("EXCLUDED.policy_authorization_id") and
            f.responder_device_id == fragment("EXCLUDED.responder_device_id")
      )
    end

    # insert_all cannot affect one conflict target twice in a single statement,
    # so collapse multiple reports of the same flow within a batch (e.g. an open
    # and its close) into one row, preferring the close (it carries flow_end and
    # the counters).
    #
    # Rows are sorted by identity because Postgres takes row locks in VALUES
    # order. Map iteration order depends on map size (sorted up to 32 keys, hash
    # order beyond), so unsorted overlapping batches lock shared flows in
    # different orders and deadlock.
    defp dedup_by_identity(entries) do
      entries
      |> Enum.group_by(&identity/1)
      |> Enum.sort_by(fn {identity, _group} -> identity end)
      |> Enum.map(fn {_identity, group} ->
        Enum.find(group, hd(group), fn e -> not is_nil(e.flow_end) end)
      end)
    end

    defp identity(e) do
      {e.account_id, e.initiator_device_id, e.role, e.flow_start, e.protocol, e.inner_src_ip,
       e.inner_src_port, e.inner_dst_ip, e.inner_dst_port, e.resource_id}
    end
  end
end
