defmodule Portal.Workers.DeleteExpiredPolicyAuthorizations do
  @moduledoc """
  Oban worker that deletes expired policy authorizations and the ones of
  disabled actors. The actor change hook deletes the latter when the actor is
  disabled; this also catches authorizations still queued at that time.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [period: :infinity, states: :incomplete]

  alias __MODULE__.Database

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{attempt: 1}) do
    # Snooze 30s on first attempt to avoid deadlocks with DeleteExpiredClientTokens
    # which runs at the start of every 5th minute and cascades deletes to this table
    {:snooze, 30}
  end

  def perform(_job) do
    {expired, nil} = Database.delete_expired_policy_authorizations()

    Logger.info("Deleted #{expired} expired policy authorizations")

    {disabled, nil} = Database.delete_disabled_actor_policy_authorizations()

    Logger.info("Deleted #{disabled} policy authorizations of disabled actors")

    :ok
  end

  defmodule Database do
    import Ecto.Query
    alias Portal.{PolicyAuthorization, Safe}

    def delete_expired_policy_authorizations do
      from(pa in PolicyAuthorization, as: :policy_authorizations)
      |> where([policy_authorizations: pa], pa.expires_at <= ^DateTime.utc_now())
      |> Safe.unscoped()
      |> Safe.delete_all()
    end

    # Runs every minute and disabled actors keep their client tokens, so it starts from the
    # disabled actors and looks up each one's tokens, keeping the work proportional to them.
    # OFFSET 0 stops the planner from flattening the lateral lookup into a hash join over
    # every token.
    def delete_disabled_actor_policy_authorizations do
      {:ok, %Postgrex.Result{num_rows: count}} =
        Safe.unscoped()
        |> Safe.query(
          """
          DELETE FROM policy_authorizations AS pa
          USING actors AS a,
            LATERAL (
              SELECT t.id
              FROM device_tokens AS t
              WHERE t.account_id = a.account_id AND t.actor_id = a.id
              OFFSET 0
            ) AS t
          WHERE a.is_disabled
            AND pa.account_id = a.account_id
            AND pa.token_id = t.id
          """,
          []
        )

      {count, nil}
    end
  end
end
