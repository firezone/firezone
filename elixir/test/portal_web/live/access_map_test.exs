defmodule PortalWeb.AccessMapTest do
  use PortalWeb.ConnCase, async: true

  import Ecto.Query
  import Portal.AccountFixtures
  import Portal.ActorFixtures
  import Portal.DeviceFixtures
  import Portal.GroupFixtures
  import Portal.PolicyFixtures
  import Portal.ResourceFixtures
  import Portal.SiteFixtures
  import Portal.TokenFixtures

  setup do
    account = account_fixture()
    actor = admin_actor_fixture(account: account)
    site = site_fixture(account: account, name: "HQ Office")
    gateway = gateway_fixture(account: account, site: site, name: "hq-gw-1")
    gateway_token_fixture(gateway: gateway)
    group = group_fixture(account: account, name: "Engineering")
    resource = resource_fixture(account: account, site: site, name: "GitLab")
    policy = policy_fixture(account: account, group: group, resource: resource)

    %{
      account: account,
      actor: actor,
      site: site,
      gateway: gateway,
      group: group,
      resource: resource,
      policy: policy
    }
  end

  defp open_map(conn, actor, path) do
    {:ok, lv, _html} = conn |> authorize_conn(actor) |> live(path)
    {lv, render_async(lv)}
  end

  describe "unauthorized" do
    test "redirects to sign-in when not authenticated", %{conn: conn, account: account} do
      path = ~p"/#{account}/access/map"

      assert live(conn, path) ==
               {:error,
                {:redirect,
                 %{
                   to: ~p"/#{account}/sign_in?#{%{redirect_to: path}}",
                   flash: %{"error" => "You must sign in to access that page."}
                 }}}
    end
  end

  describe "map" do
    test "draws the group, resource, site and gateway of a policy", %{
      conn: conn,
      account: account,
      actor: actor,
      group: group,
      resource: resource,
      site: site,
      gateway: gateway
    } do
      {lv, html} = open_map(conn, actor, ~p"/#{account}/access/map")

      assert html =~ "Access map"
      assert html =~ "GATEWAY / DEVICE"
      assert has_element?(lv, ~s([data-node="group:#{group.id}"]))
      assert has_element?(lv, ~s([data-node="resource:#{resource.id}"]))
      assert has_element?(lv, ~s([data-node="site:#{site.id}"]))
      assert has_element?(lv, ~s([data-node="device:#{gateway.id}"]))

      assert has_element?(
               lv,
               ~s(path[data-from="group:#{group.id}"][data-to="resource:#{resource.id}"])
             )
    end

    test "leaves out offline gateways that connected with a multi-owner token", %{
      conn: conn,
      account: account,
      actor: actor,
      site: site,
      gateway: gateway
    } do
      legacy = gateway_fixture(account: account, site: site, name: "legacy-gw")

      {lv, _html} = open_map(conn, actor, ~p"/#{account}/access/map")

      assert has_element?(lv, ~s([data-node="device:#{gateway.id}"]))
      refute has_element?(lv, ~s([data-node="device:#{legacy.id}"]))
      assert has_element?(lv, ~s([data-node="site:#{site.id}"]), "0 online · 1 offline")
    end

    test "links to the map from the sidebar", %{conn: conn, account: account, actor: actor} do
      {lv, _html} = open_map(conn, actor, ~p"/#{account}/access/map")

      assert has_element?(lv, ~s(a[href="/#{account.slug}/access/map"]), "Access map")
    end

    test "shows the empty state without policies", %{conn: conn, account: account, actor: actor} do
      Portal.Repo.delete_all(from(p in Portal.Policy, where: p.account_id == ^account.id))

      {lv, _html} = open_map(conn, actor, ~p"/#{account}/access/map")

      assert has_element?(lv, "#access-map-empty", "Nothing to show yet")
      refute has_element?(lv, "#access-map")
    end

    test "hides disabled policies until they are asked for", %{
      conn: conn,
      account: account,
      actor: actor,
      resource: resource
    } do
      contractors = group_fixture(account: account, name: "Contractors")
      disabled_policy_fixture(%{account: account, group: contractors, resource: resource})

      {lv, _html} = open_map(conn, actor, ~p"/#{account}/access/map")
      refute has_element?(lv, ~s([data-node="group:#{contractors.id}"]))
      refute has_element?(lv, "#access-map-legend-disabled")

      lv |> form("#access-map-filters-menu", %{disabled: "true"}) |> render_change()
      assert_patch(lv, ~p"/#{account}/access/map?disabled=1")

      assert has_element?(lv, ~s([data-node="group:#{contractors.id}"]))
      assert has_element?(lv, ~s(path.stroke-danger[data-from="group:#{contractors.id}"]))
      assert has_element?(lv, "#access-map-legend-disabled", "Disabled policy")
    end

    test "draws only groups and resources with two columns", %{
      conn: conn,
      account: account,
      actor: actor,
      site: site
    } do
      {lv, _html} = open_map(conn, actor, ~p"/#{account}/access/map")

      lv |> form("#access-map-filters-menu", %{cols: "2"}) |> render_change()
      assert_patch(lv, ~p"/#{account}/access/map?cols=2")

      refute has_element?(lv, ~s([data-node="site:#{site.id}"]))
      refute render(lv) =~ "THROUGH SITE"
    end

    test "shows a removable chip for each filter off its default", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {lv, _html} = open_map(conn, actor, ~p"/#{account}/access/map?cols=2&disabled=1")
      assert has_element?(lv, "#access-map-filters-button", "· 2")
      assert has_element?(lv, "#access-map-filter-chip-cols", "Hide sites and gateways")
      assert has_element?(lv, "#access-map-filter-chip-disabled", "Show disabled policies")

      lv |> element("#access-map-filter-chip-cols button") |> render_click()
      assert_patch(lv, ~p"/#{account}/access/map?disabled=1")
      refute has_element?(lv, "#access-map-filter-chip-cols")

      lv |> element("#access-map-clear-filters") |> render_click()
      assert_patch(lv, ~p"/#{account}/access/map")
      refute has_element?(lv, "[id^=access-map-filter-chip-]")
      refute has_element?(lv, "#access-map-filters-button", "·")
      refute has_element?(lv, "#access-map-clear-filters")
    end

    test "marks resources reached through a policy with conditions", %{
      conn: conn,
      account: account,
      actor: actor,
      site: site
    } do
      vpn = resource_fixture(account: account, site: site, name: "Prod VPC")
      policy_with_conditions_fixture(%{account: account, resource: vpn})

      {lv, _html} = open_map(conn, actor, ~p"/#{account}/access/map")

      assert has_element?(lv, ~s(path[data-to="resource:#{vpn.id}"][stroke-dasharray="1 3.5"]))
    end
  end

  describe "search" do
    test "narrows the map to matching boxes and their paths", %{
      conn: conn,
      account: account,
      actor: actor,
      group: group,
      site: site
    } do
      finance = group_fixture(account: account, name: "Finance")
      payroll = resource_fixture(account: account, site: site, name: "Payroll")
      policy_fixture(account: account, group: finance, resource: payroll)

      {lv, _html} = open_map(conn, actor, ~p"/#{account}/access/map")

      lv |> form("#access-map-search", %{q: "payroll"}) |> render_change()
      assert_patch(lv, ~p"/#{account}/access/map?q=payroll")

      assert has_element?(lv, ~s([data-node="group:#{finance.id}"]))
      refute has_element?(lv, ~s([data-node="group:#{group.id}"]))
    end

    test "keeps the map mounted through a search that matches nothing", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {lv, _html} = open_map(conn, actor, ~p"/#{account}/access/map")
      assert has_element?(lv, ~s(#access-map[data-empty="false"]))

      lv |> form("#access-map-search", %{q: "zzz-nothing"}) |> render_change()
      assert has_element?(lv, ~s(#access-map[data-empty="true"]))
      assert has_element?(lv, "#access-map-empty", ~s(Nothing matches "zzz-nothing"))

      lv |> form("#access-map-search", %{q: ""}) |> render_change()
      assert has_element?(lv, ~s(#access-map[data-empty="false"]))
      refute has_element?(lv, "#access-map-empty")
    end

    test "says when nothing matches", %{conn: conn, account: account, actor: actor} do
      {lv, _html} = open_map(conn, actor, ~p"/#{account}/access/map?q=zzz-nothing")

      assert has_element?(lv, "#access-map-empty", ~s(Nothing matches "zzz-nothing"))
      # The map stays mounted under the message, so the hook keeps its zoom.
      assert has_element?(lv, ~s(#access-map[data-empty="true"]))
    end
  end

  describe "drawer" do
    test "opens for the box in ?pin= with everything connected to it", %{
      conn: conn,
      account: account,
      actor: actor,
      group: group,
      resource: resource,
      site: site,
      gateway: gateway
    } do
      {lv, _html} = open_map(conn, actor, ~p"/#{account}/access/map?pin=group:#{group.id}")

      assert has_element?(lv, "#access-map-drawer-title", "Engineering")
      assert has_element?(lv, "#access-map-drawer-resources", resource.name)
      assert has_element?(lv, "#access-map-drawer-sites", site.name)
      assert has_element?(lv, "#access-map-drawer-devices", gateway.name)
      refute has_element?(lv, "#access-map-drawer-groups")

      assert has_element?(
               lv,
               ~s(#access-map-drawer-open[href="/#{account.slug}/groups/#{group.id}"]),
               "Open group"
             )
    end

    test "ignores a pin for a box that is not on the map", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {lv, _html} =
        open_map(conn, actor, ~p"/#{account}/access/map?pin=group:#{Ecto.UUID.generate()}")

      refute has_element?(lv, "#access-map-drawer-title")
      assert has_element?(lv, ~s(#access-map-drawer[aria-hidden="true"]))
    end

    test "clicking a box selects it, and clicking it again clears it", %{
      conn: conn,
      account: account,
      actor: actor,
      resource: resource
    } do
      {lv, _html} = open_map(conn, actor, ~p"/#{account}/access/map")
      node = ~s(#access-map [data-node="resource:#{resource.id}"])

      lv |> element(node) |> render_click()
      assert_patch(lv, ~p"/#{account}/access/map?#{[pin: "resource:#{resource.id}"]}")
      assert has_element?(lv, "#access-map-drawer-title", resource.name)
      assert has_element?(lv, "#access-map-drawer-groups", "Engineering")

      lv |> element(node) |> render_click()
      assert_patch(lv, ~p"/#{account}/access/map")
      refute has_element?(lv, "#access-map-drawer-title")
    end

    test "closes on Escape", %{conn: conn, account: account, actor: actor, group: group} do
      {lv, _html} = open_map(conn, actor, ~p"/#{account}/access/map?pin=group:#{group.id}")

      render_keydown(lv, "unpin", %{"key" => "Escape"})
      assert_patch(lv, ~p"/#{account}/access/map")
    end

    test "explains a policy whose group was deleted", %{
      conn: conn,
      account: account,
      actor: actor,
      policy: policy
    } do
      Portal.Repo.update_all(
        from(p in Portal.Policy, where: p.id == ^policy.id),
        set: [group_id: nil, group_idp_id: "okta-group-1"]
      )

      {lv, _html} = open_map(conn, actor, ~p"/#{account}/access/map?pin=orphan:okta-group-1")

      assert has_element?(lv, ~s([data-node="orphan:okta-group-1"]), "Group deleted")
      assert has_element?(lv, "#access-map-orphan-note", "okta-group-1")
      assert has_element?(lv, ~s(#access-map-drawer-open[href="/#{account.slug}/policies"]))
    end
  end

  describe "live updates" do
    test "redraws after a reload", %{
      conn: conn,
      account: account,
      actor: actor,
      resource: resource
    } do
      {lv, _html} = open_map(conn, actor, ~p"/#{account}/access/map")

      support = group_fixture(account: account, name: "Support")
      policy_fixture(account: account, group: support, resource: resource)

      send(lv.pid, %Portal.Changes.Change{op: :insert, struct: %Portal.Policy{}})
      send(lv.pid, :reload)
      render_async(lv)

      assert has_element?(lv, ~s([data-node="group:#{support.id}"]))
    end

    test "ignores messages it does not handle", %{conn: conn, account: account, actor: actor} do
      {lv, _html} = open_map(conn, actor, ~p"/#{account}/access/map")

      send(lv.pid, {:unexpected, :message})

      assert render(lv) =~ "Access map"
    end
  end
end
