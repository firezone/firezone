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
      # A key id is the URL of one version of the key. Deleting takes the key's own URL.
      ["", name | _version] =
        key_id |> String.replace_prefix(vault_url() <> "/keys", "") |> String.split("/")

      case request(:delete, vault_url() <> "/keys/" <> name, nil) do
        {:ok, %{status: status}} when status in [200, 404] -> :ok
        other -> failed(:delete_key, key_id, other)
      end
    end
  end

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
