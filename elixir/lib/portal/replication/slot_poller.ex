defmodule Portal.Replication.SlotPoller do
  @moduledoc """
  Consumes a logical replication slot by polling PostgreSQL's SQL logical
  decoding interface over a regular pooled connection instead of holding a
  streaming replication-protocol connection.

  Azure Database for PostgreSQL does not support Entra token authentication
  for replication-protocol connections (the server demands SCRAM password auth
  when `replication=database` is requested), so polling is the only way to
  consume logical replication when DATABASE_ENTRA_AUTH is enabled.

  Every poll cycle runs while holding a session advisory lock keyed by slot
  and region, so exactly one process in the cluster consumes each slot with
  the database as the authority — no process-group coordination.
  The cycle deliberately runs outside any wrapping transaction:
  consumer callbacks run arbitrary side effects whose inner transactions may
  legitimately roll back, which would poison an enclosing transaction. Within
  the cycle the poller:

    1. Captures the polled server's flushed (primary) or replayed (standby)
       WAL position, then peeks a batch of pgoutput messages with
       `pg_logical_slot_peek_binary_changes`.
    2. Decodes each message and dispatches it to the consumer callbacks.
    3. Calls `c:flush/1`, which persists or broadcasts the batch's effects.
    4. Advances the slot to the last peeked LSN, or, for an empty batch, to
       the WAL position captured in step 1 so an idle publication does not
       retain WAL. The peek decodes at least up to the captured position, so
       capturing before the peek makes the idle advance safe: anything the
       advance could skip over would have appeared in the peek.

  Advancing the slot is WAL garbage collection, not the acknowledgement: the
  slot never moves before the batch's effects are committed, so a crash
  replays the batch and delivery is at-least-once. Consumers make replay
  harmless with naturally-keyed effects (`Portal.ChangeLogs.Consumer` inserts
  are keyed by LSN with `on_conflict: :nothing`) or idempotent side effects
  (`Portal.Changes.Consumer` broadcasts).

  Setup creates the publication and slot when missing and syncs the
  publication's tables. It re-runs whenever a poll cycle fails because the
  slot or publication no longer exists (Azure Postgres upgrades drop
  replication slots) or because the slot was invalidated (WAL retention
  limits, idle slot timeouts, or a recovery conflict on a standby), dropping
  an invalidated slot and recreating both without a restart; WAL written
  between the drop or invalidation and the recreation is lost.
  """

  use GenServer
  require Logger

  alias __MODULE__.Database
  alias Portal.Replication.Decoder

  @setup_retry_interval :timer.seconds(5)
  @default_poll_interval 500
  @default_batch_size 500
  @default_cluster_join_grace :timer.seconds(15)

  # Bounds a poll cycle and its decoding queries: peek and advance re-decode
  # WAL from the slot's restart_lsn, so a backlogged slot needs far longer
  # than the default 15s query timeout; timing out means the slot never
  # advances and the backlog only grows. Long by design, it only guards
  # against a permanently hung connection.
  @default_processing_timeout :timer.hours(24)

  @doc """
  Builds the consumer's initial state during poller setup. May query the
  database; a raise is retried together with the rest of setup.
  """
  @callback init_state(config :: map()) :: map()

  @callback on_begin(state :: map(), msg :: struct()) :: map()
  @callback on_logical_message(state :: map(), msg :: struct()) :: map()

  @callback on_write(
              state :: map(),
              lsn :: integer(),
              op :: :insert | :update | :delete,
              table :: String.t(),
              old_data :: map() | nil,
              data :: map() | nil
            ) :: map()

  @doc """
  Persists or broadcasts everything accumulated from the current batch. The
  slot is advanced past the batch only after this returns; a raise leaves the
  slot untouched so the batch is replayed.
  """
  @callback flush(state :: map()) :: map()

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @impl true
  def init(opts) do
    consumer = Keyword.fetch!(opts, :consumer)
    config = load_config(consumer)

    # Trap exits so shutdown waits for an in-flight poll cycle instead of
    # killing it mid-checkout, which would disconnect the pooled connection
    Process.flag(:trap_exit, true)

    send(self(), :setup)
    Process.send_after(self(), :status_log, config.status_log_interval)

    label = metric_label(consumer)
    Portal.Telemetry.changes_processed_up_to(label, DateTime.utc_now())

    {:ok,
     %{
       consumer: consumer,
       metric_label: label,
       config: config,
       consumer_state: nil,
       started_at: System.monotonic_time(:millisecond),
       counter: 0,
       warning_threshold_exceeded?: false,
       error_threshold_exceeded?: false
     }}
  end

  @impl true
  def handle_info(:setup, state) do
    case run_setup(state) do
      {:ok, consumer_state} ->
        Logger.info("#{inspect(state.consumer)}: replication slot poller ready",
          slot: state.config.slot_name,
          publication: state.config.publication_name
        )

        send(self(), :poll)
        {:noreply, %{state | consumer_state: consumer_state}}

      {:error, error} ->
        Logger.error("#{inspect(state.consumer)}: failed to set up replication slot, retrying",
          reason: inspect(error)
        )

        Process.send_after(self(), :setup, state.config.setup_retry_interval)
        {:noreply, state}
    end
  end

  def handle_info(:poll, state) do
    case poll(state) do
      {state, :resetup} ->
        send(self(), :setup)
        {:noreply, state}

      {state, drained?} ->
        delay =
          if drained? do
            state.config.poll_interval
          else
            0
          end

        Process.send_after(self(), :poll, delay)
        {:noreply, state}
    end
  end

  def handle_info(:status_log, state) do
    Logger.info(
      "#{inspect(state.consumer)}: Processed #{state.counter} write messages from the WAL stream"
    )

    Process.send_after(self(), :status_log, state.config.status_log_interval)
    {:noreply, state}
  end

  def handle_info(_msg, state) do
    {:noreply, state}
  end

  # A cycle failure keeps the pre-cycle consumer state and leaves the slot
  # unadvanced, so the next cycle replays the same batch. The slot is advanced
  # only after the batch's effects are flushed and while leadership is still
  # held, so another poller cannot peek while the advance has the slot active.
  defp poll(state) do
    if awaiting_cluster?(state) do
      {state, true}
    else
      poll_as_leader(state)
    end
  end

  # With a cluster adapter configured, a node that has not met any peer yet
  # would deliver the changes it consumes to nobody and still advance the
  # slot. It waits for a peer, or for the grace period to pass on a node
  # that is alone.
  defp awaiting_cluster?(state) do
    state.config.cluster_join_grace > 0 and Node.list() == [] and
      System.monotonic_time(:millisecond) - state.started_at < state.config.cluster_join_grace
  end

  defp poll_as_leader(state) do
    Database.with_leadership(lock_key(state.config), state.config.processing_timeout, fn ->
      {state, drained?, ack_lsn} = run_cycle(state)

      if ack_lsn do
        advance(state.config, ack_lsn)
      end

      if drained? do
        Portal.Telemetry.changes_processed_up_to(state.metric_label, DateTime.utc_now())
      end

      {state, drained?}
    end) ||
      {state, true}
  rescue
    error -> handle_poll_error(state, error, __STACKTRACE__)
  end

  defp handle_poll_error(state, error, stacktrace) do
    cond do
      missing_replication_object?(state.config, error) ->
        Logger.warning(
          "#{inspect(state.consumer)}: replication slot or publication is missing, re-running setup",
          reason: inspect(error)
        )

        {state, :resetup}

      invalidated_slot?(state.config, error) ->
        Logger.error(
          "#{inspect(state.consumer)}: replication slot was invalidated, dropping it and re-running setup; WAL since the invalidation is lost",
          reason: inspect(error)
        )

        Portal.Telemetry.change_writes_skipped(state.metric_label, :slot_invalidated)
        drop_slot(state.config)
        {state, :resetup}

      true ->
        Logger.error("#{inspect(state.consumer)}: replication poll cycle failed",
          reason: inspect(error),
          stacktrace: Exception.format_stacktrace(stacktrace)
        )

        {state, true}
    end
  end

  # A 42704 naming our slot or publication means it was dropped out from
  # under us (Azure Postgres upgrades drop replication slots); re-run setup
  # to recreate it instead of peeking a missing slot forever. Consumer
  # callbacks can raise undefined_object for unrelated database objects,
  # which must keep the ordinary replay path.
  defp missing_replication_object?(config, %Postgrex.Error{
         postgres: %{code: :undefined_object, message: message}
       }) do
    String.contains?(message, ~s("#{config.slot_name}")) or
      String.contains?(message, ~s("#{config.publication_name}"))
  end

  defp missing_replication_object?(_config, _error), do: false

  # Postgres invalidates a slot without dropping it (WAL removed under
  # max_slot_wal_keep_size, idle_replication_slot_timeout, or a recovery
  # conflict on a standby); peek and advance then raise 55000 naming the
  # slot, forever, so it must be dropped and recreated. Other 55000s (e.g.
  # "recovery is in progress") never name the slot.
  defp invalidated_slot?(config, %Postgrex.Error{
         postgres: %{code: :object_not_in_prerequisite_state, message: message}
       }) do
    String.contains?(message, ~s("#{config.slot_name}"))
  end

  defp invalidated_slot?(_config, _error), do: false

  defp run_cycle(state) do
    now_lsn = current_wal_lsn(state.config)
    rows = peek(state.config)

    case rows do
      [] ->
        {state, true, now_lsn}

      rows ->
        state = process_batch(state, rows)
        [last_lsn, _data] = List.last(rows)
        {state, length(rows) < state.config.batch_size, last_lsn}
    end
  end

  defp process_batch(state, rows) do
    # pgoutput re-sends Relation messages in every decoding session (one
    # session per peek call), so the relation cache is batch-local.
    {state, _relations} =
      Enum.reduce(rows, {state, %{}}, fn [lsn, data], {state, relations} ->
        data
        |> Decoder.decode_message()
        |> handle_message(lsn, state, relations)
      end)

    %{state | consumer_state: state.consumer.flush(state.consumer_state)}
  end

  defp handle_message(%Decoder.Messages.Relation{} = msg, _lsn, state, relations) do
    relation = %{namespace: msg.namespace, name: msg.name, columns: msg.columns}
    {state, Map.put(relations, msg.id, relation)}
  end

  defp handle_message(%Decoder.Messages.Begin{} = msg, _lsn, state, relations) do
    Portal.Telemetry.changes_processed_up_to(state.metric_label, msg.commit_timestamp)
    state = check_lag(state, msg.commit_timestamp)
    consumer_state = state.consumer.on_begin(state.consumer_state, msg)
    {%{state | consumer_state: consumer_state}, relations}
  end

  defp handle_message(%Decoder.Messages.LogicalMessage{} = msg, _lsn, state, relations) do
    consumer_state = state.consumer.on_logical_message(state.consumer_state, msg)
    {%{state | consumer_state: consumer_state}, relations}
  end

  defp handle_message(%mod{} = msg, lsn, state, relations)
       when mod in [Decoder.Messages.Insert, Decoder.Messages.Update, Decoder.Messages.Delete] do
    state =
      if state.error_threshold_exceeded? do
        Portal.Telemetry.change_writes_skipped(state.metric_label, :lag)
        state
      else
        {op, table, old_data, data} = transform(msg, relations)

        consumer_state =
          state.consumer.on_write(state.consumer_state, lsn, op, table, old_data, data)

        %{state | consumer_state: consumer_state, counter: state.counter + 1}
      end

    {state, relations}
  end

  defp handle_message(%Decoder.Messages.Unsupported{data: data}, _lsn, state, relations) do
    Logger.warning("#{inspect(state.consumer)}: Unsupported message received",
      data: inspect(data)
    )

    {state, relations}
  end

  # Commit/Origin/Truncate/Type carry nothing the consumers need.
  defp handle_message(_msg, _lsn, state, relations) do
    {state, relations}
  end

  defp transform(msg, relations) do
    {op, old_tuple_data, tuple_data} = extract_msg_data(msg)
    {:ok, relation} = Map.fetch(relations, msg.relation_id)

    old_data = zip(old_tuple_data, relation.columns)
    data = zip(tuple_data, relation.columns)

    {op, relation.name, old_data, fill_unchanged_toast(data, old_data)}
  end

  # pgoutput sends an unchanged out-of-line value only in the old tuple, which
  # exists for REPLICA IDENTITY FULL tables. Without it the marker stays.
  defp fill_unchanged_toast(data, old_data) when is_map(data) and is_map(old_data) do
    Map.new(data, fn
      {column, :unchanged_toast} -> {column, unchanged_toast_value(old_data, column)}
      pair -> pair
    end)
  end

  defp fill_unchanged_toast(data, _old_data), do: data

  defp unchanged_toast_value(old_data, column) do
    case Map.get(old_data, column) do
      nil -> :unchanged_toast
      value -> value
    end
  end

  defp extract_msg_data(%Decoder.Messages.Insert{tuple_data: data}), do: {:insert, nil, data}

  defp extract_msg_data(%Decoder.Messages.Update{old_tuple_data: old, tuple_data: data}) do
    {:update, old, data}
  end

  defp extract_msg_data(%Decoder.Messages.Delete{old_tuple_data: old}), do: {:delete, old, nil}

  defp zip(nil, _columns), do: nil

  defp zip(tuple_data, columns) do
    tuple_data
    |> Tuple.to_list()
    |> Enum.zip(columns)
    |> Map.new(&Decoder.decode_value/1)
  end

  # Portal.Changes.Consumer -> "changes"
  defp metric_label(consumer) do
    consumer |> Module.split() |> Enum.at(-2) |> Macro.underscore()
  end

  # Alerts come from the lag and skipped writes metrics, so these only log warnings.
  defp check_lag(state, commit_timestamp) do
    lag_ms = DateTime.diff(DateTime.utc_now(), commit_timestamp, :millisecond)

    state
    |> check_threshold(lag_ms, :warning_threshold_exceeded?, state.config.warning_threshold,
      exceeded_message: "Processing lag exceeds warning threshold",
      recovered_message: "Processing lag is back below warning threshold"
    )
    |> check_threshold(lag_ms, :error_threshold_exceeded?, state.config.error_threshold,
      exceeded_message: "Processing lag exceeds error threshold; skipping side effects!",
      recovered_message: "Processing lag is back below error threshold"
    )
  end

  defp check_threshold(state, lag_ms, flag, threshold, opts) do
    cond do
      lag_ms >= threshold and not Map.fetch!(state, flag) ->
        Logger.warning("#{inspect(state.consumer)}: #{opts[:exceeded_message]}", lag_ms: lag_ms)

        Map.put(state, flag, true)

      lag_ms < threshold and Map.fetch!(state, flag) ->
        Logger.info("#{inspect(state.consumer)}: #{opts[:recovered_message]}", lag_ms: lag_ms)
        Map.put(state, flag, false)

      true ->
        state
    end
  end

  # Setup

  defp run_setup(state) do
    Database.ensure_publication!(state.config)
    ensure_slot!(state.config)
    {:ok, state.consumer.init_state(state.config)}
  rescue
    error -> {:error, error}
  end

  defp ensure_slot!(config) do
    %{rows: exists} =
      config.repo.query!("SELECT 1 FROM pg_replication_slots WHERE slot_name = $1", [
        config.slot_name
      ])

    if exists == [] do
      Logger.info("Creating replication slot #{config.slot_name}")

      # On a standby, creation waits for a running_xacts record from the
      # primary, which can take longer than the default 15s query timeout
      # when the primary is quiet
      config.repo.query!(
        "SELECT pg_create_logical_replication_slot($1, 'pgoutput')",
        [config.slot_name],
        timeout: :timer.minutes(1)
      )
    end

    :ok
  end

  # SQL helpers. LSNs travel as bigints ('0/0'::pg_lsn arithmetic) so they can
  # be compared and stored without a pg_lsn Ecto type.

  defp peek(config) do
    %{rows: rows} =
      config.repo.query!(
        """
        SELECT (lsn - '0/0'::pg_lsn)::bigint, data
        FROM pg_logical_slot_peek_binary_changes(
          $1, NULL, $2,
          'proto_version', '1', 'publication_names', $3, 'messages', 'true'
        )
        """,
        [config.slot_name, config.batch_size, config.publication_name],
        timeout: config.processing_timeout
      )

    rows
  end

  # The peek decodes at most up to the flush (primary) or replay (standby)
  # position, so the idle advance must target the same position.
  # pg_current_wal_lsn is the write pointer, which can lead the flush pointer
  # and skip a written-but-unflushed commit, and pg_last_wal_replay_lsn is
  # not a standby signal: it stays non-NULL, frozen at the recovery end
  # point, on a primary that was promoted or crash-recovered. CASE's lazy
  # evaluation keeps pg_current_wal_flush_lsn from raising during recovery.
  defp current_wal_lsn(config) do
    %{rows: [[lsn]]} =
      config.repo.query!(
        """
        SELECT ((CASE WHEN pg_is_in_recovery()
                      THEN pg_last_wal_replay_lsn()
                      ELSE pg_current_wal_flush_lsn()
                 END) - '0/0'::pg_lsn)::bigint
        """,
        []
      )

    lsn
  end

  # The WHERE clause makes both backward and no-op advances silently do
  # nothing: advancing backwards raises.
  defp advance(config, lsn) do
    config.repo.query!(
      """
      SELECT pg_replication_slot_advance(slot_name, '0/0'::pg_lsn + $2)
      FROM pg_replication_slots
      WHERE slot_name = $1 AND confirmed_flush_lsn < '0/0'::pg_lsn + $2
      """,
      [config.slot_name, lsn],
      timeout: config.processing_timeout
    )

    :ok
  end

  # Runs on the resetup path, so a failed drop (e.g. the slot is still active
  # for another session) is logged and retried when the next poll cycle
  # raises the invalidation error again.
  defp drop_slot(config) do
    case config.repo.query("SELECT pg_drop_replication_slot($1)", [config.slot_name]) do
      {:ok, _} ->
        :ok

      {:error, error} ->
        Logger.warning("Failed to drop invalidated replication slot #{config.slot_name}",
          reason: inspect(error)
        )

        :ok
    end
  end

  defp lock_key(config) do
    "#{config.slot_name}/#{config.region}"
  end

  defp cluster_join_grace(config) do
    if is_nil(Portal.Config.fetch_env!(:portal, Portal.Cluster)[:adapter]) do
      0
    else
      Keyword.get(config, :cluster_join_grace, @default_cluster_join_grace)
    end
  end

  defp load_config(consumer) do
    config = Portal.Config.fetch_env!(:portal, consumer)

    %{
      repo: Keyword.fetch!(config, :repo),
      slot_name: Keyword.fetch!(config, :replication_slot_name),
      publication_name: Keyword.fetch!(config, :publication_name),
      table_subscriptions: Keyword.fetch!(config, :table_subscriptions),
      region: Keyword.get(config, :region, ""),
      poll_interval: Keyword.get(config, :poll_interval, @default_poll_interval),
      batch_size: Keyword.get(config, :batch_size, @default_batch_size),
      processing_timeout: Keyword.get(config, :processing_timeout, @default_processing_timeout),
      warning_threshold: Keyword.fetch!(config, :warning_threshold),
      error_threshold: Keyword.fetch!(config, :error_threshold),
      status_log_interval: Keyword.get(config, :status_log_interval, :timer.minutes(1)),
      setup_retry_interval: Keyword.get(config, :setup_retry_interval, @setup_retry_interval),
      cluster_join_grace: cluster_join_grace(config)
    }
  end

  defmodule Database do
    require Logger

    alias Portal.Safe

    @doc """
    Runs `fun` while holding the session advisory lock for `key` on a
    connection checked out from the dedicated `Portal.Repo.Poller` pool, or
    returns nil without calling it when another session holds the lock. The
    dedicated pool keeps the cycle-long checkout from starving shared pools.

    Deliberately not a transaction: `fun` runs consumer side effects (hooks,
    inserts) whose own inner transactions may roll back, which would poison
    any enclosing transaction and abort the cycle. The session lock is
    released in `after` on the same pinned connection; if the process dies
    mid-cycle the pool disconnects the connection and the server releases the
    lock with it.

    The checkout deadline is `timeout`, the poller's processing timeout,
    rather than DBConnection's default 15s: leadership must last exactly as
    long as the cycle, and a shorter deadline would reclaim the pinned
    connection mid-cycle, silently releasing the lock and failing every
    later query on it. When the connection dies anyway, the server has
    already released the lock with it, so a failed unlock is tolerated
    instead of masking the error that killed the cycle.
    """
    def with_leadership(key, timeout, fun) do
      Safe.unscoped(Portal.Repo.Poller)
      |> Safe.checkout(
        fn ->
          {:ok, %{rows: [[locked?]]}} =
            Safe.unscoped(Portal.Repo.Poller)
            |> Safe.query("SELECT pg_try_advisory_lock(hashtext($1))", [key])

          if locked? do
            try do
              fun.()
            after
              release_leadership(key)
            end
          else
            nil
          end
        end,
        timeout: timeout
      )
    end

    def ensure_publication!(config) do
      {:ok, %{rows: exists}} =
        Safe.unscoped()
        |> Safe.query("SELECT 1 FROM pg_publication WHERE pubname = $1", [
          config.publication_name
        ])

      if exists == [] do
        tables = Enum.map_join(config.table_subscriptions, ", ", &~s(public."#{&1}"))

        Logger.info("Creating publication #{config.publication_name} with tables: #{tables}")

        {:ok, _} =
          Safe.unscoped()
          |> Safe.query("CREATE PUBLICATION #{config.publication_name} FOR TABLE #{tables}", [])
      else
        sync_publication_tables!(config)
      end

      :ok
    end

    defp sync_publication_tables!(config) do
      {:ok, %{rows: rows}} =
        Safe.unscoped()
        |> Safe.query(
          "SELECT schemaname, tablename FROM pg_publication_tables WHERE pubname = $1",
          [config.publication_name]
        )

      current = MapSet.new(rows, fn [schema, table] -> ~s(#{schema}."#{table}") end)
      desired = MapSet.new(config.table_subscriptions, &~s(public."#{&1}"))

      to_add = MapSet.difference(desired, current)
      to_remove = MapSet.difference(current, desired)

      if not Enum.empty?(to_add) do
        tables = Enum.join(to_add, ", ")
        Logger.info("Adding tables to publication #{config.publication_name}: #{tables}")

        {:ok, _} =
          Safe.unscoped()
          |> Safe.query("ALTER PUBLICATION #{config.publication_name} ADD TABLE #{tables}", [])
      end

      if not Enum.empty?(to_remove) do
        tables = Enum.join(to_remove, ", ")
        Logger.info("Removing tables from publication #{config.publication_name}: #{tables}")

        {:ok, _} =
          Safe.unscoped()
          |> Safe.query("ALTER PUBLICATION #{config.publication_name} DROP TABLE #{tables}", [])
      end

      :ok
    end

    # Runs in `after`: raising here would mask the error that failed the
    # cycle, so unexpected outcomes are logged instead. A dead connection
    # already released the lock server-side.
    defp release_leadership(key) do
      case Safe.unscoped(Portal.Repo.Poller)
           |> Safe.query("SELECT pg_advisory_unlock(hashtext($1))", [key]) do
        {:ok, %{rows: [[true]]}} ->
          :ok

        {:error, %DBConnection.ConnectionError{}} ->
          :ok

        other ->
          Logger.error("Unexpected result releasing replication leadership lock",
            key: key,
            result: inspect(other)
          )

          :ok
      end
    end
  end
end
