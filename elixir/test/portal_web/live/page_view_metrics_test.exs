defmodule PortalWeb.PageViewMetricsTest do
  use PortalWeb.ConnCase, async: true

  import Portal.AccountFixtures
  import Portal.ActorFixtures

  # The page view counters take their account from the socket in LiveView's
  # telemetry metadata, so check a real page view carries it there.
  setup do
    test_pid = self()
    handler_id = "test-page-view-metrics-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      handler_id,
      [[:phoenix, :live_view, :mount, :stop], [:phoenix, :live_view, :handle_params, :stop]],
      fn event, _measurements, metadata, _config ->
        if self() == test_pid or test_pid in Process.get(:"$callers", []),
          do: send(test_pid, {event, Portal.Telemetry.account_attributes(metadata.socket)})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  test "a signed-in page view is tagged with its account", %{conn: conn} do
    account = account_fixture()
    actor = admin_actor_fixture(account: account)

    {:ok, _view, _html} = conn |> authorize_conn(actor) |> live(~p"/#{account}/sites")

    account_id = account.id
    assert_receive {[:phoenix, :live_view, :mount, :stop], %{"account_id" => ^account_id}}
    assert_receive {[:phoenix, :live_view, :handle_params, :stop], %{"account_id" => ^account_id}}
  end

  test "a signed-out page view has no account", %{conn: conn} do
    {:ok, _view, _html} = live(conn, ~p"/sign_up")

    assert_receive {[:phoenix, :live_view, :mount, :stop], attrs}
    assert attrs == %{}
  end
end
