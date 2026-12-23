defmodule Portal.MetricsRuleTest do
  use Portal.DataCase, async: true
  import Portal.AccountFixtures
  import Portal.ActorFixtures
  import Portal.DeviceFixtures
  import Portal.MetricsFixtures
  alias Portal.MetricsRule

  describe "changeset/1" do
    test "only matches on known attributes with string values" do
      assert errors_on(rule_changeset(%{match: %{"os" => "linux"}})) == %{
               match: [
                 "may only map plan, account_id, actor_id, device_id, device_type to strings"
               ]
             }

      refute rule_changeset(%{match: %{"plan" => 1}}).valid?
      assert rule_changeset(%{match: %{"plan" => "team", "device_type" => "client"}}).valid?
    end

    test "requires patterns and an export interval the devices accept" do
      assert errors_on(rule_changeset(%{patterns: []})) == %{
               patterns: ["should have at least 1 item(s)"]
             }

      assert errors_on(rule_changeset(%{export_interval_secs: 9})) == %{
               export_interval_secs: ["must be greater than or equal to 10"]
             }
    end

    test "labels devices only for rules matching an account, actor or device" do
      for match <- [%{}, %{"plan" => "team", "device_type" => "client"}] do
        assert errors_on(rule_changeset(%{match: match, label_devices: true})) == %{
                 label_devices: ["requires matching an account, actor or device"]
               }
      end

      for attribute <- ["account_id", "actor_id", "device_id"] do
        assert rule_changeset(%{match: %{attribute => Ecto.UUID.generate()}, label_devices: true}).valid?
      end

      assert rule_changeset(%{match: %{}, label_devices: false}).valid?
    end
  end

  describe "list_matching/1" do
    test "returns the unexpired rules whose match the attributes contain" do
      account = team_account_fixture()
      client = client_fixture(account: account)
      attributes = MetricsRule.attributes(account, client)

      everyone = metrics_rule_fixture()
      plan = metrics_rule_fixture(match: %{"plan" => "team", "device_type" => "client"})

      actor =
        metrics_rule_fixture(
          match: %{"actor_id" => client.actor_id},
          expires_at: DateTime.add(DateTime.utc_now(), 1, :day)
        )

      metrics_rule_fixture(match: %{"plan" => "team", "device_type" => "gateway"})

      metrics_rule_fixture(
        match: %{"device_id" => client.id},
        expires_at: DateTime.add(DateTime.utc_now(), -1, :day)
      )

      assert attributes == %{
               "plan" => "team",
               "account_id" => account.id,
               "actor_id" => client.actor_id,
               "device_id" => client.id,
               "device_type" => "client"
             }

      assert attributes |> MetricsRule.list_matching() |> Enum.map(& &1.id) |> Enum.sort() ==
               Enum.sort([everyone.id, plan.id, actor.id])

      assert Enum.all?([everyone, plan, actor], &MetricsRule.matches?(&1, attributes))
    end
  end

  test "labels_devices?/1 holds for rules targeting a single device or actor, or setting label_devices" do
    assert MetricsRule.labels_devices?(%MetricsRule{
             match: %{"device_id" => Ecto.UUID.generate()}
           })

    assert MetricsRule.labels_devices?(%MetricsRule{
             match: %{"actor_id" => Ecto.UUID.generate(), "plan" => "team"}
           })

    assert MetricsRule.labels_devices?(%MetricsRule{
             match: %{"account_id" => Ecto.UUID.generate()},
             label_devices: true
           })

    refute MetricsRule.labels_devices?(%MetricsRule{match: %{}})

    refute MetricsRule.labels_devices?(%MetricsRule{
             match: %{"plan" => "team", "device_type" => "client"}
           })

    refute MetricsRule.labels_devices?(%MetricsRule{
             match: %{"account_id" => Ecto.UUID.generate()}
           })
  end

  test "count_devices/1 counts the devices whose attributes contain the match" do
    account = team_account_fixture()
    actor = actor_fixture(account: account)

    client =
      client_fixture(account: account, actor: actor) |> seen("apple-client/1.5.25", "1.5.25")

    client_fixture(account: account) |> seen("gui-client/1.5.22", "1.5.22")
    gateway = gateway_fixture(account: account, last_seen_version: "1.6.6")
    client_fixture() |> seen("Android/14 android-client/1.5.19", "1.5.19")

    assert MetricsRule.count_devices(%{"account_id" => account.id}) == 3
    assert MetricsRule.count_devices(%{"plan" => "team"}) == 3
    assert MetricsRule.count_devices(%{"plan" => "unknown"}) == 1
    assert MetricsRule.count_devices(%{"plan" => "team", "device_type" => "client"}) == 2
    assert MetricsRule.count_devices(%{"actor_id" => actor.id}) == 1
    assert MetricsRule.count_devices(%{"device_id" => client.id, "device_type" => "client"}) == 1

    assert MetricsRule.count_devices(%{"device_id" => gateway.id, "account_id" => account.id}) ==
             1

    assert MetricsRule.count_devices(%{"device_id" => gateway.id, "device_type" => "client"}) == 0
    assert MetricsRule.count_devices(%{}) == 4
  end

  test "count_devices/1 counts only devices on a version that exports metrics" do
    account = team_account_fixture()
    client_fixture(account: account) |> seen("apple-client/1.5.24", "1.5.24")
    client_fixture(account: account) |> seen("headless-client/1.5.16", "1.5.16")
    client_fixture(account: account) |> seen("headless-client/1.5.17", "1.5.17")
    client_fixture(account: account) |> seen("macOS/15.0 apple-client/1.10.0", "1.10.0")
    client_fixture(account: account) |> seen("Windows/11 gui-client/1.5.21", "1.5.21")
    client_fixture(account: account)
    gateway_fixture(account: account, last_seen_version: "1.6.5")
    gateway_fixture(account: account, last_seen_version: "1.6.6-beta")

    assert MetricsRule.count_devices(%{"account_id" => account.id}) == 3
  end

  defp seen(device, user_agent, version) do
    Portal.Repo.update!(
      Ecto.Changeset.change(device, last_seen_user_agent: user_agent, last_seen_version: version)
    )
  end

  defp rule_changeset(attrs) do
    %MetricsRule{}
    |> Ecto.Changeset.cast(Map.merge(%{patterns: ["*"]}, attrs), [
      :match,
      :patterns,
      :export_interval_secs,
      :label_devices
    ])
    |> MetricsRule.changeset()
  end
end
