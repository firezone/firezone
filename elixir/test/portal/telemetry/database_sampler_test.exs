defmodule Portal.Telemetry.DatabaseSamplerTest do
  use Portal.DataCase, async: true

  alias Portal.Telemetry.DatabaseSampler

  describe "track/4" do
    test "is caught up when the slot passed the newest sample" do
      slot = DatabaseSampler.new_slot(0) |> DatabaseSampler.track(10, 100, 100)

      assert slot.caught_up_at == 10
    end

    test "stays at the last consumed sample while the slot is stuck" do
      slot =
        DatabaseSampler.new_slot(0)
        |> DatabaseSampler.track(10, 100, 100)
        |> DatabaseSampler.track(20, 200, 150)
        |> DatabaseSampler.track(30, 300, 150)

      assert slot.caught_up_at == 10
    end

    test "moves to the newest sample the slot has passed" do
      slot =
        DatabaseSampler.new_slot(0)
        |> DatabaseSampler.track(10, 100, 50)
        |> DatabaseSampler.track(20, 200, 50)
        |> DatabaseSampler.track(30, 300, 250)

      assert slot.caught_up_at == 20
    end

    test "falls behind while the slot is missing" do
      slot =
        DatabaseSampler.new_slot(0)
        |> DatabaseSampler.track(10, 100, nil)
        |> DatabaseSampler.track(20, 200, nil)

      assert slot.caught_up_at == 0
    end
  end

  describe "sample/1" do
    test "reads the clock, the end of the WAL and leaves out unknown slots" do
      assert {:ok, sample} = DatabaseSampler.Database.sample(["no_such_slot"])

      assert_in_delta DateTime.diff(sample.db_now, DateTime.utc_now(), :second), 0, 5
      assert sample.wal_lsn > 0
      assert sample.confirmed_lsns == %{}
    end
  end

  describe "gauges" do
    test "report the enabled consumers and the clock drift" do
      for consumer <- [Portal.Changes.Consumer, Portal.ChangeLogs.Consumer] do
        config = Portal.Config.fetch_env!(:portal, consumer)
        Portal.Config.put_env_override(consumer, Keyword.put(config, :enabled, true))
      end

      assert DatabaseSampler.change_processing_lag() == []
      assert DatabaseSampler.clock_drift() == []

      sampler = start_supervised!({DatabaseSampler, callers: [self()]})
      _ = :sys.get_state(sampler)

      lags = Map.new(DatabaseSampler.change_processing_lag())
      assert Map.keys(lags) == ["change_logs", "changes"]
      assert Enum.all?(Map.values(lags), &(&1 >= 0 and &1 < 5))

      assert [drift_ms] = DatabaseSampler.clock_drift()
      assert abs(drift_ms) < 5_000
    end
  end
end
