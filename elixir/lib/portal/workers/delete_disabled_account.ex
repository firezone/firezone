defmodule Portal.Workers.DeleteDisabledAccount do
  @moduledoc """
  Hard-deletes a disabled account for `Portal.Ops.delete_disabled_account/1` and queues the
  cancellation of its Stripe subscriptions and the delete of its profile photos and device CA.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [period: :infinity, states: :incomplete, keys: [:account_id]]

  alias __MODULE__.Database
  require Logger

  def insert(account_id), do: %{account_id: account_id} |> new() |> Oban.insert()

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"account_id" => account_id}}) do
    case Database.delete_disabled_account(account_id) do
      {:ok, :deleted} ->
        Logger.info("Hard-deleted disabled account", account_id: account_id)
        :ok

      {:ok, :noop} ->
        Logger.info("Disabled account already deleted or no longer disabled",
          account_id: account_id
        )

        :ok

      {:error, _} = error ->
        error
    end
  end

  defmodule Database do
    import Ecto.Query
    alias Portal.{Account, Safe}
    alias Portal.Workers.DeleteSubscription

    # The delete cascades through every row the account owns, which can take far longer
    # than the default query timeout.
    def delete_disabled_account(account_id) do
      Safe.transact(
        fn ->
          from(a in Account, where: a.id == ^account_id and a.is_disabled, select: a)
          |> Safe.unscoped()
          |> Safe.delete_all(timeout: :infinity)
          |> case do
            {1, [account]} -> queue_follow_up_jobs(account)
            {0, []} -> {:ok, :noop}
          end
        end,
        timeout: :infinity
      )
    end

    defp queue_follow_up_jobs(account) do
      with {:ok, _job} <- maybe_insert_delete_subscription_job(account),
           {:ok, _job} <- Portal.Avatars.DeleteAccount.insert(account.id),
           {:ok, _job} <- Portal.Workers.DeleteDeviceCA.insert(account.id) do
        {:ok, :deleted}
      end
    end

    defp maybe_insert_delete_subscription_job(%Account{} = account) do
      customer_id =
        get_in(account, [Access.key(:metadata), Access.key(:stripe), Access.key(:customer_id)])

      if customer_id do
        %{"customer_id" => customer_id}
        |> DeleteSubscription.new()
        |> Oban.insert()
      else
        {:ok, nil}
      end
    end
  end
end
