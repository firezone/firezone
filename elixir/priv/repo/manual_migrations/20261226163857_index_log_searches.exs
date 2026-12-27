defmodule Portal.Repo.Migrations.IndexLogSearches do
  use Ecto.Migration

  @disable_ddl_transaction true

  def up do
    index_partitions(
      "flow_logs",
      "flow_logs_initiator_actor_id_index",
      "(initiator_actor_id)"
    )

    index_partitions(
      "session_logs",
      "session_logs_subject_actor_id_index",
      "((subject->>'actor_id'))"
    )

    index_partitions(
      "change_logs",
      "change_logs_with_subject_index",
      "(account_id, timestamp, log_id) WHERE subject IS NOT NULL"
    )

    # Autovacuum never analyzes old partitions again, so they would have no
    # statistics for the indexed expression.
    execute("ANALYZE session_logs")
  end

  def down do
    drop_index("change_logs_with_subject_index")
    drop_index("session_logs_subject_actor_id_index")
    drop_index("flow_logs_initiator_actor_id_index")
  end

  defp drop_index(index) do
    execute("""
    DO $$
    BEGIN
      PERFORM set_config('lock_timeout', '5s', true);
      DROP INDEX IF EXISTS #{index};
    END $$
    """)
  end

  # A partitioned index cannot be built concurrently. Committing after each
  # partition blocks writes to one day at a time, and a rerun resumes.
  defp index_partitions(table, index, definition) do
    execute("""
    DO $$
    DECLARE
      partition record;
      child text;
    BEGIN
      PERFORM set_config('lock_timeout', '5s', true);
      CREATE INDEX IF NOT EXISTS #{index} ON ONLY #{table} #{definition};
      COMMIT;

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
        EXECUTE format('CREATE INDEX %I ON %I %s', child, partition.relname, $def$#{definition}$def$);
        EXECUTE format('ALTER INDEX #{index} ATTACH PARTITION %I', child);
        COMMIT;
      END LOOP;
    END $$
    """)
  end
end
