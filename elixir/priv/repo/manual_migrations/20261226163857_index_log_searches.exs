defmodule Portal.Repo.Migrations.IndexLogSearches do
  use Ecto.Migration

  @disable_ddl_transaction true

  def up do
    create_if_not_exists(index(:flow_logs, [:initiator_actor_id], only: true))

    create_if_not_exists(
      index(:session_logs, ["(subject->>'actor_id')"],
        name: :session_logs_subject_actor_id_index,
        only: true
      )
    )

    create_if_not_exists(
      index(:change_logs, [:account_id, :timestamp, :log_id],
        name: :change_logs_with_subject_index,
        where: "subject IS NOT NULL",
        only: true
      )
    )

    index_partitions("flow_logs", "flow_logs_initiator_actor_id_index")
    index_partitions("session_logs", "session_logs_subject_actor_id_index")
    index_partitions("change_logs", "change_logs_with_subject_index")

    # Autovacuum never analyzes old partitions again, so they would have no
    # statistics for the indexed expression.
    execute("ANALYZE session_logs")
  end

  def down do
    drop_if_exists(index(:change_logs, [], name: :change_logs_with_subject_index))
    drop_if_exists(index(:session_logs, [], name: :session_logs_subject_actor_id_index))
    drop_if_exists(index(:flow_logs, [:initiator_actor_id]))
  end

  # A partitioned index cannot be built concurrently. Committing after each
  # partition blocks writes to one day at a time, and a rerun resumes.
  defp index_partitions(table, index) do
    execute("""
    DO $$
    DECLARE
      partition record;
      child text;
      definition text := substring(pg_get_indexdef('#{index}'::regclass) FROM ' USING .*$');
    BEGIN
      FOR partition IN
        SELECT c.oid, c.relname
        FROM pg_inherits i
        JOIN pg_class c ON c.oid = i.inhrelid
        WHERE i.inhparent = '#{table}'::regclass
          AND NOT EXISTS (
            SELECT 1
            FROM pg_inherits ii
            JOIN pg_index x ON x.indexrelid = ii.inhrelid
            WHERE ii.inhparent = '#{index}'::regclass AND x.indrelid = c.oid
          )
        ORDER BY c.relname
      LOOP
        PERFORM set_config('lock_timeout', '5s', true);
        child := '#{index}_' || partition.oid;
        EXECUTE format('CREATE INDEX %I ON %I %s', child, partition.relname, definition);
        EXECUTE format('ALTER INDEX #{index} ATTACH PARTITION %I', child);
        COMMIT;
      END LOOP;
    END $$
    """)
  end
end
