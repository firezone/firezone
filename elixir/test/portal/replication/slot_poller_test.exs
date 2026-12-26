defmodule Portal.Replication.SlotPollerTest do
  use Portal.DataCase, async: true

  import Portal.Test.Assertions

  alias Portal.Replication.SlotPoller

  # Forwards every callback to the test process. The test pid travels via the
  # Portal.Config process-dictionary override, resolved from the poller
  # process through its $ancestors chain.
  defmodule TestConsumer do
    @behaviour Portal.Replication.SlotPoller

    @impl true
    def init_state(config) do
      test_pid = Portal.Config.get_env(:portal, :slot_poller_test_pid)
      send(test_pid, :init_state)
      %{test_pid: test_pid, slot: config.slot_name}
    end

    @impl true
    def on_begin(state, msg) do
      send(state.test_pid, {:begin, msg.final_lsn})
      state
    end

    @impl true
    def on_logical_message(state, msg) do
      send(state.test_pid, {:logical_message, msg.prefix, msg.content, msg.transactional})
      state
    end

    @impl true
    def on_write(state, lsn, op, table, old_data, data) do
      # Simulates a hook whose inner transaction rolls back as part of normal
      # operation; the poll cycle must tolerate it
      if data && data["val"] == "rollback" do
        {:error, :poison} = Portal.Repo.transaction(fn -> Portal.Repo.rollback(:poison) end)
      end

      send(state.test_pid, {:write, lsn, op, table, old_data, data})

      # Simulates a consumer raising undefined_object (42704) for something
      # that is not the slot or the publication
      if data && data["val"] == "undefined-object" do
        Portal.Repo.query!("SELECT NULL::nonexistent_type", [])
      end

      # Simulates the 55000 Postgres raises when peeking an invalidated slot
      if data && data["val"] == "invalidated" do
        raise %Postgrex.Error{
          postgres: %{
            code: :object_not_in_prerequisite_state,
            message: ~s(can no longer access replication slot "#{state.slot}")
          }
        }
      end

      # Simulates an unrelated 55000 that does not name the slot
      if data && data["val"] == "prerequisite-state" do
        raise %Postgrex.Error{
          postgres: %{
            code: :object_not_in_prerequisite_state,
            message: "recovery is in progress"
          }
        }
      end

      state
    end

    @impl true
    def flush(state) do
      send(state.test_pid, :flush)
      state
    end
  end

  # Every test runs the poller through this repo. Slot creation becomes a copy
  # of a template slot, since a new slot waits for every open transaction on
  # the server and async tests keep theirs open.
  defmodule TestRepo do
    def query!(statement, params, opts \\ []) do
      if String.contains?(statement, "pg_create_logical_replication_slot") do
        Portal.Test.LogicalSlots.create!(hd(params))
        %Postgrex.Result{command: :select, columns: [], rows: [], num_rows: 0}
      else
        maybe_pause_before_advance(statement)
        Portal.Repo.query!(statement, params, opts)
      end
    end

    defdelegate query(statement, params, opts \\ []), to: Portal.Repo

    defp maybe_pause_before_advance(statement) do
      control = Portal.Config.get_env(:portal, :slot_poller_test_advance_control)

      if (String.contains?(statement, "pg_replication_slot_advance") and
            control) &&
           :atomics.compare_exchange(control, 1, 1, 2) == :ok do
        test_pid = Portal.Config.get_env(:portal, :slot_poller_test_pid)
        send(test_pid, {:before_advance, self()})

        receive do
          :continue_advance -> :ok
        end
      end
    end
  end

  setup do
    uid = System.unique_integer([:positive])
    slot = "test_poller_slot_#{uid}"
    publication = "test_poller_pub_#{uid}"
    table = "test_poller_tbl_#{uid}"
    prefix = "test_prefix_#{uid}"
    region = "test_region_#{uid}"

    # Non-sandboxed connection: its DDL and writes commit for real so they
    # reach the WAL, unlike sandboxed writes which never commit. The slot is
    # copied after the publication exists, so it only decodes later changes.
    aux = start_supervised!({Postgrex, aux_config()})
    Postgrex.query!(aux, "CREATE TABLE #{table} (id int PRIMARY KEY, val text)", [])
    Postgrex.query!(aux, "CREATE PUBLICATION #{publication} FOR TABLE #{table}", [])
    Portal.Test.LogicalSlots.create!(slot)

    on_exit(fn ->
      {:ok, cleanup} = Postgrex.start_link(aux_config())
      Postgrex.query(cleanup, "SELECT pg_drop_replication_slot($1)", [slot])
      Postgrex.query(cleanup, "DROP PUBLICATION IF EXISTS #{publication}", [])
      Postgrex.query(cleanup, "DROP TABLE IF EXISTS #{table}", [])
      GenServer.stop(cleanup)
    end)

    # Base app env so put_env_override can merge; constant, so concurrent
    # tests writing it is benign.
    Application.put_env(:portal, TestConsumer, [])

    Portal.Config.put_env_override(:slot_poller_test_pid, self())

    Portal.Config.put_env_override(TestConsumer,
      repo: TestRepo,
      replication_slot_name: slot,
      publication_name: publication,
      table_subscriptions: [table],
      region: region,
      poll_interval: 25,
      # The first setup attempt can race the sandbox allowance in
      # start_poller!/1, so retry quickly instead of production's 5s
      setup_retry_interval: 25,
      batch_size: 500,
      warning_threshold: :timer.minutes(5),
      error_threshold: :timer.minutes(10)
    )

    %{
      aux: aux,
      slot: slot,
      publication: publication,
      table: table,
      prefix: prefix,
      region: region
    }
  end

  test "polls the slot and dispatches decoded changes", %{
    aux: aux,
    slot: slot,
    table: table,
    prefix: prefix
  } do
    start_poller!()

    Postgrex.query!(aux, "INSERT INTO #{table} (id, val) VALUES (1, 'hello')", [])
    Postgrex.query!(aux, "SELECT pg_logical_emit_message(true, $1, 'payload')", [prefix])

    assert_receive {:write, lsn, :insert, ^table, nil, %{"id" => "1", "val" => "hello"}}, 5000
    assert_receive {:logical_message, ^prefix, "payload", true}, 5000
    assert_receive :flush, 5000
    assert is_integer(lsn) and lsn > 0

    # The slot advances past the processed batch, so nothing replays
    wait_for(fn ->
      %{rows: [[confirmed]]} =
        Postgrex.query!(
          aux,
          "SELECT (confirmed_flush_lsn - '0/0'::pg_lsn)::bigint FROM pg_replication_slots WHERE slot_name = $1",
          [slot]
        )

      assert confirmed > lsn
    end)
  end

  test "dispatches updates and deletes with old tuple data", %{
    aux: aux,
    table: table
  } do
    start_poller!()

    Postgrex.query!(aux, "INSERT INTO #{table} (id, val) VALUES (2, 'before')", [])
    Postgrex.query!(aux, "UPDATE #{table} SET val = 'after' WHERE id = 2", [])
    Postgrex.query!(aux, "DELETE FROM #{table} WHERE id = 2", [])

    assert_receive {:write, _, :insert, ^table, nil, %{"val" => "before"}}, 5000
    assert_receive {:write, _, :update, ^table, _old, %{"val" => "after"}}, 5000
    assert_receive {:write, _, :delete, ^table, old_data, nil}, 5000
    assert old_data["id"] == "2"
  end

  test "fills unchanged out-of-line values in updates from the old tuple", %{
    aux: aux,
    table: table
  } do
    start_poller!()

    Postgrex.query!(aux, "ALTER TABLE #{table} ALTER COLUMN val SET STORAGE EXTERNAL", [])

    Postgrex.query!(
      aux,
      "INSERT INTO #{table} (id, val) SELECT 5, string_agg(md5(i::text), '') FROM generate_series(1, 300) i",
      []
    )

    Postgrex.query!(aux, "UPDATE #{table} SET id = 6 WHERE id = 5", [])

    assert_receive {:write, _, :insert, ^table, nil, %{"val" => val}}, 5000
    assert byte_size(val) == 9600

    assert_receive {:write, _, :update, ^table, %{"id" => "5", "val" => ^val},
                    %{"id" => "6", "val" => ^val}},
                   5000
  end

  test "keeps unchanged out-of-line values marked when the old tuple is not replicated", %{
    aux: aux,
    table: table
  } do
    start_poller!()

    Postgrex.query!(aux, "ALTER TABLE #{table} REPLICA IDENTITY DEFAULT", [])
    Postgrex.query!(aux, "ALTER TABLE #{table} ALTER COLUMN val SET STORAGE EXTERNAL", [])

    Postgrex.query!(
      aux,
      "INSERT INTO #{table} (id, val) SELECT 7, string_agg(md5(i::text), '') FROM generate_series(1, 300) i",
      []
    )

    Postgrex.query!(aux, "UPDATE #{table} SET id = 8 WHERE id = 7", [])

    assert_receive {:write, _, :update, ^table, nil, %{"id" => "8", "val" => :unchanged_toast}},
                   5000
  end

  test "dispatches transactions in commit order with the commit LSN", %{
    aux: aux,
    table: table
  } do
    start_poller!()

    {:ok, _} =
      Postgrex.transaction(aux, fn conn ->
        Postgrex.query!(conn, "INSERT INTO #{table} (id, val) VALUES (20, 'first-written')", [])
        Postgrex.query!(aux, "INSERT INTO #{table} (id, val) VALUES (21, 'first-committed')", [])
      end)

    assert_receive {:begin, first_commit_lsn}, 5000
    assert_receive {:write, first_committed_lsn, :insert, ^table, nil, %{"id" => "21"}}, 5000
    assert_receive {:begin, second_commit_lsn}, 5000
    assert_receive {:write, first_written_lsn, :insert, ^table, nil, %{"id" => "20"}}, 5000

    assert first_written_lsn < first_committed_lsn
    assert first_commit_lsn < second_commit_lsn
  end

  test "does not poll while another session holds the leadership lock", %{
    aux: aux,
    slot: slot,
    table: table,
    region: region
  } do
    test_pid = self()

    # Hold the poller's advisory lock from a separate database session
    holder =
      Task.async(fn ->
        Postgrex.transaction(aux, fn conn ->
          %{rows: [[true]]} =
            Postgrex.query!(conn, "SELECT pg_try_advisory_xact_lock(hashtext($1))", [
              "#{slot}/#{region}"
            ])

          send(test_pid, :locked)

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive :locked, 5000

    start_poller!()
    Postgrex.query!(aux, "INSERT INTO #{table} (id, val) VALUES (3, 'once')", [])

    refute_receive {:write, _, :insert, ^table, nil, %{"id" => "3"}}, 500

    send(holder.pid, :release)
    Task.await(holder)

    assert_receive {:write, _, :insert, ^table, nil, %{"id" => "3"}}, 5000
    refute_receive {:write, _, :insert, ^table, nil, %{"id" => "3"}}, 500
  end

  test "holds leadership while advancing the slot", %{
    aux: aux,
    slot: slot,
    region: region
  } do
    control = :atomics.new(1, [])
    Portal.Config.put_env_override(:slot_poller_test_advance_control, control)

    poller = start_poller!()
    :atomics.put(control, 1, 1)

    assert_receive {:before_advance, ^poller}, 5000

    key = "#{slot}/#{region}"

    %{rows: [[locked?]]} =
      Postgrex.query!(aux, "SELECT pg_try_advisory_lock(hashtext($1))", [key])

    if locked? do
      Postgrex.query!(aux, "SELECT pg_advisory_unlock(hashtext($1))", [key])
    end

    send(poller, :continue_advance)

    refute locked?
    assert :sys.get_state(poller).consumer_state
  end

  test "consumer-internal transaction rollbacks do not abort the cycle", %{
    aux: aux,
    slot: slot,
    table: table
  } do
    start_poller!()

    Postgrex.query!(aux, "INSERT INTO #{table} (id, val) VALUES (5, 'rollback')", [])

    assert_receive {:write, lsn, :insert, ^table, nil, %{"id" => "5"}}, 5000

    # The batch still flushes and the slot advances past it
    wait_for(fn ->
      %{rows: [[confirmed]]} =
        Postgrex.query!(
          aux,
          "SELECT (confirmed_flush_lsn - '0/0'::pg_lsn)::bigint FROM pg_replication_slots WHERE slot_name = $1",
          [slot]
        )

      assert confirmed > lsn
    end)
  end

  test "recreates the slot when it is dropped at runtime", %{
    aux: aux,
    slot: slot,
    table: table
  } do
    start_poller!()
    assert_receive :init_state, 5000

    Postgrex.query!(aux, "INSERT INTO #{table} (id, val) VALUES (6, 'before-drop')", [])
    assert_receive {:write, _, :insert, ^table, nil, %{"id" => "6"}}, 5000

    # The drop can race an in-flight peek that holds the slot active; retry
    wait_for(fn ->
      assert {:ok, _} = Postgrex.query(aux, "SELECT pg_drop_replication_slot($1)", [slot])
    end)

    # Recreation went through setup, which re-initialized the consumer
    assert_receive :init_state, 5000

    Postgrex.query!(aux, "INSERT INTO #{table} (id, val) VALUES (7, 'after-recreate')", [])

    assert_receive {:write, _, :insert, ^table, nil, %{"id" => "7", "val" => "after-recreate"}},
                   5000
  end

  test "unrelated undefined_object errors replay instead of re-running setup", %{
    aux: aux,
    table: table
  } do
    start_poller!()
    assert_receive :init_state, 5000

    Postgrex.query!(aux, "INSERT INTO #{table} (id, val) VALUES (8, 'undefined-object')", [])

    # The failed cycle replays through the ordinary error path
    assert_receive {:write, _, :insert, ^table, nil, %{"id" => "8"}}, 5000
    assert_receive {:write, _, :insert, ^table, nil, %{"id" => "8"}}, 5000
    refute_receive :init_state, 500
  end

  test "advances an idle slot past WAL from outside the publication", %{
    aux: aux,
    slot: slot,
    table: table
  } do
    # Unpublished-table WAL never shows up in a peek, so only the idle
    # (empty-batch) advance can move the slot past it
    Postgrex.query!(aux, "CREATE TABLE #{table}_idle (id int)", [])
    Postgrex.query!(aux, "INSERT INTO #{table}_idle VALUES (1)", [])

    on_exit(fn ->
      {:ok, cleanup} = Postgrex.start_link(aux_config())
      Postgrex.query(cleanup, "DROP TABLE IF EXISTS #{table}_idle", [])
      GenServer.stop(cleanup)
    end)

    %{rows: [[target]]} =
      Postgrex.query!(aux, "SELECT (pg_current_wal_flush_lsn() - '0/0'::pg_lsn)::bigint", [])

    # Started only now, so its first cycle captures an advance position at or
    # past target. A cycle already in flight would land short of it.
    start_poller!()
    assert_receive :init_state, 5000

    wait_for(
      fn ->
        %{rows: [[confirmed]]} =
          Postgrex.query!(
            aux,
            "SELECT (confirmed_flush_lsn - '0/0'::pg_lsn)::bigint FROM pg_replication_slots WHERE slot_name = $1",
            [slot]
          )

        assert confirmed >= target
      end,
      5
    )
  end

  test "drops and recreates the slot after it was invalidated", %{aux: aux, table: table} do
    start_poller!()
    assert_receive :init_state, 5000

    Postgrex.query!(aux, "INSERT INTO #{table} (id, val) VALUES (9, 'invalidated')", [])
    assert_receive {:write, _, :insert, ^table, nil, %{"id" => "9"}}, 5000

    # Setup re-ran: the slot was dropped and recreated past the poisoned
    # batch, so it does not replay
    assert_receive :init_state, 5000
    refute_receive {:write, _, :insert, ^table, nil, %{"id" => "9"}}, 500

    Postgrex.query!(aux, "INSERT INTO #{table} (id, val) VALUES (10, 'after-invalidation')", [])

    assert_receive {:write, _, :insert, ^table, nil, %{"id" => "10"}}, 5000
  end

  test "unrelated object_not_in_prerequisite_state errors replay instead of re-running setup", %{
    aux: aux,
    table: table
  } do
    start_poller!()
    assert_receive :init_state, 5000

    Postgrex.query!(aux, "INSERT INTO #{table} (id, val) VALUES (11, 'prerequisite-state')", [])

    # The failed cycle replays through the ordinary error path
    assert_receive {:write, _, :insert, ^table, nil, %{"id" => "11"}}, 5000
    assert_receive {:write, _, :insert, ^table, nil, %{"id" => "11"}}, 5000
    refute_receive :init_state, 500
  end

  test "lag is near zero while the poller keeps up", %{aux: aux, table: table} do
    start_poller!()
    Postgrex.query!(aux, "INSERT INTO #{table} (id, val) VALUES (20, 'lag')", [])
    assert_receive {:write, _, :insert, ^table, nil, %{"id" => "20"}}, 5000

    wait_for(fn -> assert processing_lag() < 1 end)
  end

  test "lag keeps growing while a change cannot be processed", %{aux: aux, table: table} do
    start_poller!()
    Postgrex.query!(aux, "INSERT INTO #{table} (id, val) VALUES (21, 'prerequisite-state')", [])

    assert_receive {:write, _, :insert, ^table, nil, %{"id" => "21"}}, 5000
    stuck_since = System.monotonic_time(:millisecond)

    for _ <- 1..3 do
      assert_receive {:write, _, :insert, ^table, nil, %{"id" => "21"}}, 5000
    end

    stuck_ms = System.monotonic_time(:millisecond) - stuck_since
    assert processing_lag() * 1000 >= stuck_ms
  end

  test "counts changes that are skipped because they are too old", %{aux: aux, table: table} do
    attach_skipped_writes()

    config = Portal.Config.fetch_env!(:portal, TestConsumer)
    Portal.Config.put_env_override(TestConsumer, Keyword.put(config, :error_threshold, 0))
    start_poller!()

    Postgrex.query!(aux, "INSERT INTO #{table} (id, val) VALUES (22, 'a'), (23, 'b')", [])

    assert_receive {:writes_skipped, 1, :lag}, 5000
    assert_receive {:writes_skipped, 1, :lag}, 5000
    refute_received {:write, _, :insert, ^table, _, _}
  end

  test "counts an invalidated slot as skipped changes", %{aux: aux, table: table} do
    attach_skipped_writes()
    start_poller!()

    Postgrex.query!(aux, "INSERT INTO #{table} (id, val) VALUES (24, 'invalidated')", [])

    assert_receive {:writes_skipped, 1, :slot_invalidated}, 5000
  end

  test "resumes from retained WAL after a restart", %{
    aux: aux,
    table: table
  } do
    pid = start_poller!()

    stop_supervised!(:poller_1)
    refute Process.alive?(pid)

    # Written while no poller is running; the durable slot retains it
    Postgrex.query!(aux, "INSERT INTO #{table} (id, val) VALUES (4, 'while-down')", [])

    start_poller!(:poller_2)

    assert_receive {:write, _, :insert, ^table, nil, %{"id" => "4", "val" => "while-down"}}, 5000
  end

  test "a node with a cluster adapter and no peers waits for the grace period before consuming",
       %{
         aux: aux,
         table: table
       } do
    Portal.Config.put_env_override(Portal.Cluster, adapter: Portal.Cluster.PostgresStrategy)

    Portal.Config.put_env_override(TestConsumer,
      repo: TestRepo,
      replication_slot_name:
        Portal.Config.fetch_env!(:portal, TestConsumer)[:replication_slot_name],
      publication_name: Portal.Config.fetch_env!(:portal, TestConsumer)[:publication_name],
      table_subscriptions: [table],
      region: Portal.Config.fetch_env!(:portal, TestConsumer)[:region],
      poll_interval: 25,
      setup_retry_interval: 25,
      batch_size: 500,
      warning_threshold: :timer.minutes(5),
      error_threshold: :timer.minutes(10),
      cluster_join_grace: 400
    )

    Postgrex.query!(aux, "INSERT INTO #{table} (id, val) VALUES (7, 'grace')", [])

    start_poller!(:grace_poller)

    refute_receive {:write, _, :insert, ^table, nil, %{"id" => "7"}}, 250
    assert_receive {:write, _, :insert, ^table, nil, %{"id" => "7", "val" => "grace"}}, 5000
  end

  # The consumer label comes from the module that holds TestConsumer.
  defp processing_lag do
    observations = Portal.Telemetry.gauge_observations(:"portal.change_processing.lag")

    Enum.find_value(observations, fn {lag, attrs} ->
      if attrs == %{"change_processing.consumer" => "slot_poller_test"}, do: lag
    end)
  end

  defp attach_skipped_writes do
    test_pid = self()
    handler_id = "test-skipped-writes-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:portal, :change_processing, :writes_skipped],
      fn _event, %{count: count}, metadata, _config ->
        if metadata.consumer == "slot_poller_test" do
          send(test_pid, {:writes_skipped, count, metadata.reason})
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  defp start_poller!(id \\ :poller_1) do
    pid =
      start_supervised!(
        Supervisor.child_spec({SlotPoller, consumer: TestConsumer}, id: id),
        restart: :temporary
      )

    Ecto.Adapters.SQL.Sandbox.allow(Portal.Repo, self(), pid)

    wait_for(fn ->
      assert :sys.get_state(pid).consumer_state
    end)

    pid
  end

  # pool_size 2: the leadership-lock test holds one connection inside a
  # transaction while other queries keep flowing on the second
  defp aux_config do
    Portal.Repo.config()
    |> Keyword.drop([:pool])
    |> Keyword.put(:pool_size, 2)
  end
end
