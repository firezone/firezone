defmodule Portal.Okta.APIClient do
  @moduledoc """
  Client for authenticating with Okta using OAuth 2.0 client assertions.

  Supports DPoP (Demonstration of Proof-of-Possession) authentication method.

  The directory's registered key only signs the client assertion. DPoP proofs
  are signed by a throwaway key held in memory, which an access token is bound
  to, so the two must be kept together for as long as the token is used.
  """

  alias Portal.Okta.Directory
  alias Portal.Okta.APIClient
  alias Portal.Azure.KeyVault
  alias Portal.Okta.ReqDPoP
  require Logger

  @scopes "okta.users.read okta.groups.read okta.apps.read"

  @token_path "/oauth2/v1/token"
  @groups_path "/api/v1/groups"
  @users_path "/api/v1/users"
  @apps_path "/api/v1/apps"

  @type t :: %__MODULE__{
          base_url: String.t() | nil,
          client_id: String.t() | nil,
          private_key: map() | nil,
          key_id: String.t() | nil,
          kid: String.t() | nil,
          dpop_key: JOSE.JWK.t() | nil
        }

  defstruct base_url: nil,
            client_id: nil,
            private_key: nil,
            key_id: nil,
            kid: nil,
            dpop_key: nil

  @spec new(Directory.t()) :: t()
  def new(%Directory{} = directory) do
    new(
      directory.okta_domain,
      directory.client_id,
      directory.private_key_jwk,
      directory.kid,
      directory.key_id
    )
  end

  @spec new(String.t(), String.t(), map() | nil, String.t(), String.t() | nil) :: t()
  def new(okta_domain, client_id, private_key_jwk, kid, key_id \\ nil) do
    %APIClient{
      base_url: "https://#{okta_domain}",
      client_id: client_id,
      private_key: private_key_jwk,
      key_id: key_id,
      kid: kid,
      dpop_key: JOSE.JWK.generate_key({:ec, "P-256"})
    }
  end

  @spec dpop_sign(map(), JOSE.JWK.t()) :: String.t()
  def dpop_sign(claims, %JOSE.JWK{} = key) do
    {_kty, public_jwk} = key |> JOSE.JWK.to_public() |> JOSE.JWK.to_map()

    header = %{
      "alg" => "ES256",
      "typ" => "dpop+jwt",
      "jwk" => public_jwk
    }

    {_type, dpop_jwt} =
      key
      |> JOSE.JWS.sign(JSON.encode!(claims), header)
      |> JOSE.JWS.compact()

    dpop_jwt
  end

  @doc """
  Fetches an access token for the given directory using OAuth 2.0 client assertions.

  Attempts DPoP authentication first with automatic nonce handling, falls back to
  standard client assertion if DPoP is not supported.
  """
  @spec fetch_access_token(t()) :: {:ok, String.t()} | {:error, term()}
  def fetch_access_token(%APIClient{} = client) do
    with {:ok, %{token: token}} <- fetch_token(client) do
      {:ok, token}
    end
  end

  @doc """
  Like `fetch_access_token/1`, but also returns the token's lifetime in seconds.
  """
  @spec fetch_token(t(), String.t() | nil) ::
          {:ok, %{token: String.t(), expires_in: integer()}} | {:error, term()}
  def fetch_token(%APIClient{} = client, nonce \\ nil) do
    # Create client assertion JWT for authentication
    token_url = client.base_url <> @token_path

    with {:ok, client_assertion} <- create_client_assertion(client, token_url) do
      # Form data for token request
      form_data = %{
        "grant_type" => "client_credentials",
        "scope" => @scopes,
        "client_assertion_type" => "urn:ietf:params:oauth:client-assertion-type:jwt-bearer",
        "client_assertion" => client_assertion
      }

      # Create request with DPoP support (no access token for token endpoint)
      req =
        new_request(client, nil, nonce)
        |> Req.Request.put_header("content-type", "application/x-www-form-urlencoded")

      request_token(client, req, form_data)
    end
  end

  defp request_token(client, req, form_data) do
    case Req.post(req, url: @token_path, form: form_data) do
      {:ok, %{status: 200, body: body}} ->
        {:ok, %{token: body["access_token"], expires_in: body["expires_in"] || 3600}}

      {:ok,
       %{status: 400, headers: %{"dpop-nonce" => [nonce]}, body: %{"error" => "use_dpop_nonce"}}} ->
        fetch_token(client, nonce)

      {:ok, response} ->
        # Unexpected 2xx or 3xx response
        {:error, response}

      {:error, reason} ->
        # Unexpected 4xx or 5xx error response
        {:error, reason}
    end
  end

  @doc """
  Makes test API calls to verify the access token works.
  """
  @spec test_connection(t(), String.t()) ::
          :ok
          | {:error, Req.Response.t()}
          | {:error, :empty, :apps | :users | :groups}
          | {:error, Exception.t()}
  def test_connection(client, access_token) do
    with :ok <- test_apps(client, access_token),
         :ok <- test_users(client, access_token),
         :ok <- test_groups(client, access_token) do
      :ok
    end
  end

  @doc """
  Introspects Okta API access token.

  Used for debugging.
  """
  @spec introspect_token(t(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def introspect_token(client, access_token) do
    with {:ok, client_assertion} <-
           create_client_assertion(client, client.base_url <> "/oauth2/v1/introspect") do
      form_data = %{
        "token" => access_token,
        "token_type_hint" => "access_token",
        "grant_type" => "client_credentials",
        "client_assertion_type" => "urn:ietf:params:oauth:client-assertion-type:jwt-bearer",
        "client_assertion" => client_assertion
      }

      req_opts =
        [base_url: client.base_url]
        |> Keyword.merge(req_opts())

      req_opts
      |> Req.new()
      |> Req.merge(url: "/oauth2/v1/introspect")
      |> Req.Request.put_header("content-type", "application/x-www-form-urlencoded")
      |> Req.post(form: form_data)
      |> case do
        {:ok, %{status: 200, body: body}} ->
          {:ok, body}

        _ ->
          {:error, "unable to introspect"}
      end
    else
      {:error, _reason} -> {:error, "unable to introspect"}
    end
  end

  @doc """
  Fetches all apps from the Okta API (legacy - prefer stream_apps/2).

  Returns all apps in a list. For large result sets, consider using stream_apps/2 instead.
  """
  @spec list_apps(t(), String.t()) :: {:ok, [map()]} | {:error, Req.Response.t()}
  def list_apps(client, access_token) do
    stream_apps(client, access_token) |> collect_stream_results()
  end

  @doc """
  Streams groups from the Okta PortalAPI.

  Returns a Stream that emits `{:ok, group}` or `{:error, reason}` tuples.
  Lazily fetches pages as needed, keeping only one page in memory at a time.

  ## Examples

      APIClient.stream_groups(client, token)
      |> Stream.filter(fn
        {:ok, _group} -> true
        {:error, _reason} -> false
      end)
      |> Enum.take(10)
  """
  @spec stream_groups(t(), String.t()) :: Enumerable.t()
  def stream_groups(client, access_token) do
    new_request(client, access_token)
    |> Req.merge(url: @groups_path, params: [limit: 200])
    |> stream_all()
  end

  @doc """
  Streams users from the Okta PortalAPI.

  Returns a Stream that emits `{:ok, user}` or `{:error, reason}` tuples.
  Lazily fetches pages as needed, keeping only one page in memory at a time.

  ## Examples

      APIClient.stream_users(client, token)
      |> Stream.map(fn
        {:ok, user} -> {:ok, parse_user(user)}
        error -> error
      end)
      |> Enum.to_list()
  """
  @spec stream_users(t(), String.t()) :: Enumerable.t()
  def stream_users(client, access_token) do
    new_request(client, access_token)
    |> Req.merge(
      url: @users_path,
      headers: [
        {"Content-Type", "application/json; okta-response=omitCredentials,omitCredentialsLinks"}
      ],
      params: [fields: "id,status,profile:(firstName,lastName)", limit: 200]
    )
    |> stream_all()
  end

  @doc """
  Streams members of a specific group from the Okta PortalAPI.

  Returns a Stream that emits `{:ok, member}` or `{:error, reason}` tuples.
  Lazily fetches pages as needed, keeping only one page in memory at a time.
  """
  @spec stream_group_members(String.t(), t(), String.t()) :: Enumerable.t()
  def stream_group_members(group_id, client, access_token) do
    new_request(client, access_token)
    |> Req.merge(url: "#{@groups_path}/#{group_id}/users", params: [limit: 200])
    |> stream_all()
  end

  @doc """
  Streams apps from the Okta PortalAPI.

  Returns a Stream that emits `{:ok, app}` or `{:error, reason}` tuples.
  Lazily fetches pages as needed, keeping only one page in memory at a time.
  """
  @spec stream_apps(t(), String.t()) :: Enumerable.t()
  def stream_apps(client, access_token) do
    new_request(client, access_token)
    |> Req.merge(url: "api/v1/apps", params: [limit: 200])
    |> stream_all()
  end

  @doc """
  Streams groups assigned to a specific app from the Okta PortalAPI.

  Returns a Stream that emits `{:ok, app_group}` or `{:error, reason}` tuples.
  Lazily fetches pages as needed, keeping only one page in memory at a time.
  """
  @spec stream_app_groups(String.t(), t(), String.t()) :: Enumerable.t()
  def stream_app_groups(app_id, client, access_token) do
    new_request(client, access_token)
    |> Req.merge(url: "/api/v1/apps/#{app_id}/groups", params: [expand: "group", limit: 200])
    |> stream_all()
  end

  @doc """
  Streams users assigned to a specific app from the Okta PortalAPI.

  Returns a Stream that emits `{:ok, app_user}` or `{:error, reason}` tuples.
  Lazily fetches pages as needed, keeping only one page in memory at a time.
  """
  @spec stream_app_users(String.t(), t(), String.t()) :: Enumerable.t()
  def stream_app_users(app_id, client, access_token) do
    new_request(client, access_token)
    |> Req.merge(url: "/api/v1/apps/#{app_id}/users", params: [expand: "user", limit: 500])
    |> stream_all()
  end

  @doc """
  Reads one user.
  """
  @spec get_user(t(), String.t(), String.t()) :: {:ok, Req.Response.t()} | {:error, Exception.t()}
  def get_user(client, access_token, user_id) do
    new_request(client, access_token)
    |> Req.merge(
      url: "#{@users_path}/#{user_id}",
      headers: [
        {"Content-Type", "application/json; okta-response=omitCredentials,omitCredentialsLinks"}
      ]
    )
    |> Req.get()
  end

  @doc """
  Reads one group.
  """
  @spec get_group(t(), String.t(), String.t()) ::
          {:ok, Req.Response.t()} | {:error, Exception.t()}
  def get_group(client, access_token, group_id) do
    new_request(client, access_token)
    |> Req.merge(url: "#{@groups_path}/#{group_id}")
    |> Req.get()
  end

  @doc """
  Lists at most one application the user is assigned to, enough to know
  whether there is any.
  """
  @spec list_user_apps(t(), String.t(), String.t()) ::
          {:ok, Req.Response.t()} | {:error, Exception.t()}
  def list_user_apps(client, access_token, user_id) do
    new_request(client, access_token)
    |> Req.merge(url: @apps_path, params: [filter: ~s(user.id eq "#{user_id}"), limit: 1])
    |> Req.get()
  end

  @doc """
  Lists at most one application assigned to the group, enough to know whether
  there is any.
  """
  @spec list_group_apps(t(), String.t(), String.t()) ::
          {:ok, Req.Response.t()} | {:error, Exception.t()}
  def list_group_apps(client, access_token, group_id) do
    new_request(client, access_token)
    |> Req.merge(url: "#{@groups_path}/#{group_id}/apps", params: [limit: 1])
    |> Req.get()
  end

  @doc """
  Streams the groups a user belongs to.
  """
  @spec stream_user_groups(t(), String.t(), String.t()) :: Enumerable.t()
  def stream_user_groups(client, access_token, user_id) do
    new_request(client, access_token)
    |> Req.merge(url: "#{@users_path}/#{user_id}/groups", params: [limit: 200])
    |> stream_all()
  end

  defp new_request(%APIClient{} = client, access_token, nonce \\ nil) do
    req_opts =
      [base_url: client.base_url]
      |> Keyword.merge(req_opts())

    req_opts
    |> Req.new()
    |> ReqDPoP.attach(
      sign_fun: &dpop_sign(&1, client.dpop_key),
      access_token: access_token,
      nonce: nonce
    )
  end

  # Collects a stream of {:ok, item} or {:error, reason} tuples into a result.
  # Returns {:ok, [items]} if all successful, or {:error, reason} on first error.
  @spec collect_stream_results(Enumerable.t()) :: {:ok, [term()]} | {:error, Req.Response.t()}
  defp collect_stream_results(stream) do
    stream
    |> Enum.reduce_while({:ok, []}, fn
      {:ok, item}, {:ok, acc} ->
        {:cont, {:ok, [item | acc]}}

      {:error, reason}, _acc ->
        {:halt, {:error, reason}}
    end)
    |> case do
      {:ok, items} -> {:ok, Enum.reverse(items)}
      error -> error
    end
  end

  # Creates a stream that lazily fetches paginated results from Okta PortalAPI.
  #
  # Returns a Stream that emits {:ok, item} or {:error, reason} tuples.
  # Keeps only one page in memory at a time.
  @spec stream_all(Req.Request.t()) :: Enumerable.t()
  defp stream_all(req) do
    Stream.resource(
      fn -> {req, nil} end,
      &next_page/1,
      fn _state -> :ok end
    )
  end

  defp next_page(:halt), do: {:halt, :halt}

  defp next_page({request, cursor}) do
    request
    |> with_cursor(cursor)
    |> Req.get!()
    |> handle_page_response(request)
  end

  defp with_cursor(request, nil), do: request
  defp with_cursor(request, cursor), do: Req.merge(request, params: [after: cursor])

  defp handle_page_response(%{status: 200, body: items, headers: headers}, request) do
    next_cursor = extract_next_cursor(headers)
    {wrap_ok_items(items), next_state(request, next_cursor)}
  end

  defp handle_page_response(%{status: status} = response, _request) when status in [401, 403] do
    {[{:error, response}], :halt}
  end

  defp handle_page_response(%{status: status, headers: headers, body: body} = response, _request) do
    Logger.warning("Unexpected response while making Okta API request",
      status: status,
      headers: inspect(headers),
      response: inspect(body)
    )

    {[{:error, response}], :halt}
  end

  defp wrap_ok_items(items), do: Enum.map(items, &{:ok, &1})

  defp next_state(_request, nil), do: :halt
  defp next_state(request, cursor), do: {request, cursor}

  defp create_client_assertion(%APIClient{} = client, token_endpoint) do
    now = System.system_time(:second)
    expiration = now + 60 * 5
    jti_suffix = :crypto.strong_rand_bytes(8) |> Base.url_encode64(padding: false)
    jti = "#{now}_#{jti_suffix}"

    claims = %{
      "iss" => client.client_id,
      "sub" => client.client_id,
      "aud" => token_endpoint,
      "exp" => expiration,
      "iat" => now,
      "jti" => jti
    }

    sign_client_assertion(client, %{"alg" => "RS256", "kid" => client.kid}, claims)
  end

  # The registered key only ever signs here. In the vault the portal sends the digest and
  # assembles the JWS itself.
  defp sign_client_assertion(%APIClient{key_id: nil, private_key: key}, header, claims) do
    {_type, jwt} =
      key
      |> JOSE.JWK.from_map()
      |> JOSE.JWS.sign(JSON.encode!(claims), header)
      |> JOSE.JWS.compact()

    {:ok, jwt}
  end

  defp sign_client_assertion(%APIClient{key_id: key_id}, header, claims) do
    signing_input = base64url(JSON.encode!(header)) <> "." <> base64url(JSON.encode!(claims))

    with {:ok, signature} <-
           KeyVault.sign(
             Portal.Config.fetch_env!(:portal, :customer_key_vault_url),
             key_id,
             "RS256",
             :crypto.hash(:sha256, signing_input)
           ) do
      {:ok, signing_input <> "." <> base64url(signature)}
    end
  end

  defp base64url(binary), do: Base.url_encode64(binary, padding: false)

  defp extract_next_cursor(%{"link" => links} = _headers) do
    Enum.find(links, &String.contains?(&1, "rel=\"next\""))
    |> case do
      nil -> nil
      link -> extract_cursor_from_link(link)
    end
  end

  defp extract_next_cursor(_headers), do: nil

  defp extract_cursor_from_link(link) do
    with [_, url] <- Regex.run(~r/<([^>]+)>/, link),
         %URI{query: q} when is_binary(q) <- URI.parse(url),
         %{"after" => cursor} <- URI.decode_query(q) do
      cursor
    else
      _ -> nil
    end
  end

  defp test_endpoint(client, token, endpoint, resource, opts) do
    headers = Keyword.get(opts, :headers, [])
    params = Keyword.get(opts, :params, [])

    new_request(client, token)
    |> Req.merge(url: endpoint, headers: headers, params: params)
    |> Req.get()
    |> case do
      {:ok, %{status: 200, body: [_result]}} ->
        :ok

      {:ok, %{status: 200, body: []}} ->
        {:error, :empty, resource}

      {:ok, resp} ->
        Logger.warning(
          "Error during Okta endpoint test",
          endpoint: endpoint,
          status: resp.status,
          headers: inspect(resp.headers),
          response: inspect(resp.body)
        )

        {:error, resp}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp test_apps(client, token) do
    test_endpoint(client, token, @apps_path, :apps, params: [limit: 1])
  end

  defp test_users(client, token) do
    test_endpoint(client, token, @users_path, :users,
      headers: [
        {"Content-Type", "application/json; okta-response=omitCredentials,omitCredentialsLinks"}
      ],
      params: [limit: 1]
    )
  end

  defp test_groups(client, token) do
    test_endpoint(client, token, @groups_path, :groups, params: [limit: 1])
  end

  defp req_opts do
    Portal.Config.fetch_env!(:portal, __MODULE__)
    |> Keyword.fetch!(:req_opts)
  end
end

defmodule Portal.Okta.ReqDPoP do
  @moduledoc """
  Req plugin that (re)generates a DPoP proof per attempt by wrapping the adapter.
  """

  @spec attach(Req.Request.t(), keyword()) :: Req.Request.t()
  def attach(%Req.Request{} = req, opts) do
    req =
      req
      |> Req.Request.register_options([:sign_fun, :nonce, :access_token])
      |> Req.Request.merge_options(opts)
      |> wrap_adapter()

    # Only set custom retry if not already explicitly set (allows tests to disable retries)
    if is_nil(req.options[:retry]) do
      Req.Request.merge_options(req, retry: &retry/2)
    else
      req
    end
  end

  @doc false
  @spec run(Req.Request.t()) :: {Req.Request.t(), Req.Response.t() | Exception.t()}
  def run(%Req.Request{} = req) do
    now = System.system_time(:second)
    exp = now + 300
    jti = "#{now}_" <> Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)

    claims =
      %{
        "htm" => req.method |> to_string() |> String.upcase(),
        "htu" => htu_string(req.url),
        "iat" => now,
        "exp" => exp,
        "jti" => jti
      }
      |> maybe_put_ath(req.options[:access_token])
      |> maybe_put_nonce(req.options[:nonce])

    dpop = req.options[:sign_fun].(claims)

    req =
      req
      |> Req.Request.put_header("dpop", dpop)
      |> maybe_put_auth(req.options[:access_token])

    orig = Req.Request.get_private(req, :dpop_orig_adapter, Req.Finch)
    call_adapter(orig, req)
  end

  defp call_adapter(adapter, req) when is_atom(adapter), do: adapter.run(req)
  defp call_adapter(adapter, req) when is_function(adapter, 1), do: adapter.(req)

  defp retry(%Req.Request{} = req, %Req.Response{} = resp) do
    method_safe? = req.method in [:get, :head]

    case resp.status do
      429 ->
        {:delay, delay_from_rate_limit_headers(resp.headers)}

      status when status in [403, 408] and method_safe? ->
        true

      status when status in [500, 502, 503, 504] and method_safe? ->
        # For 503, if Retry-After is set, Req would use it by default.
        # Returning `true` keeps default delay behavior (Retry-After or backoff).
        true

      _ ->
        false
    end
  end

  # Finch has a race which can cause cold pool checkout to fail on first request with :pool_not_available
  defp retry(_req, %Req.HTTPError{reason: reason})
       when reason in [:pool_not_available, :unprocessed] do
    true
  end

  # Handle all other response errors as non-retry-able
  # Example: %Req.TransportError{}, %Req.HTTPError{}, etc...
  defp retry(_req, _), do: false

  # Prefer Okta's x-rate-limit-reset (unix seconds). If missing, fall back to Retry-After, then default backoff.
  defp delay_from_rate_limit_headers(headers) do
    delay_from_x_rate_limit_reset(headers) ||
      delay_from_retry_after(headers) ||
      default_backoff_ms()
  end

  defp delay_from_x_rate_limit_reset(headers) do
    now_s = System.system_time(:second)

    with reset when is_binary(reset) <- get_header(headers, "x-rate-limit-reset"),
         {reset_s, ""} <- Integer.parse(reset) do
      max(reset_s - now_s, 0) * 1000
    else
      _ -> nil
    end
  end

  defp delay_from_retry_after(headers) do
    case get_header(headers, "retry-after") do
      nil -> nil
      val -> parse_retry_after_seconds(val)
    end
  end

  defp parse_retry_after_seconds(val) do
    case Integer.parse(val) do
      {sec, ""} -> max(sec, 1) * 1000
      :error -> nil
    end
  end

  defp get_header(headers, name) when is_map(headers) do
    case Map.get(headers, String.downcase(name)) do
      [v | _] -> v
      v when is_binary(v) -> v
      _ -> nil
    end
  end

  defp default_backoff_ms, do: 1000

  defp wrap_adapter(%Req.Request{adapter: orig} = req) do
    Req.Request.put_private(req, :dpop_orig_adapter, orig)
    |> Map.put(:adapter, __MODULE__)
  end

  defp maybe_put_auth(req, nil), do: req

  defp maybe_put_auth(req, token),
    do: Req.Request.put_header(req, "authorization", "DPoP " <> token)

  defp maybe_put_nonce(map, nil), do: map
  defp maybe_put_nonce(map, nonce), do: Map.put(map, "nonce", nonce)

  defp maybe_put_ath(map, nil), do: map

  defp maybe_put_ath(map, access_token) do
    ath = :crypto.hash(:sha256, access_token) |> Base.url_encode64(padding: false)
    Map.put(map, "ath", ath)
  end

  defp htu_string(%URI{scheme: s, host: h, path: p}), do: s <> "://" <> h <> (p || "/")
end
