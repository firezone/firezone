defmodule Portal.FlowLogToken do
  @moduledoc """
  Mints and verifies per-authorization flow-log ingest tokens.

  A token is a standard HS256 JWT signed with the reporting account's symmetric
  `ingest_signing_key`. It carries an attribution snapshot (account, policy
  authorization, policy, resource, actor, both endpoint devices, and which of
  them this token reports as) captured when a flow is authorized. Both
  endpoints are named so that a flow log row identifies the pair without a
  join, and `role` alone distinguishes the two sides' tokens. The token is the sole authenticator for
  `POST /ingestion/flow_logs`: it is sent once per request in the
  `Authorization: Bearer` header (not per record), so every record in a request
  is attributed to the single policy authorization the token names and there is
  no other request-level credential.

  The accepted algorithm is pinned to HS256 on verify (`verify_strict`), so a
  token presenting another `alg` (including `none`) is rejected and there is no
  algorithm-confusion surface. The token signs attribution, not stats: trust in
  the reported byte/packet counts comes from the two-sided cross-check
  (initiator and responder each report independently), not from the signature.

  `exp` is `authorization_expires_at + 30d`: an absolute grace window so flows
  that finalize and upload long after their authorization is gone (sleep/wake,
  batched late uploads) are still ingestable.
  """
  alias Portal.Account
  alias __MODULE__.{AccountCache, Database}

  # Grace added to the authorization's expiry to allow late/sleep uploads (30d).
  @reporting_grace_seconds 2_592_000

  # Attribution claims copied verbatim into the flow_logs row on ingest, plus
  # `uploads_enabled` (the policy's flow_log_uploads_enabled setting), which
  # gates ingestion, and `resource_type` / `initiator_ips`, which ingestion
  # checks records against. None of these three are stored.
  @attribution_claims ~w[role initiator_device_id responder_device_id
                         policy_authorization_id policy_id uploads_enabled
                         resource_id resource_name resource_type
                         resource_address initiator_ips initiator_actor_id initiator_actor_email
                         initiator_actor_name initiator_auth_provider_id
                         authorized_at authorization_expires_at
                         initiator_client_version initiator_device_os_name
                         initiator_device_os_version initiator_device_serial
                         initiator_device_uuid initiator_device_identifier_for_vendor
                         initiator_device_firebase_installation_id]

  @type claims :: %{optional(String.t()) => term()}

  @doc """
  Mint a token for `account` carrying `attribution`, expiring at
  `authorization_expires_at` plus the reporting grace window.

  `attribution` keys may be atoms or strings and are restricted to the known
  attribution claims; `account_id`, `iat` and `exp` are stamped by this function.
  """
  @spec mint(Account.t(), map(), DateTime.t()) :: String.t()
  def mint(
        %Account{ingest_signing_key: key, id: account_id},
        attribution,
        authorization_expires_at
      ) do
    exp =
      authorization_expires_at
      |> DateTime.add(@reporting_grace_seconds, :second)
      |> DateTime.to_unix()

    claims =
      attribution
      |> Map.new(fn {k, v} -> {to_string(k), v} end)
      |> Map.take(@attribution_claims)
      # Drop absent attribution: JOSE's JSON codec round-trips `null` as the atom
      # `:null` (not `nil`), which would fail to cast into a flow_logs column. An
      # omitted claim reads back as `nil` on verify, which is what we want for the
      # nullable attribution fields (resource_address, actor_email, etc.).
      |> Map.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.put("account_id", account_id)
      |> Map.put("iat", DateTime.to_unix(DateTime.utc_now()))
      |> Map.put("exp", exp)

    key
    |> jwk()
    |> JOSE.JWT.sign(%{"alg" => "HS256"}, claims)
    |> JOSE.JWS.compact()
    |> elem(1)
  end

  @doc """
  Verify a token and return its claims and the account that signed it.

  The endpoint is not pre-authenticated, so verification first decodes the
  (unverified) payload to read the `account_id` claim, loads the signing key
  (through `Portal.FlowLogToken.AccountCache`), then verifies the signature
  with that key, pinning the algorithm to HS256, and finally checks `exp`. A
  cached key that does not verify is loaded again once, in case a change to it
  was missed.

  An unknown account (`:unknown_account`) and a bad signature (`:invalid`) are
  told apart here for logs and telemetry only. The endpoint must send the same
  response for both, so it is not an oracle for which account ids exist.
  """
  @spec verify(term()) ::
          {:ok, claims(), Account.t()}
          | {:error, :malformed | :unknown_account | :invalid | :expired}
  def verify(token) when is_binary(token) do
    with {:ok, account_id} <- peek_account_id(token),
         {:ok, account} <- fetch_account(account_id),
         {:ok, claims, account} <- verify_signature(token, account),
         {:ok, claims} <- verify_exp(claims) do
      {:ok, claims, account}
    else
      {:error, reason} when reason in [:malformed, :unknown_account, :expired] -> {:error, reason}
      _ -> {:error, :invalid}
    end
  end

  def verify(_token), do: {:error, :malformed}

  @doc """
  Returns the token's `account_id` claim without verifying the token, or `nil`
  when it is missing or not a UUID. Only for logging why a token was rejected.
  """
  @spec unverified_account_id(term()) :: Ecto.UUID.t() | nil
  def unverified_account_id(token) when is_binary(token) do
    with {:ok, account_id} <- peek_account_id(token),
         {:ok, account_id} <- Ecto.UUID.cast(account_id) do
      account_id
    else
      _ -> nil
    end
  end

  def unverified_account_id(_token), do: nil

  defp jwk(key), do: JOSE.JWK.from_oct(key)

  # Reads the account_id from the unverified payload to pick the signing key.
  # peek_payload raises on a non-JWT input; a well-formed JWT missing account_id
  # collapses to :malformed via the failed match.
  defp peek_account_id(token) do
    %JOSE.JWT{fields: %{"account_id" => account_id}} = JOSE.JWT.peek_payload(token)
    {:ok, account_id}
  rescue
    _ -> {:error, :malformed}
  end

  defp verify_signature(token, %Account{id: account_id} = account) do
    with :error <- check_signature(token, account) do
      AccountCache.evict(account_id)

      case fetch_account(account_id) do
        {:ok, account} -> check_signature(token, account)
        error -> error
      end
    end
  end

  defp check_signature(token, %Account{ingest_signing_key: key} = account) do
    case JOSE.JWT.verify_strict(jwk(key), ["HS256"], token) do
      {true, %JOSE.JWT{fields: claims}, _jws} -> {:ok, claims, account}
      _ -> :error
    end
  end

  defp fetch_account(account_id) do
    with {:ok, account_id} <- Ecto.UUID.cast(account_id),
         %Account{} = account <-
           AccountCache.fetch(account_id, fn -> Database.fetch_account(account_id) end) do
      {:ok, account}
    else
      nil -> {:error, :unknown_account}
      :error -> {:error, :malformed}
    end
  end

  defp verify_exp(%{"exp" => exp} = claims) when is_integer(exp) do
    if DateTime.utc_now() |> DateTime.to_unix() <= exp do
      {:ok, claims}
    else
      {:error, :expired}
    end
  end

  defp verify_exp(_claims), do: {:error, :expired}

  defmodule Database do
    import Ecto.Query
    alias Portal.Account
    alias Portal.Safe

    def fetch_account(account_id) do
      from(a in Account, where: a.id == ^account_id)
      |> Safe.unscoped()
      |> Safe.one()
    end
  end
end
