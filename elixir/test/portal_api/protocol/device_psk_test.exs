defmodule PortalAPI.Protocol.DevicePskTest do
  use ExUnit.Case, async: true
  alias Portal.Device
  alias PortalAPI.Protocol.DevicePsk

  describe "parse_versions/1" do
    test "keeps every positive integer it lists" do
      assert DevicePsk.parse_versions("1") == MapSet.new([1])
      assert DevicePsk.parse_versions("1,2") == MapSet.new([1, 2])
      assert DevicePsk.parse_versions(" 1 , 2 ") == MapSet.new([1, 2])
      assert DevicePsk.parse_versions("1,1") == MapSet.new([1])
    end

    test "ignores entries that aren't positive integers" do
      for value <- ["true", "0", "-1", "1.5", "", ",", "1a", "0x1"] do
        assert DevicePsk.parse_versions(value) == MapSet.new(), "for #{inspect(value)}"
      end

      assert DevicePsk.parse_versions("x,2") == MapSet.new([2])
    end

    test "counts a value over 64 bytes as no versions" do
      value = "1," <> String.duplicate(" ", 62)
      assert byte_size(value) == 64
      assert DevicePsk.parse_versions(value) == MapSet.new([1])

      assert DevicePsk.parse_versions(value <> " ") == MapSet.new()
    end

    test "counts more than 8 entries as no versions" do
      assert DevicePsk.parse_versions(Enum.join(1..8, ",")) == MapSet.new(1..8)
      assert DevicePsk.parse_versions(Enum.join(1..9, ",")) == MapSet.new()
    end

    test "counts anything that isn't a string as no versions" do
      for value <- [nil, 1, ["1"], %{"1" => true}] do
        assert DevicePsk.parse_versions(value) == MapSet.new()
      end
    end
  end

  describe "component/1" do
    test "names gateways and each kind of client" do
      assert DevicePsk.component(%Device{type: :gateway}) == :gateway

      assert DevicePsk.component(%Device{type: :client, last_seen_user_agent: "Mac OS/15.0 apple-client/1.5.0"}) ==
               :apple

      assert DevicePsk.component(%Device{type: :client, last_seen_user_agent: "Android/14 android-client/1.5.0"}) ==
               :android

      assert DevicePsk.component(%Device{type: :client, last_seen_user_agent: "Ubuntu/24.04 headless-client/1.5.0"}) ==
               :headless

      assert DevicePsk.component(%Device{type: :client, last_seen_user_agent: "Windows/11 gui-client/1.5.0"}) == :gui
    end
  end

  describe "blocked?/2" do
    setup do
      Portal.Config.put_env_override(:portal, :device_psk_blocked_versions, %{
        "apple" => ["1.6.2"],
        "gateway" => ["1.5.0", "1.5.1"]
      })
    end

    test "blocks a listed version of the listed component" do
      assert DevicePsk.blocked?(:apple, "1.6.2")
      assert DevicePsk.blocked?(:gateway, "1.5.1")
    end

    test "doesn't block the same version of another component" do
      refute DevicePsk.blocked?(:android, "1.6.2")
      refute DevicePsk.blocked?(:gui, "1.5.0")
    end

    test "doesn't block a version that isn't listed" do
      refute DevicePsk.blocked?(:apple, "1.6.3")
    end

    test "never blocks a device without a version or component" do
      refute DevicePsk.blocked?(:apple, nil)
      refute DevicePsk.blocked?(nil, "1.6.2")
    end

    test "blocks nothing by default" do
      Portal.Config.put_env_override(:portal, :device_psk_blocked_versions, %{})
      refute DevicePsk.blocked?(:apple, "1.6.2")
    end
  end

  describe "disabled?/0 and all_accounts?/0" do
    test "are off by default" do
      refute DevicePsk.disabled?()
      refute DevicePsk.all_accounts?()
    end

    test "follow the settings" do
      Portal.Config.put_env_override(:portal, :device_psk_disabled, true)
      Portal.Config.put_env_override(:portal, :device_psk_all_accounts, true)

      assert DevicePsk.disabled?()
      assert DevicePsk.all_accounts?()
    end
  end
end
