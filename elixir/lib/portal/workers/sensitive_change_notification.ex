defmodule Portal.Workers.SensitiveChangeNotification do
  @moduledoc """
  Tells the admins of an account that a change which needs a recent sign-in was
  made in the admin portal, such as a new auth provider or API token. Each admin
  chooses which of these they get in their notification preferences.

  The notification says what kind of thing changed and how, never what the thing
  is called. Who made the change is shown only in part: a masked email, the first
  half of the IP address, a rough location and the user agent. They are masked
  before the job is stored, so the job holds no full email or IP address.
  """

  use Oban.Worker, queue: :default, max_attempts: 3

  require Logger

  alias __MODULE__.Database
  alias Portal.Actor.Preferences
  alias Portal.Authentication.Subject
  alias Portal.Mailer

  @notifications Preferences.sensitive_change_notifications()
  @actions [:created, :updated, :deleted]

  @type action :: :created | :updated | :deleted

  @doc """
  Queues the notification for a change. Changes that have no notification of
  their own, such as group memberships, are skipped.
  """
  @spec enqueue(Subject.t(), atom(), action(), non_neg_integer()) :: :ok
  def enqueue(%Subject{} = subject, notification, action, count)
      when notification in @notifications and action in @actions and count > 0 do
    %{
      account_id: subject.account.id,
      notification: notification,
      action: action,
      count: count,
      changed_by: %{
        email: mask_email(subject.actor.email),
        remote_ip: redact_ip(subject.context.remote_ip),
        location: format_location(subject.context),
        user_agent: subject.context.user_agent || "Unknown"
      }
    }
    |> new()
    |> Database.insert_job()

    :ok
  end

  def enqueue(%Subject{}, _notification, _action, _count), do: :ok

  @impl Oban.Worker
  def perform(%Oban.Job{args: args, inserted_at: inserted_at}) do
    %{
      "account_id" => account_id,
      "notification" => notification,
      "action" => action,
      "count" => count,
      "changed_by" => changed_by
    } = args

    changed_by = %{
      email: changed_by["email"],
      remote_ip: changed_by["remote_ip"],
      location: changed_by["location"],
      user_agent: changed_by["user_agent"]
    }

    notification = Enum.find(@notifications, &(Atom.to_string(&1) == notification))
    action = Enum.find(@actions, &(Atom.to_string(&1) == action))

    with %Portal.Account{} = account <- Database.fetch_account(account_id) do
      account
      |> Database.all_admins_for_account(notification)
      |> Enum.each(&send_email(account, notification, action, count, changed_by, inserted_at, &1))
    end

    :ok
  end

  defp send_email(account, notification, action, count, changed_by, occurred_at, admin) do
    account
    |> Mailer.Notifications.sensitive_change_email(
      notification,
      action,
      count,
      changed_by,
      occurred_at,
      admin
    )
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

  # Keeps up to three characters of the part before the @, but never all of it.
  defp mask_email(email) when is_binary(email) do
    case String.split(email, "@", parts: 2) do
      [local, domain] ->
        "#{String.slice(local, 0, min(3, String.length(local) - 1))}***@#{domain}"

      _other ->
        "***"
    end
  end

  defp mask_email(_email), do: "Unknown"

  defp redact_ip({a, b, _c, _d}), do: "#{a}.#{b}.*.*"

  defp redact_ip({a, b, c, d, _e, _f, _g, _h}),
    do: Enum.map_join([a, b, c, d], ":", &Integer.to_string(&1, 16)) <> ":*:*:*:*"

  defp redact_ip(_remote_ip), do: "Unknown"

  defp format_location(context) do
    case [context.remote_ip_location_city, context.remote_ip_location_region]
         |> Enum.reject(&is_nil/1)
         |> Enum.join(", ") do
      "" -> "Unknown"
      location -> location
    end
  end

  defmodule Database do
    import Ecto.Query
    alias Portal.Safe

    # Oban.insert/1 writes through Oban's own repo and pool, outside the
    # transaction of the change. Writing the job through Portal.Repo puts it in
    # that transaction, so it is sent only if the change commits.
    def insert_job(changeset) do
      {:ok, job} =
        changeset
        |> Safe.unscoped()
        |> Safe.insert()

      job
    end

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
