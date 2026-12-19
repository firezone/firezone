defmodule Portal.Okta.KeyVault do
  @moduledoc """
  Keeps the private key of an Okta directory in Azure Key Vault, so the portal asks the vault to
  sign its client assertions instead of signing with a key it holds.
  """
  require Logger

  @api_version "7.4"
  @scope "https://vault.azure.net"
  @rsa_private_fields ~w[kty n e d p q dp dq qi]

  @doc "True when new Okta directory keys are kept in the vault."
  @spec enabled?() :: boolean()
  def enabled?, do: Portal.Config.fetch_env!(:portal, :okta_key_storage) == :azure

  @doc """
  Imports the directory's existing RSA private key, so its public key stays the one registered in
  Okta. Importing the same directory again adds a new version of the same key.
  """
  @spec import_key(Ecto.UUID.t(), map()) :: {:ok, String.t()} | {:error, term()}
  def import_key(directory_id, %{} = private_key_jwk) do
    key = Map.take(private_key_jwk, @rsa_private_fields)

    if Enum.all?(@rsa_private_fields, &is_binary(key[&1])) do
      body = %{
        key: Map.put(key, "key_ops", ["sign"]),
        tags: %{directory_id: directory_id}
      }

      case request(:put, vault_url() <> "/keys/" <> key_name(directory_id), body) do
        {:ok, %{status: 200, body: %{"key" => %{"kid" => key_id}}}} -> {:ok, key_id}
        other -> failed(:import_key, directory_id, other)
      end
    else
      {:error, :incomplete_key}
    end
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

  @doc "Deletes the key of a directory. A key that does not exist is already deleted."
  @spec delete_key(Ecto.UUID.t()) :: :ok | {:error, term()}
  def delete_key(directory_id) do
    case request(:delete, vault_url() <> "/keys/" <> key_name(directory_id), nil) do
      {:ok, %{status: status}} when status in [200, 404] -> :ok
      other -> failed(:delete_key, directory_id, other)
    end
  end

  defp key_name(directory_id), do: "okta-#{directory_id}"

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
    Portal.Config.fetch_env!(:portal, :okta_key_vault_url) |> String.trim_trailing("/")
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
