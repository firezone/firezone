defmodule Portal.Workers.MoveOktaKeyToVault do
  @moduledoc """
  Moves the private key of an Okta directory from this database into the Key Vault.

  The key is imported as is, so the public key registered in Okta stays valid. The directory only
  switches to the vault once the vault has signed something that its public key verifies. The
  database copy stays until a later cleanup, so a directory can go back to it by clearing `key_id`.
  """
  use Oban.Worker,
    queue: :okta_sync,
    max_attempts: 5,
    unique: [period: :infinity, states: :incomplete, keys: [:directory_id]]

  alias Portal.Okta
  alias __MODULE__.Database

  def insert(directory_id), do: %{directory_id: directory_id} |> new() |> Oban.insert()

  @doc """
  Queues a move for every directory whose key is still only in the database, and returns how
  many it queued. Safe to run again.
  """
  @spec backfill() :: non_neg_integer()
  def backfill do
    Database.unmoved_directory_ids()
    |> Enum.map(&insert/1)
    |> length()
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"directory_id" => directory_id}}) do
    if Okta.KeyVault.enabled?() do
      case Database.get_directory(directory_id) do
        %Okta.Directory{key_id: nil, private_key_jwk: %{} = jwk} = directory ->
          move(directory, jwk)

        _moved_or_gone ->
          :ok
      end
    else
      {:cancel, "OKTA_KEY_STORAGE is not azure"}
    end
  end

  defp move(directory, jwk) do
    with {:ok, key_id} <- Okta.KeyVault.import_key(directory.id, jwk),
         :ok <- verify(key_id, jwk),
         {:ok, _directory} <- Database.set_key_id(directory, key_id) do
      :ok
    end
  end

  defp verify(key_id, jwk) do
    message = "okta key check"
    {_meta, public_key} = jwk |> JOSE.JWK.from_map() |> JOSE.JWK.to_public() |> JOSE.JWK.to_key()

    with {:ok, signature} <- Okta.KeyVault.sign(key_id, message) do
      if :public_key.verify(message, :sha256, signature, public_key),
        do: :ok,
        else: {:error, :signature_mismatch}
    end
  end

  defmodule Database do
    import Ecto.Query
    alias Portal.Okta
    alias Portal.Safe

    def get_directory(id) do
      from(d in Okta.Directory, where: d.id == ^id)
      |> Safe.unscoped()
      |> Safe.one()
    end

    def unmoved_directory_ids do
      from(d in Okta.Directory,
        where: is_nil(d.key_id) and not is_nil(d.private_key_jwk),
        select: d.id
      )
      |> Safe.unscoped()
      |> Safe.all()
    end

    def set_key_id(directory, key_id) do
      directory |> Ecto.Changeset.change(key_id: key_id) |> Safe.unscoped() |> Safe.update()
    end
  end
end
