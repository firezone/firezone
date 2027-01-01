defmodule Portal.Workers.OutdatedGateways do
  @moduledoc """
  Oban worker that checks for outdated gateways and sends notifications.
  Scheduled via cron: every minute in dev, Sundays at 9am in prod.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [period: :infinity, states: :incomplete]

  require Logger

  alias __MODULE__.Database
  alias Portal.{Billing, Device, Mailer}

  @impl Oban.Worker
  def perform(_job) do
    run_check()
    :ok
  end

  defp run_check do
    latest_version = Portal.ComponentReleases.gateway_version()

    Database.all_accounts_pending_notification!()
    |> Enum.reject(&dormant?/1)
    |> Enum.each(fn account ->
      incompatible_client_count = Database.count_incompatible_for(account, latest_version)

      all_online_gateways_for_account(account)
      |> Enum.reject(& &1.auto_upgrade_enabled)
      |> Enum.filter(&Device.gateway_outdated?/1)
      |> send_notifications(account, incompatible_client_count)
    end)
  end

  # Dropped before anything is sent so the last sent time stays unset and the
  # account is notified the first time it comes back.
  defp dormant?(account) do
    not Billing.paid_plan?(account) and not Database.account_active?(account.id)
  end

  defp all_online_gateways_for_account(account) do
    online_ids = Portal.Presence.Devices.online_ids(account.id, :gateway)

    Database.all_gateways_for_account!(account)
    |> Enum.filter(&(&1.id in online_ids))
  end

  defp send_notifications([], _account, _incompatible_client_count) do
    Logger.debug("No outdated gateways for account")
  end

  defp send_notifications(gateways, account, incompatible_client_count) do
    account
    |> Database.all_admins_for_account!()
    |> Enum.each(&send_email(account, gateways, incompatible_client_count, &1))

    account
    |> Ecto.Changeset.change(outdated_gateway_last_sent_at: DateTime.utc_now())
    |> Database.update_account()
  end

  defp send_email(account, gateways, incompatible_client_count, admin) do
    Mailer.Notifications.outdated_gateway_email(
      account,
      gateways,
      incompatible_client_count,
      admin
    )
    |> Mailer.enqueue()
    |> case do
      {:ok, _result} ->
        :ok

      {:error, reason} ->
        Logger.error("Failed to enqueue outdated gateway email",
          account_id: account.id,
          actor_id: admin.id,
          reason: inspect(reason)
        )
    end
  end

  defmodule Database do
    import Ecto.Query
    alias Portal.Safe
    alias Portal.Device

    def all_accounts_pending_notification! do
      from(a in Portal.Account,
        where:
          is_nil(a.outdated_gateway_last_sent_at) or
            a.outdated_gateway_last_sent_at < ago(24, "hour")
      )
      |> Safe.unscoped()
      |> Safe.all()
    end

    def account_active?(account_id) do
      from(sl in Portal.SessionLog, where: sl.account_id == ^account_id)
      |> Safe.unscoped()
      |> Safe.exists?()
    end

    def all_admins_for_account!(account) do
      from(a in Portal.Actor, as: :actors)
      |> where([actors: a], a.is_disabled == false)
      |> where([actors: a], a.account_id == ^account.id)
      |> where([actors: a], a.type == :account_admin_user)
      |> where(
        [actors: a],
        fragment(
          "COALESCE(NULLIF(?->'notifications'->'outdated_gateways', 'null') @> '[\"email\"]', true)",
          a.preferences
        )
      )
      |> Safe.unscoped()
      |> Safe.all()
    end

    def update_account(changeset) do
      changeset
      |> Safe.unscoped()
      |> Safe.update()
    end

    def count_incompatible_for(account, gateway_version) do
      %{major: g_major, minor: g_minor} = Version.parse!(gateway_version)

      from(d in Device, as: :devices)
      |> where([devices: d], d.type == :client)
      |> where([devices: d], d.account_id == ^account.id)
      |> where([devices: d], d.last_seen_at > ago(1, "week"))
      |> where(
        [devices: d],
        fragment("split_part(?, '.', 1)::int", d.last_seen_version) < ^g_major or
          (fragment("split_part(?, '.', 1)::int", d.last_seen_version) == ^g_major and
             fragment("split_part(?, '.', 2)::int", d.last_seen_version) <= ^(g_minor - 2))
      )
      |> where(
        [devices: d],
        exists(
          from(da in Portal.DeviceActor,
            join: a in Portal.Actor,
            on: a.account_id == da.account_id and a.id == da.actor_id,
            where:
              da.account_id == parent_as(:devices).account_id and
                da.device_id == parent_as(:devices).id and
                a.is_disabled == false
          )
        )
      )
      |> Safe.unscoped()
      |> Safe.aggregate(:count)
    end

    def all_gateways_for_account!(account) do
      from(g in Device,
        where: g.type == :gateway,
        where: g.account_id == ^account.id
      )
      |> Safe.unscoped()
      |> Safe.all()
    end
  end
end
