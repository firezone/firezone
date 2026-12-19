defmodule Portal.Workers.DeleteOktaKey do
  @moduledoc """
  Deletes the vault key of a deleted Okta directory.
  """
  use Oban.Worker,
    queue: :okta_sync,
    max_attempts: 20,
    unique: [period: :infinity, states: :incomplete, keys: [:directory_id]]

  def insert(directory_id), do: %{directory_id: directory_id} |> new() |> Oban.insert()

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"directory_id" => directory_id}}) do
    Portal.Okta.KeyVault.delete_key(directory_id)
  end
end
