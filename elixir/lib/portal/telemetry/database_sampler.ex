defmodule Portal.Telemetry.DatabaseSampler do
  @moduledoc """
  Reads the health of the database consumers and the clock from Postgres, so that no
  application code has to report them.

  Postgres knows how far a replication slot has been consumed, but only as a WAL position.
  To turn that into a time, each sample remembers where the WAL ended and when. A consumer
  has caught up to the newest sample that its slot has passed, and its lag is the age of
  that sample. The lag keeps growing while a consumer is stuck, its slot is missing or the
  database does not answer.

  A node only knows the samples it took itself, so its lag starts at zero when it boots.
  The node that has run the longest reports the most accurate value, which is the highest.
  """
  use GenServer

  require Logger

  alias __MODULE__.Database

  @table __MODULE__
  @interval :timer.seconds(10)
  @consumers [Portal.Changes.Consumer, Portal.ChangeLogs.Consumer]

  @type slot :: %{caught_up_at: integer(), samples: :queue.queue({integer(), integer()})}

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Seconds each consumer is behind the database, by consumer.
  """
  @spec change_processing_lag() :: [{String.t(), float()}]
  def change_processing_lag do
    now = System.monotonic_time(:millisecond)

    for {{:caught_up_at, label}, caught_up_at} <- rows() do
      {label, (now - caught_up_at) / 1000}
    end
  end

  @doc """
  Milliseconds the database clock is ahead of this node's clock. Empty if the last sample
  failed.
  """
  @spec clock_drift() :: [integer()]
  def clock_drift do
    for {:clock_drift, drift_ms} <- rows(), do: drift_ms
  end

  # The table is gone while the sampler restarts.
  defp rows do
    :ets.tab2list(@table)
  rescue
    ArgumentError -> []
  end

  @impl true
  def init(opts) do
    Process.put(:"$callers", Keyword.get(opts, :callers, []))
    :ets.new(@table, [:named_table, :protected, :set])
    now = System.monotonic_time(:millisecond)

    slots =
      for consumer <- @consumers,
          config = Portal.Config.fetch_env!(:portal, consumer),
          config[:enabled],
          into: %{} do
        {config[:replication_slot_name], {label(consumer), new_slot(now)}}
      end

    {:ok, publish(slots), {:continue, :sample}}
  end

  @impl true
  def handle_continue(:sample, slots), do: {:noreply, sample(slots)}

  @impl true
  def handle_info(:sample, slots), do: {:noreply, sample(slots)}
  def handle_info(_msg, slots), do: {:noreply, slots}

  defp sample(slots) do
    Process.send_after(self(), :sample, @interval)
    now = System.monotonic_time(:millisecond)

    case Database.sample(Map.keys(slots)) do
      {:ok, %{db_now: db_now, wal_lsn: wal_lsn, confirmed_lsns: confirmed_lsns}} ->
        drift_ms = DateTime.diff(db_now, DateTime.utc_now(), :millisecond)
        :ets.insert(@table, {:clock_drift, drift_ms})

        slots
        |> Map.new(fn {name, {label, slot}} ->
          {name, {label, track(slot, now, wal_lsn, confirmed_lsns[name])}}
        end)
        |> publish()

      {:error, error} ->
        Logger.warning("Failed to sample the database", reason: inspect(error))
        :ets.delete(@table, :clock_drift)
        slots
    end
  end

  defp publish(slots) do
    for {_name, {label, slot}} <- slots do
      :ets.insert(@table, {{:caught_up_at, label}, slot.caught_up_at})
    end

    slots
  end

  @doc false
  @spec new_slot(integer()) :: slot()
  def new_slot(now), do: %{caught_up_at: now, samples: :queue.new()}

  @doc false
  @spec track(slot(), integer(), integer(), integer() | nil) :: slot()
  def track(slot, now, wal_lsn, confirmed_lsn) do
    drop_consumed(%{slot | samples: :queue.in({now, wal_lsn}, slot.samples)}, confirmed_lsn)
  end

  defp drop_consumed(slot, nil), do: slot

  defp drop_consumed(slot, confirmed_lsn) do
    case :queue.peek(slot.samples) do
      {:value, {sampled_at, wal_lsn}} when wal_lsn <= confirmed_lsn ->
        drop_consumed(
          %{slot | caught_up_at: sampled_at, samples: :queue.drop(slot.samples)},
          confirmed_lsn
        )

      _ ->
        slot
    end
  end

  # Portal.ChangeLogs.Consumer -> "change_logs"
  defp label(consumer) do
    consumer |> Module.split() |> Enum.at(-2) |> Macro.underscore()
  end

  defmodule Database do
    @moduledoc false

    alias Portal.Safe

    # The same end of the WAL that the slot pollers consume up to.
    @query """
    SELECT
      clock_timestamp(),
      ((CASE WHEN pg_is_in_recovery()
             THEN pg_last_wal_replay_lsn()
             ELSE pg_current_wal_flush_lsn()
        END) - '0/0'::pg_lsn)::bigint,
      ARRAY(
        SELECT ARRAY[slot_name::text, (confirmed_flush_lsn - '0/0'::pg_lsn)::bigint::text]
        FROM pg_replication_slots
        WHERE slot_name = ANY($1) AND confirmed_flush_lsn IS NOT NULL
      )
    """

    @spec sample([String.t()]) :: {:ok, map()} | {:error, Exception.t()}
    def sample(slot_names) do
      with {:ok, %{rows: [[db_now, wal_lsn, slots]]}} <-
             Safe.unscoped() |> Safe.query(@query, [slot_names]) do
        confirmed_lsns = Map.new(slots, fn [name, lsn] -> {name, String.to_integer(lsn)} end)
        {:ok, %{db_now: db_now, wal_lsn: wal_lsn, confirmed_lsns: confirmed_lsns}}
      end
    end
  end
end
