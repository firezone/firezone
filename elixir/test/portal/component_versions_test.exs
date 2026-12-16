defmodule Portal.ComponentVersionsTest do
  use Portal.DataCase, async: true
  import Portal.ComponentVersions
  alias Portal.ComponentVersions

  describe "component_version/2" do
    setup do
      table = :ets.new(:component_versions, [:set, :public])
      on_exit(fn -> if :ets.info(table) != :undefined, do: :ets.delete(table) end)
      %{table: table}
    end

    test "falls back to config while no releases are stored", %{table: table} do
      :ok = ComponentVersions.refresh(table)

      assert component_version(:gateway, table) == "1.0.0"
    end

    test "is the lowest version across the component's channels", %{table: table} do
      ComponentVersions.upsert([
        release(:apple_app_store, :apple, "1.5.10"),
        release(:macos_standalone, :apple, "1.5.9"),
        release(:gateway, :gateway, "1.4.18")
      ])

      :ok = ComponentVersions.refresh(table)

      assert component_version(:apple, table) == "1.5.9"
      assert component_version(:gateway, table) == "1.4.18"
      assert component_version(:gui, table) == "1.0.0"
    end
  end

  describe "upsert/1" do
    test "keeps available_since while the version is unchanged" do
      ComponentVersions.upsert([release(:gateway, :gateway, "1.0.0", ~U[2026-01-01 00:00:00.000000Z])])
      ComponentVersions.upsert([release(:gateway, :gateway, "1.0.0", ~U[2026-02-01 00:00:00.000000Z])])

      assert [%{available_since: ~U[2026-01-01 00:00:00.000000Z]}] = all_releases()

      ComponentVersions.upsert([release(:gateway, :gateway, "1.1.0", ~U[2026-03-01 00:00:00.000000Z])])

      assert [%{version: "1.1.0", available_since: ~U[2026-03-01 00:00:00.000000Z]}] =
               all_releases()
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

  defp release(channel, component, version, at \\ DateTime.utc_now()) do
    %{channel: channel, component: component, version: version, available_since: at, inserted_at: at, updated_at: at}
  end
end
