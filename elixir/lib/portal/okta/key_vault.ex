defmodule Portal.Okta.KeyVault do
  @moduledoc """
  Keeps the private key of an Okta directory in Azure Key Vault and signs its client assertions
  there, so the portal never holds that key.
  """
  require Logger

  @api_version "7.4"
  @scope "https://vault.azure.net"

  @doc "True when new Okta directory keys are made in the vault."
  @spec enabled?() :: boolean()
  def enabled?, do: Portal.Config.fetch_env!(:portal, :okta_key_storage) == :azure

  @doc """
  Makes the directory's RSA key in the vault, or a new version of it. The private key never
  leaves the vault. Returns the id of the new version and the public JWK to register in Okta.
  """
  @spec create_key(Ecto.UUID.t()) ::
          {:ok, %{key_id: String.t(), public_jwk: map()}} | {:error, term()}
  def create_key(directory_id) do
    body = %{
      kty: "RSA",
      key_size: 2048,
      key_ops: ["sign"],
      attributes: %{exportable: false},
      tags: %{directory_id: directory_id}
    }

    case request(:post, vault_url() <> "/keys/okta-#{directory_id}/create", body) do
      {:ok, %{status: 200, body: %{"key" => %{"kid" => key_id, "n" => n, "e" => e}}}} ->
        {:ok, %{key_id: key_id, public_jwk: public_jwk(n, e)}}

      other ->
        failed(:create_key, directory_id, other)
    end
  end

  @doc "The public JWK of a key in the vault."
  @spec fetch_public_jwk(String.t()) :: {:ok, map()} | {:error, term()}
  def fetch_public_jwk(key_id) when is_binary(key_id) do
    with :ok <- in_vault(key_id) do
      case request(:get, key_id, nil) do
        {:ok, %{status: 200, body: %{"key" => %{"n" => n, "e" => e}}}} -> {:ok, public_jwk(n, e)}
        other -> failed(:fetch_public_jwk, key_id, other)
      end
    end
  end

  defp public_jwk(n, e) do
    %{
      "kty" => "RSA",
      "alg" => "RS256",
      "use" => "sig",
      "kid" => Portal.Crypto.JWK.thumbprint(n, e),
      "n" => n,
      "e" => e
    }
  end

  @doc "Signs the JWS signing input of an RS256 token and returns the raw signature."
  @spec sign(String.t(), binary()) :: {:ok, binary()} | {:error, term()}
  def sign(key_id, signing_input) when is_binary(key_id) do
    with :ok <- in_vault(key_id) do
      body = %{
        alg: "RS256",
        value: Base.url_encode64(:crypto.hash(:sha256, signing_input), padding: false)
      }

      # Signing changes nothing in the vault, so a second try is always safe.
      case request(:post, key_id <> "/sign", body,
             retry: &retry_closed_connection/2,
             max_retries: 1
           ) do
        {:ok, %{status: 200, body: %{"value" => value}}} ->
          Base.url_decode64(value, padding: false)

        other ->
          failed(:sign, key_id, other)
      end
    end
  end

  @doc """
  Deletes the key, with all its versions. A key that does not exist is already deleted.
  """
  @spec delete_key(String.t()) :: :ok | {:error, term()}
  def delete_key(key_id) when is_binary(key_id) do
    with :ok <- in_vault(key_id) do
      case request(:delete, vault_url() <> "/keys/" <> key_name(key_id), nil) do
        {:ok, %{status: status}} when status in [200, 404] -> :ok
        other -> failed(:delete_key, key_id, other)
      end
    end
  end

  @doc """
  Disables one version of a key, so it can no longer sign. The vault cannot delete a single
  version, only the whole key.
  """
  @spec disable_key(String.t()) :: :ok | {:error, term()}
  def disable_key(key_id) when is_binary(key_id) do
    with :ok <- in_vault(key_id) do
      case request(:patch, key_id, %{attributes: %{enabled: false}}) do
        {:ok, %{status: 200}} -> :ok
        other -> failed(:disable_key, key_id, other)
      end
    end
  end

  @doc """
  The keys in the vault whose name starts with `prefix`, with the time each was created.
  """
  @spec list_keys(String.t()) :: {:ok, [map()]} | {:error, term()}
  def list_keys(prefix) when is_binary(prefix) do
    with {:ok, keys} <- list(vault_url() <> "/keys", :list_keys) do
      {:ok, Enum.filter(keys, &String.starts_with?(&1.name, prefix))}
    end
  end

  @doc "The versions of a key, each with the time it was created and whether it is enabled."
  @spec list_versions(String.t()) :: {:ok, [map()]} | {:error, term()}
  def list_versions(name) when is_binary(name),
    do: list(vault_url() <> "/keys/" <> name <> "/versions", :list_versions)

  @doc "The name of a key from its URL or the URL of one of its versions."
  @spec key_name(String.t()) :: String.t() | nil
  def key_name(key_id) when is_binary(key_id) do
    prefix = vault_url() <> "/keys/"

    with true <- String.starts_with?(key_id, prefix),
         [name | _version] <- key_id |> String.replace_prefix(prefix, "") |> String.split("/"),
         true <- name != "" do
      name
    else
      _outside_vault -> nil
    end
  end

  defp list(url, operation, acc \\ []) do
    # The link to the next page carries its own api-version.
    opts = if acc == [], do: [], else: [params: []]

    case request(:get, url, nil, opts) do
      {:ok, %{status: 200, body: %{"value" => items} = body}} ->
        next_page(body["nextLink"], url, operation, acc ++ Enum.flat_map(items, &summary/1))

      other ->
        failed(operation, url, other)
    end
  end

  defp next_page(link, url, operation, acc) when is_binary(link) and link != "" do
    if String.starts_with?(link, vault_url() <> "/"),
      do: list(link, operation, acc),
      else: failed(operation, url, {:error, :next_page_outside_vault})
  end

  defp next_page(_last_page, _url, _operation, acc), do: {:ok, acc}

  defp summary(%{"kid" => kid, "attributes" => %{"created" => created} = attributes})
       when is_binary(kid) and is_integer(created) do
    case key_name(kid) do
      nil ->
        []

      name ->
        [%{key_id: kid, name: name, created: created, enabled: attributes["enabled"] != false}]
    end
  end

  defp summary(_item), do: []

  defp retry_closed_connection(_request, %Req.TransportError{reason: :closed}), do: {:delay, 0}
  defp retry_closed_connection(_request, _response_or_exception), do: false

  defp in_vault(key_id) do
    if String.starts_with?(key_id, vault_url() <> "/keys/"),
      do: :ok,
      else: {:error, :key_outside_vault}
  end

  defp request(method, url, body, opts \\ []) do
    config = Portal.Config.fetch_env!(:portal, __MODULE__)

    with {:ok, token} <- token() do
      [
        method: method,
        url: url,
        params: ["api-version": @api_version],
        headers: [{"authorization", "Bearer " <> token}],
        # Only our own vault URL gets here, and it resolves to a private address.
        allow_private_ips: true
      ]
      |> put_body(body)
      |> Keyword.merge(config[:req_opts] || [])
      |> Keyword.merge(opts)
      |> Req.new()
      |> Req.request()
    end
  end

  defp put_body(opts, nil), do: opts
  defp put_body(opts, body), do: Keyword.put(opts, :json, body)

  defp token do
    {:ok, Portal.Azure.ManagedIdentity.access_token!(@scope)}
  rescue
    exception -> {:error, exception}
  end

  defp vault_url do
    Portal.Config.fetch_env!(:portal, :customer_key_vault_url) |> String.trim_trailing("/")
  end

  defp failed(_operation, _key, {:ok, %Req.Response{status: 429}}), do: {:error, :throttled}

  defp failed(operation, key, result) do
    Logger.error("Okta Key Vault request failed",
      operation: operation,
      key: key,
      status: status(result),
      reason: reason(result)
    )

    {:error, :unavailable}
  end

  defp status({:ok, %Req.Response{status: status}}), do: status
  defp status(_result), do: nil

  defp reason({:ok, %Req.Response{body: %{"error" => %{"code" => code}}}}), do: code
  defp reason({:error, exception}) when is_exception(exception), do: Exception.message(exception)
  defp reason(_result), do: nil
end
