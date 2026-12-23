defmodule Portal.Azure.KeyVault do
  @moduledoc """
  Makes, signs with and removes keys in an Azure Key Vault, so the portal never holds the
  private half. Every call names the vault it is for, and a key that is not in that vault is
  refused, because the request carries the portal's own token.
  """
  require Logger

  @api_version "7.4"
  @scope "https://vault.azure.net"

  @type vault_url :: String.t() | nil
  @type key :: %{String.t() => term()}

  @doc """
  Makes a key, or a new version of it when the name exists. `spec` holds the key type, size or
  curve, operations and tags. Returns the vault's description of the key, with the public half.
  """
  @spec create_key(vault_url(), String.t(), map()) :: {:ok, key()} | {:error, term()}
  def create_key(vault_url, name, spec) when is_binary(name) and is_map(spec) do
    with {:ok, vault} <- vault(vault_url) do
      body = Map.put(spec, :attributes, %{exportable: false})

      case request(:post, vault <> "/keys/" <> name <> "/create", body) do
        {:ok, %{status: 200, body: %{"key" => %{"kid" => _kid} = key}}} -> {:ok, key}
        other -> failed(:create_key, name, other)
      end
    end
  end

  @doc "The vault's description of a key, with its public half."
  @spec get_key(vault_url(), String.t()) :: {:ok, key()} | {:error, term()}
  def get_key(vault_url, key_id) when is_binary(key_id) do
    with {:ok, vault} <- vault(vault_url),
         :ok <- in_vault(vault, key_id) do
      case request(:get, key_id, nil) do
        {:ok, %{status: 200, body: %{"key" => %{} = key}}} -> {:ok, key}
        other -> failed(:get_key, key_id, other)
      end
    end
  end

  @doc """
  Has the vault sign `digest` with the key and returns the raw signature. A signature changes
  nothing in the vault, so a closed pooled connection is retried once.
  """
  @spec sign(vault_url(), String.t(), String.t(), binary()) :: {:ok, binary()} | {:error, term()}
  def sign(vault_url, key_id, alg, digest) when is_binary(key_id) do
    with {:ok, vault} <- vault(vault_url),
         :ok <- in_vault(vault, key_id) do
      body = %{alg: alg, value: Base.url_encode64(digest, padding: false)}

      case request(:post, key_id <> "/sign", body,
             retry: &retry_closed_connection/2,
             max_retries: 1
           ) do
        {:ok, %{status: 200, body: %{"value" => value}}} -> decode_signature(value)
        other -> failed(:sign, key_id, other)
      end
    end
  end

  @doc "Deletes the key with all its versions. A key that does not exist is already deleted."
  @spec delete_key(vault_url(), String.t()) :: :ok | {:error, term()}
  def delete_key(vault_url, name) when is_binary(name) do
    with {:ok, vault} <- vault(vault_url) do
      case request(:delete, vault <> "/keys/" <> name, nil) do
        {:ok, %{status: status}} when status in [200, 404] -> :ok
        other -> failed(:delete_key, name, other)
      end
    end
  end

  @doc """
  Disables one version of a key, so it can no longer sign. The vault cannot delete a single
  version, only the whole key.
  """
  @spec disable_key(vault_url(), String.t()) :: :ok | {:error, term()}
  def disable_key(vault_url, key_id) when is_binary(key_id) do
    with {:ok, vault} <- vault(vault_url),
         :ok <- in_vault(vault, key_id) do
      case request(:patch, key_id, %{attributes: %{enabled: false}}) do
        {:ok, %{status: 200}} -> :ok
        other -> failed(:disable_key, key_id, other)
      end
    end
  end

  @doc "The keys whose name starts with `prefix`, each with its creation time."
  @spec list_keys(vault_url(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def list_keys(vault_url, prefix) when is_binary(prefix) do
    with {:ok, vault} <- vault(vault_url),
         {:ok, keys} <- list(vault, vault <> "/keys", :list_keys) do
      {:ok, Enum.filter(keys, &String.starts_with?(&1.name, prefix))}
    end
  end

  @doc "The versions of a key, each with its creation time and whether it is enabled."
  @spec list_versions(vault_url(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def list_versions(vault_url, name) when is_binary(name) do
    with {:ok, vault} <- vault(vault_url),
         do: list(vault, vault <> "/keys/" <> name <> "/versions", :list_versions)
  end

  @doc "The name of a key from its URL or the URL of one of its versions."
  @spec key_name(vault_url(), String.t()) :: String.t() | nil
  def key_name(vault_url, key_id) when is_binary(key_id) do
    case vault(vault_url) do
      {:ok, vault} -> name_in(vault, key_id)
      {:error, :not_configured} -> nil
    end
  end

  defp name_in(vault, key_id) do
    prefix = vault <> "/keys/"

    with true <- String.starts_with?(key_id, prefix),
         [name | _version] <- key_id |> String.replace_prefix(prefix, "") |> String.split("/"),
         true <- name != "" do
      name
    else
      _outside_vault -> nil
    end
  end

  defp list(vault, url, operation, acc \\ []) do
    # The link to the next page carries its own api-version.
    opts = if acc == [], do: [], else: [params: []]

    case request(:get, url, nil, opts) do
      {:ok, %{status: 200, body: %{"value" => items} = body}} ->
        acc = acc ++ Enum.flat_map(items, &summary(vault, &1))
        next_page(vault, body["nextLink"], url, operation, acc)

      other ->
        failed(operation, url, other)
    end
  end

  defp next_page(vault, link, url, operation, acc) when is_binary(link) and link != "" do
    if String.starts_with?(link, vault <> "/"),
      do: list(vault, link, operation, acc),
      else: failed(operation, url, {:error, :next_page_outside_vault})
  end

  defp next_page(_vault, _last_page, _url, _operation, acc), do: {:ok, acc}

  defp summary(vault, %{"kid" => kid, "attributes" => %{"created" => created} = attributes})
       when is_binary(kid) and is_integer(created) do
    case name_in(vault, kid) do
      nil ->
        []

      name ->
        [%{key_id: kid, name: name, created: created, enabled: attributes["enabled"] != false}]
    end
  end

  defp summary(_vault, _item), do: []

  defp decode_signature(value) do
    case Base.url_decode64(value, padding: false) do
      {:ok, signature} -> {:ok, signature}
      :error -> {:error, :bad_signature}
    end
  end

  defp retry_closed_connection(_request, %Req.TransportError{reason: :closed}), do: {:delay, 0}
  defp retry_closed_connection(_request, _response_or_exception), do: false

  defp vault(nil), do: {:error, :not_configured}
  defp vault(url) when is_binary(url), do: {:ok, String.trim_trailing(url, "/")}

  defp in_vault(vault, key_id) do
    if String.starts_with?(key_id, vault <> "/keys/"),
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
        # Only our own vault URLs get here, and they resolve to private addresses.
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

  defp failed(_operation, _key, {:ok, %Req.Response{status: 429}}), do: {:error, :throttled}

  defp failed(operation, key, result) do
    Logger.error("Key Vault request failed",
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
