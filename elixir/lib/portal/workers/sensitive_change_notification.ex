defmodule Portal.Workers.SensitiveChangeNotification do
  @moduledoc """
  Tells the admins of an account that a change which needs a recent sign-in was
  made in the admin portal, such as a new auth provider or API token. Each admin
  chooses which of these they get in their notification preferences.

  The notification says what kind of thing changed and how, never who made the
  change or what the thing is called, so it carries no personal data.
  """

  use Oban.Worker, queue: :default, max_attempts: 3

  require Logger

  alias __MODULE__.Database
  alias Portal.Actor.Preferences
  alias Portal.Mailer

  @notifications Preferences.sensitive_change_notifications()
  @actions [:created, :updated, :deleted]

  @type action :: :created | :updated | :deleted

  @doc """
  Queues the notification for a change. Changes that have no notification of
  their own, such as group memberships, are skipped.
  """
  @spec enqueue(Ecto.UUID.t(), atom(), action(), pos_integer()) :: :ok
  def enqueue(account_id, notification, action, count)
      when notification in @notifications and action in @actions and count > 0 do
    %{account_id: account_id, notification: notification, action: action, count: count}
    |> new()
    |> Oban.insert!()

    :ok
  end

  def enqueue(_account_id, _notification, _action, _count), do: :ok

  @impl Oban.Worker
  def perform(%Oban.Job{args: args, inserted_at: inserted_at}) do
    %{"account_id" => account_id, "notification" => notification, "action" => action, "count" => count} =
      args

    notification = Enum.find(@notifications, &(Atom.to_string(&1) == notification))
    action = Enum.find(@actions, &(Atom.to_string(&1) == action))

    with %Portal.Account{} = account <- Database.fetch_account(account_id) do
      account
      |> Database.all_admins_for_account(notification)
      |> Enum.each(&send_email(account, notification, action, count, inserted_at, &1))
    end

    :ok
  end

  defp send_email(account, notification, action, count, occurred_at, admin) do
    account
    |> Mailer.Notifications.sensitive_change_email(notification, action, count, occurred_at, admin)
    |> Mailer.enqueue()
    |> case do
      {:ok, _result} ->
        :ok

      {:error, reason} ->
        Logger.error("Failed to enqueue sensitive change email",
          account_id: account.id,
          actor_id: admin.id,
          reason: inspect(reason)
        )
    end
  end

  defmodule Database do
    import Ecto.Query
    alias Portal.Safe

    def fetch_account(account_id) do
      from(a in Portal.Account, where: a.id == ^account_id)
      |> Safe.unscoped()
      |> Safe.one()
    end

    def all_admins_for_account(account, notification) do
      from(a in Portal.Actor, as: :actors)
      |> where([actors: a], a.account_id == ^account.id)
      |> where([actors: a], a.type == :account_admin_user)
      |> where([actors: a], a.is_disabled == false)
      |> where(
        [actors: a],
        fragment(
          "COALESCE(NULLIF(?->'notifications'->?, 'null') @> '[\"email\"]', true)",
          a.preferences,
          ^Atom.to_string(notification)
        )
      )
      |> Safe.unscoped()
      |> Safe.all()
    end
  end
end
