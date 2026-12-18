defmodule Portal.ComponentReleasesTest do
  use Portal.DataCase, async: true
  import Portal.ComponentReleases
  alias Portal.ComponentReleases

  describe "component_version/3" do
    setup do
      table = :ets.new(:component_releases, [:set, :public])
      on_exit(fn -> if :ets.info(table) != :undefined, do: :ets.delete(table) end)
      %{table: table}
    end

    test "falls back to config while no releases are stored", %{table: table} do
      :ok = ComponentReleases.refresh(table)

      assert component_version(:gateway, nil, table) == "1.0.0"
      assert component_version(:gateway, DateTime.utc_now(), table) == "1.0.0"
    end

    test "is the newest stored version of the component", %{table: table} do
      {:ok, _result} =
        ComponentReleases.replace([
          release(:apple, "1.5.10"),
          release(:apple, "1.5.9"),
          release(:gateway, "1.4.18")
        ])

      :ok = ComponentReleases.refresh(table)

      assert component_version(:apple, nil, table) == "1.5.10"
      assert component_version(:gateway, nil, table) == "1.4.18"
      assert component_version(:gui, nil, table) == "1.0.0"
    end

    test "is the newest version published at or before the given moment", %{table: table} do
      {:ok, _result} =
        ComponentReleases.replace([
          release(:apple, "1.5.8", ~U[2026-01-01 00:00:00.000000Z]),
          release(:apple, "1.5.10", ~U[2026-01-10 00:00:00.000000Z]),
          release(:apple, "1.5.9", ~U[2026-01-05 00:00:00.000000Z]),
          release(:apple, "1.5.11", ~U[2026-01-20 00:00:00.000000Z])
        ])

      :ok = ComponentReleases.refresh(table)

      assert component_version(:apple, ~U[2026-01-12 00:00:00.000000Z], table) == "1.5.10"
      assert component_version(:apple, ~U[2026-01-10 00:00:00.000000Z], table) == "1.5.10"
      assert component_version(:apple, ~U[2026-01-09 23:59:59.000000Z], table) == "1.5.9"
      assert component_version(:apple, ~U[2026-02-01 00:00:00.000000Z], table) == "1.5.11"
    end

    test "is the oldest stored version when every release is newer than the given moment", %{table: table} do
      {:ok, _result} =
        ComponentReleases.replace([
          release(:apple, "1.5.10", ~U[2026-01-10 00:00:00.000000Z]),
          release(:apple, "1.5.9", ~U[2026-01-05 00:00:00.000000Z])
        ])

      :ok = ComponentReleases.refresh(table)

      assert component_version(:apple, ~U[2026-01-01 00:00:00.000000Z], table) == "1.5.9"
    end
  end

  describe "latest_json/1" do
    setup do
      table = :ets.new(:component_releases, [:set, :public])
      on_exit(fn -> if :ets.info(table) != :undefined, do: :ets.delete(table) end)
      %{table: table}
    end

    test "is the newest version of each component, from config where none is stored", %{table: table} do
      {:ok, _result} =
        ComponentReleases.replace([
          release(:apple, "1.5.10", ~U[2026-01-10 00:00:00.000000Z]),
          release(:apple, "1.5.11", ~U[2026-01-20 00:00:00.000000Z])
        ])

      :ok = ComponentReleases.refresh(table)

      assert JSON.decode!(latest_json(table)) == %{
               "apple" => "1.5.11",
               "android" => "1.0.0",
               "gui" => "1.0.0",
               "headless" => "1.0.0",
               "gateway" => "1.0.0",
               "gui_rollout" => 0
             }
    end

    test "has the rollout of the newest gui release", %{table: table} do
      {:ok, _result} =
        ComponentReleases.replace([
          release(:gui, "1.0.0", DateTime.add(DateTime.utc_now(), -9, :day)),
          release(:gui, "1.1.0", DateTime.add(DateTime.utc_now(), -2, :day))
        ])

      :ok = ComponentReleases.refresh(table)
      assert %{"gui" => "1.1.0", "gui_rollout" => 5} = JSON.decode!(latest_json(table))

      {:ok, _release} = ComponentReleases.release_to_all(:gui)
      :ok = ComponentReleases.refresh(table)
      assert %{"gui_rollout" => 100} = JSON.decode!(latest_json(table))
    end

    test "is built from config before the first reload", %{table: table} do
      assert %{"gateway" => "1.0.0", "gui_rollout" => 0} = JSON.decode!(latest_json(table))
    end
  end

  describe "replace/1" do
    test "replaces the releases of the given components and keeps the others" do
      {:ok, _result} = ComponentReleases.replace([release(:gateway, "1.0.0"), release(:gui, "1.5.0")])
      {:ok, _result} = ComponentReleases.replace([release(:gateway, "1.1.0"), release(:gateway, "1.2.0")])

      assert all_releases() |> Enum.map(&{&1.component, &1.version}) |> Enum.sort() ==
               [{:gateway, "1.1.0"}, {:gateway, "1.2.0"}, {:gui, "1.5.0"}]
    end
  end

  describe "replace/1 and rollouts" do
    test "keeps the rollout of a release and starts a fresh one for a new release" do
      yesterday = DateTime.add(DateTime.utc_now(), -1, :day)
      {:ok, _result} = ComponentReleases.replace([release(:gui, "1.0.0", yesterday)])
      {:ok, _release} = ComponentReleases.pause_rollout(:gui)

      {:ok, _result} = ComponentReleases.replace([release(:gui, "1.0.0", yesterday)])
      assert %{rollout_paused_at: %DateTime{}} = ComponentReleases.get_release(:gui)

      {:ok, _result} = ComponentReleases.replace([release(:gui, "1.0.0", yesterday), release(:gui, "1.1.0")])

      assert %{version: "1.1.0", rollout_started_at: nil, rollout_paused_at: nil} =
               ComponentReleases.get_release(:gui)
    end
  end

  describe "pause_rollout/1, resume_rollout/1 and release_to_all/1" do
    test "pause and resume, doing nothing when repeated" do
      {:ok, _result} = ComponentReleases.replace([release(:gui, "1.0.0", DateTime.add(DateTime.utc_now(), -1, :day))])

      assert {:ok, %{rollout_paused_at: %DateTime{} = paused_at}} = ComponentReleases.pause_rollout(:gui)
      assert {:ok, %{rollout_paused_at: ^paused_at}} = ComponentReleases.pause_rollout(:gui)

      assert {:ok, %{rollout_paused_at: nil, rollout_started_at: %DateTime{} = started_at}} =
               ComponentReleases.resume_rollout(:gui)

      assert {:ok, %{rollout_paused_at: nil, rollout_started_at: ^started_at}} = ComponentReleases.resume_rollout(:gui)
    end

    test "release to all ends a pause, and then neither pauses nor releases again" do
      {:ok, _result} = ComponentReleases.replace([release(:gui, "1.0.0")])
      {:ok, _release} = ComponentReleases.pause_rollout(:gui)

      assert {:ok, %{rollout_paused_at: nil, rollout_started_at: started_at} = release} =
               ComponentReleases.release_to_all(:gui)

      assert %{percent: 100, paused: false} = rollout_at(release, DateTime.utc_now())
      assert {:ok, %{rollout_paused_at: nil}} = ComponentReleases.pause_rollout(:gui)
      assert {:ok, %{rollout_started_at: ^started_at}} = ComponentReleases.release_to_all(:gui)
    end

    test "need a stored release" do
      assert ComponentReleases.pause_rollout(:gui) == {:error, :not_found}
      assert ComponentReleases.resume_rollout(:gui) == {:error, :not_found}
      assert ComponentReleases.release_to_all(:gui) == {:error, :not_found}
    end
  end

  describe "rollout_at/2" do
    @since ~U[2026-01-01 00:00:00.000000Z]

    test "takes a step per day" do
      percents = for day <- 0..7, do: rollout_at(gui_release(), DateTime.add(@since, day, :day)).percent

      assert percents == [1, 2, 5, 10, 20, 50, 100, 100]
      assert %{day: 0, percent: 1} = rollout_at(gui_release(), DateTime.add(@since, 86_399, :second))
      assert %{day: 9, percent: 100} = rollout_at(gui_release(), DateTime.add(@since, 9, :day))
    end

    test "is 0 before the release is available" do
      assert rollout_at(gui_release(), DateTime.add(@since, -1, :second)) == %{day: nil, percent: 0, paused: false}
    end

    test "stays at the current step while paused" do
      release = gui_release(rollout_paused_at: DateTime.add(@since, 2, :day))

      assert rollout_at(release, DateTime.add(@since, 30, :day)) == %{day: 2, percent: 5, paused: true}
    end

    test "counts from the start of the rollout clock" do
      release = gui_release(rollout_started_at: DateTime.add(@since, 3, :day))

      assert %{day: 1, percent: 2} = rollout_at(release, DateTime.add(@since, 4, :day))
    end

    test "counts a pause only from when the release is available" do
      release = gui_release(rollout_paused_at: DateTime.add(@since, -5, :day))

      assert rollout_at(release, DateTime.add(@since, -1, :day)) == %{day: nil, percent: 0, paused: true}
      assert rollout_at(release, DateTime.add(@since, 1, :day)) == %{day: 0, percent: 1, paused: true}
    end

    test "is 0 before the release is available, whatever the start" do
      release = gui_release(rollout_started_at: DateTime.add(@since, -6, :day))

      assert %{day: nil, percent: 0} = rollout_at(release, DateTime.add(@since, -1, :second))
      assert %{day: 6, percent: 100} = rollout_at(release, @since)
    end
  end

  describe "pausing and resuming" do
    @since ~U[2026-01-01 00:00:00.000000Z]

    setup do
      {:ok, _result} = ComponentReleases.replace([release(:gui, "1.0.0", @since)])
      :ok
    end

    test "does not count the time of several pauses" do
      {:ok, _release} = ComponentReleases.pause_rollout(:gui, at(1))
      {:ok, _release} = ComponentReleases.resume_rollout(:gui, at(4))
      {:ok, _release} = ComponentReleases.pause_rollout(:gui, at(5))
      {:ok, release} = ComponentReleases.resume_rollout(:gui, at(7))

      assert release.rollout_started_at == at(5)
      assert %{day: 2, percent: 5, paused: false} = rollout_at(release, at(7))
      assert %{day: 6, percent: 100} = rollout_at(release, at(11))
    end

    test "does not move the start for a pause before the release is available" do
      {:ok, _release} = ComponentReleases.pause_rollout(:gui, at(-2))
      {:ok, release} = ComponentReleases.resume_rollout(:gui, at(-1))

      assert release.rollout_started_at == @since
      assert %{day: nil, percent: 0} = rollout_at(release, at(-1))

      {:ok, _release} = ComponentReleases.pause_rollout(:gui, at(-1))
      {:ok, release} = ComponentReleases.resume_rollout(:gui, at(1))

      assert release.rollout_started_at == at(1)
      assert %{day: 0, percent: 1} = rollout_at(release, at(1))
    end

    test "release to all ends a pause at 100 percent" do
      {:ok, _release} = ComponentReleases.pause_rollout(:gui, at(1))
      {:ok, release} = ComponentReleases.release_to_all(:gui, at(3))

      assert release.rollout_paused_at == nil
      assert %{day: 6, percent: 100} = rollout_at(release, at(3))
      assert {:ok, %{rollout_paused_at: nil}} = ComponentReleases.pause_rollout(:gui, at(4))
    end

    test "release to all does nothing before the release is available" do
      assert {:ok, %{rollout_started_at: nil} = release} = ComponentReleases.release_to_all(:gui, at(-1))
      assert %{day: nil, percent: 0} = rollout_at(release, at(-1))
    end

    defp at(days), do: DateTime.add(@since, days, :day)
  end

  defp gui_release(attrs \\ []) do
    struct!(%Portal.ComponentRelease{component: :gui, version: "1.0.0", available_since: @since}, attrs)
  end

  describe "get_component_type/1" do
    test "returns :headless for service_account actors" do
      client = %Portal.Device{
        type: :client,
        actor: %Portal.Actor{type: :service_account},
        last_seen_user_agent: nil
      }

      assert get_component_type(client) == :headless
    end

    test "returns :apple for Mac OS user agent" do
      client = %Portal.Device{
        type: :client,
        actor: %Portal.Actor{type: :account_user},
        last_seen_user_agent: "Mac OS/14.0"
      }

      assert get_component_type(client) == :apple
    end

    test "returns :apple for iOS user agent" do
      client = %Portal.Device{
        type: :client,
        actor: %Portal.Actor{type: :account_user},
        last_seen_user_agent: "iOS/17.0"
      }

      assert get_component_type(client) == :apple
    end

    test "returns :android for Android user agent" do
      client = %Portal.Device{
        type: :client,
        actor: %Portal.Actor{type: :account_user},
        last_seen_user_agent: "Android/14"
      }

      assert get_component_type(client) == :android
    end

    test "returns :gui for other user agents" do
      client = %Portal.Device{
        type: :client,
        actor: %Portal.Actor{type: :account_user},
        last_seen_user_agent: "Windows/10"
      }

      assert get_component_type(client) == :gui
    end

    test "returns component from explicit client tokens in user agent" do
      assert get_component_type_from_user_agent("Fedora/42.0.0 headless-client/1.5.6") ==
               :headless

      assert get_component_type_from_user_agent("Fedora/42.0.0 gui-client/1.5.10") == :gui
      assert get_component_type_from_user_agent("Darwin/24.0.0 apple-client/1.5.11") == :apple
      assert get_component_type_from_user_agent("Linux/6.1.0 android-client/1.5.8") == :android
    end

    test "returns :gui when last_seen_user_agent is nil" do
      client = %Portal.Device{
        type: :client,
        actor: %Portal.Actor{type: :account_user},
        last_seen_user_agent: nil
      }

      assert get_component_type(client) == :gui
    end
  end

  defp all_releases, do: Portal.ComponentRelease |> Portal.Safe.unscoped() |> Portal.Safe.all()

  defp release(component, version, at \\ DateTime.utc_now()) do
    %{component: component, version: version, available_since: at, inserted_at: at, updated_at: at}
  end
end
