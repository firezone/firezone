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
      ComponentReleases.upsert([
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
      ComponentReleases.upsert([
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
      ComponentReleases.upsert([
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
      ComponentReleases.upsert([
          release(:apple, "1.5.10", ~U[2026-01-10 00:00:00.000000Z]),
          release(:apple, "1.5.11", ~U[2026-01-20 00:00:00.000000Z])
        ])

      :ok = ComponentReleases.refresh(table)

      assert JSON.decode!(latest_json(table)) == %{
               "apple" => "1.5.11",
               "android" => "1.0.0",
               "gui" => "1.0.0",
               "headless" => "1.0.0",
               "gateway" => "1.0.0"
             }
    end

    test "is built from config before the first reload", %{table: table} do
      assert %{"gateway" => "1.0.0"} = JSON.decode!(latest_json(table))
    end
  end

  describe "upsert/1" do
    test "keeps stored releases that are not in the new rows" do
      ComponentReleases.upsert([release(:gateway, "1.0.0"), release(:gui, "1.5.0")])
      ComponentReleases.upsert([release(:gateway, "1.1.0")])

      assert all_releases() |> Enum.map(&{&1.component, &1.version}) |> Enum.sort() ==
               [{:gateway, "1.0.0"}, {:gateway, "1.1.0"}, {:gui, "1.5.0"}]
    end

    test "updates the publication time of a stored release" do
      ComponentReleases.upsert([release(:gateway, "1.0.0", ~U[2026-01-01 00:00:00.000000Z])])
      ComponentReleases.upsert([release(:gateway, "1.0.0", ~U[2026-01-02 00:00:00.000000Z])])

      assert [%{available_since: ~U[2026-01-02 00:00:00.000000Z]}] = all_releases()
    end

    test "leaves an unchanged release untouched" do
      ComponentReleases.upsert([release(:gateway, "1.0.0", ~U[2026-01-01 00:00:00.000000Z])])
      [%{updated_at: updated_at}] = all_releases()

      assert {0, nil} = ComponentReleases.upsert([release(:gateway, "1.0.0", ~U[2026-01-01 00:00:00.000000Z])])
      assert [%{updated_at: ^updated_at}] = all_releases()
    end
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
