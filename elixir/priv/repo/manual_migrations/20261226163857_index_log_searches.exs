defmodule Portal.Repo.Migrations.IndexLogSearches do
  use Ecto.Migration

  @disable_ddl_transaction true

  def up do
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

    index_partitions(
      "flow_logs",
      "flow_logs_initiator_actor_id_index",
      "(initiator_actor_id)"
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

  # PostgreSQL cannot build a partitioned index concurrently, but it can build
  # one on each partition and attach it. Writes continue during each build, and
  # a rerun resumes.
  defp index_partitions(table, index, definition) do
    execute("""
    DO $$
    BEGIN
      PERFORM set_config('lock_timeout', '5s', true);
      CREATE INDEX IF NOT EXISTS #{index} ON ONLY #{table} #{definition};
    END $$
    """)

    # A partition attached after this point gets the index automatically.
    flush()

    for [partition, child, valid] <- unindexed_partitions(table, index) do
      # A failed concurrent build leaves an invalid index behind.
      if valid == false do
        execute("DROP INDEX CONCURRENTLY IF EXISTS #{child}")
      end

      if valid != true do
        execute("CREATE INDEX CONCURRENTLY #{child} ON #{partition} #{definition}")
      end

      execute("""
      DO $$
      BEGIN
        PERFORM set_config('lock_timeout', '5s', true);
        ALTER INDEX #{index} ATTACH PARTITION #{child};
      END $$
      """)
    end
  end

  defp unindexed_partitions(table, index) do
    repo().query!("""
    SELECT c.relname, child.name, x.indisvalid
    FROM pg_inherits i
    JOIN pg_class c ON c.oid = i.inhrelid
    CROSS JOIN LATERAL (SELECT '#{index}_' || c.oid AS name) child
    LEFT JOIN pg_index x ON x.indrelid = c.oid AND x.indexrelid = to_regclass(child.name)
    WHERE i.inhparent = '#{table}'::regclass
      AND NOT EXISTS (
        SELECT 1
        FROM pg_inherits ii
        JOIN pg_index attached ON attached.indexrelid = ii.inhrelid
        WHERE ii.inhparent = '#{index}'::regclass AND attached.indrelid = c.oid
      )
    ORDER BY c.relname
    """).rows
  end
end
