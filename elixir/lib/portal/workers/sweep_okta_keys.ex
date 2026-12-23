defmodule Portal.Workers.SweepOktaKeys do
  @moduledoc """
  Keeps the Okta keys in the customer key vault in step with the directories that use them.

  Every hour it deletes an `okta-` key that no directory points at any more, which covers a
  deleted directory or account and a setup that was never saved, and it disables the versions
  of a key that a directory has replaced. Nothing younger than a day is touched, because a key
  exists before its directory is saved and the admin may take a while to register it in Okta.

  When more than half of the keys would go, it deletes nothing and fails, since that points to a
  fault rather than to leftovers.
  """
  use Oban.Worker,
    queue: :okta_sync,
    max_attempts: 1,
    unique: [period: :infinity, states: :incomplete]

  alias Portal.Azure.KeyVault
  alias __MODULE__.Database
  require Logger

  @prefix "okta-"
  @grace_period_seconds 24 * 60 * 60
  @min_keys_to_refuse 5

  @impl Oban.Worker
  def perform(_job) do
    # Self-hosted portals have no vault.
    case Portal.Config.fetch_env!(:portal, :customer_key_vault_url) do
      nil -> :ok
      vault_url -> sweep(vault_url)
    end
  end

  defp sweep(vault) do
    cutoff = System.system_time(:second) - @grace_period_seconds
    referenced = Database.key_ids()

    referenced_names =
      referenced |> Enum.map(&KeyVault.key_name(vault, &1)) |> Enum.reject(&is_nil/1)

    with {:ok, keys} <- KeyVault.list_keys(vault, @prefix) do
      {live, orphans} = Enum.split_with(keys, &(&1.name in referenced_names))
      stale = Enum.filter(orphans, &(&1.created < cutoff))

      with :ok <- check_share(stale, keys),
           :ok <- delete_keys(vault, stale) do
        disable_replaced_versions(vault, live, MapSet.new(referenced), cutoff)
      end
    end
  end

  defp check_share(stale, keys)
       when length(stale) > @min_keys_to_refuse and length(stale) * 2 > length(keys) do
    Logger.error("Refusing to delete most of the Okta keys",
      stale: length(stale),
      keys: length(keys)
    )

    {:error, :too_many_keys_to_delete}
  end

  defp check_share(_stale, _keys), do: :ok

  defp delete_keys(vault, keys) do
    keys
    |> Enum.map(fn key ->
      with :ok <- KeyVault.delete_key(vault, key.name) do
        Logger.info("Deleted an Okta key that no directory uses", key: key.name)
      end
    end)
    |> first_error()
  end

  defp disable_replaced_versions(vault, keys, referenced, cutoff) do
    keys
    |> Enum.map(&disable_replaced_versions_of(vault, &1, referenced, cutoff))
    |> first_error()
  end

  defp disable_replaced_versions_of(vault, key, referenced, cutoff) do
    with {:ok, versions} <- KeyVault.list_versions(vault, key.name) do
      versions
      |> Enum.filter(&(&1.enabled and &1.created < cutoff and &1.key_id not in referenced))
      |> Enum.map(&disable_version(vault, &1, key))
      |> first_error()
    end
  end

  defp disable_version(vault, version, key) do
    with :ok <- KeyVault.disable_key(vault, version.key_id) do
      Logger.info("Disabled a replaced version of an Okta key", key: key.name)
    end
  end

  defp first_error(results) do
    Enum.find(results, :ok, &match?({:error, _reason}, &1))
  end

  defmodule Database do
    import Ecto.Query
    alias Portal.Okta
    alias Portal.Safe

    def key_ids do
      from(d in Okta.Directory, where: not is_nil(d.key_id), select: d.key_id)
      |> Safe.unscoped()
      |> Safe.all()
    end
  end
end
