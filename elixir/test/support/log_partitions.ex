defmodule Portal.Test.LogPartitions do
  @moduledoc """
  Gives each log table a single partition that covers all time.

  Postgres opens every partition to plan a query on a partitioned table, so a
  few hundred daily partitions make each log query in a test take longer to
  plan than to run. One partition also accepts any date a test uses.

  It is the default partition, so that a migration or another branch on the same
  database can still add daily partitions.

  Tests of the partition maintenance build their own daily partitions.
  """

  alias Portal.Repo

  @tables ~w[flow_logs session_logs api_request_logs change_logs]

  def collapse! do
    Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
      Enum.each(@tables, &collapse!/1)
    end)
  end

  defp collapse!(table) do
    name = "#{table}_default"

    partitions =
      Repo.query!(
        "SELECT inhrelid::regclass::text FROM pg_inherits WHERE inhparent = $1::text::regclass",
        [table],
        log: false
      ).rows
      |> List.flatten()

    if partitions != [name] do
      Repo.transaction(
        fn ->
          if partitions != [] do
            Repo.query!("DROP TABLE #{Enum.join(partitions, ", ")}", [], log: false)
          end

          Repo.query!(
            "CREATE TABLE #{name} PARTITION OF #{table} DEFAULT",
            [],
            log: false
          )
        end,
        timeout: :infinity
      )
    end
  end
end
