defmodule PortalWeb.PageViewMetricsTest do
  use PortalWeb.ConnCase, async: true

  import Portal.AccountFixtures
  import Portal.ActorFixtures

  @config %{node_name: "test"}

  # The page view counters take their attributes from the socket in LiveView's
  # telemetry metadata, so check real page views carry what they need.
  setup do
    test_pid = self()
    handler_id = "test-page-view-metrics-#{System.unique_integer([:positive])}"

    # The handler is global, so only count events from this test: its own process,
    # where the static render runs, and the LiveViews it starts.
    :telemetry.attach_many(
      handler_id,
      [[:phoenix, :live_view, :mount, :stop], [:phoenix, :live_view, :handle_params, :stop]],
      fn [_, _, kind, _] = event, _measurements, metadata, _config ->
        if self() == test_pid or test_pid in Process.get(:"$callers", []) do
          %{counter: attrs} =
            Portal.Telemetry.liveview_metric_attributes(event, metadata, @config)

          send(test_pid, {kind, attrs})
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  describe "a signed-in page" do
    setup do
      account = account_fixture()
      actor = admin_actor_fixture(account: account)
      %{account: account, actor: actor}
    end

    test "a full load counts one static and one connected render, each with the account", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, _view, _html} = conn |> authorize_conn(actor) |> live(~p"/#{account}/sites")

      account_id = account.id

      for kind <- [:mount, :handle_params], connected <- [false, true] do
        assert_received {^kind, %{"account_id" => ^account_id, "connected" => ^connected}}
      end

      # The emits are synchronous before live/2 returns, so the mailbox is complete.
      refute_more_page_views()
    end

    test "navigating within the portal counts only a connected render", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, view, _html} = conn |> authorize_conn(actor) |> live(~p"/#{account}/sites")
      flush_page_views()

      {:ok, _view, _html} = live_redirect(view, to: ~p"/#{account}/resources")

      assert_received {:mount, %{"live_view" => "PortalWeb.Resources", "connected" => true}}

      assert_received {:handle_params,
                       %{"live_view" => "PortalWeb.Resources", "connected" => true}}

      refute_more_page_views()
    end
  end

  test "a signed-out page has no account", %{conn: conn} do
    {:ok, _view, _html} = live(conn, ~p"/sign_up")

    for connected <- [false, true] do
      assert_received {:mount, %{"connected" => ^connected} = attrs}
      refute Map.has_key?(attrs, "account_id")
    end
  end

  defp refute_more_page_views do
    refute_received {:mount, _attrs}
    refute_received {:handle_params, _attrs}
  end

  defp flush_page_views do
    receive do
      {kind, _attrs} when kind in [:mount, :handle_params] -> flush_page_views()
    after
      0 -> :ok
    end
  end
end
