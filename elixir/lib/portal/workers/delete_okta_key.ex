defmodule Portal.Workers.DeleteOktaKey do
  @moduledoc """
  Deletes the vault key of a deleted Okta directory.
  """
  use Oban.Worker,
    queue: :okta_sync,
    max_attempts: 20,
    unique: [period: :infinity, states: :incomplete, keys: [:key_id]]

  def insert(key_id), do: %{key_id: key_id} |> new() |> Oban.insert()

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"key_id" => key_id}}) do
    Portal.Okta.KeyVault.delete_key(key_id)
  end
end
