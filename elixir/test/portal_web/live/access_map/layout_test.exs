defmodule PortalWeb.AccessMap.LayoutTest do
  use ExUnit.Case, async: true

  alias Portal.Resource.DeviceMembershipCriteria
  alias PortalWeb.AccessMap.Layout

  @account %Portal.Account{id: "0d7b9d3c-6c1a-4c1e-8f0e-9d3f0a2b1c00", slug: "acme"}

  defp data(overrides \\ %{}) do
    Map.merge(
      %{
        policies: [
          policy("p-eng-git", "eng", "Engineering", "git"),
          policy("p-eng-db", "eng", "Engineering", "db", conditional?: true),
          policy("p-fin-pay", "fin", "Finance", "pay")
        ],
        resources: [
          resource("git", "gitlab.corp.example", :dns, "hq"),
          resource("db", "Postgres", :ip, "aws", "10.0.4.12"),
          resource("pay", "Payroll", :dns, "hq"),
          resource("unused", "Nobody's", :dns, "hq")
        ],
        sites: [%{id: "hq", name: "HQ Office"}, %{id: "aws", name: "AWS"}],
        site_devices: [
          %{site_id: "hq", device_id: "gw-1", name: "hq-gw-1"},
          %{site_id: "aws", device_id: "gw-2", name: "aws-gw-1"}
        ],
        pool_devices: [],
        online_ids: MapSet.new(["gw-1"]),
        single_owner_ids: MapSet.new(["gw-2"])
      },
      overrides
    )
  end

  defp policy(id, group_id, group_name, resource_id, opts \\ []) do
    %{
      id: id,
      group_id: group_id,
      group_idp_id: Keyword.get(opts, :group_idp_id),
      group_name: group_name,
      resource_id: resource_id,
      is_disabled: Keyword.get(opts, :is_disabled, false),
      conditional?: Keyword.get(opts, :conditional?, false)
    }
  end

  defp resource(id, name, type, site_id, address \\ nil) do
    %{
      id: id,
      name: name,
      type: type,
      site_id: site_id,
      address: address || name,
      device_membership_criteria: nil
    }
  end

  defp ids(graph), do: graph.nodes |> Enum.map(& &1.id) |> Enum.sort()
  defp node(graph, id), do: Enum.find(graph.nodes, &(&1.id == id))

  describe "build/3" do
    test "draws groups, the resources their policies grant, sites and gateways" do
      graph = Layout.build(data(), @account)

      assert ids(graph) ==
               Enum.sort([
                 "group:eng",
                 "group:fin",
                 "resource:git",
                 "resource:db",
                 "resource:pay",
                 "site:hq",
                 "site:aws",
                 "device:gw-1",
                 "device:gw-2"
               ])

      assert Enum.map(graph.headings, &elem(&1, 0)) ==
               ["WHO", "CAN REACH", "THROUGH SITE", "GATEWAY / DEVICE"]

      assert %{from: "group:eng", to: "resource:db", conditional: true} =
               Enum.find(graph.edges, &(&1.to == "resource:db"))

      assert Enum.all?(graph.edges, &String.starts_with?(&1.d, "M"))
      assert node(graph, "group:eng").href == "/acme/groups/eng"
    end

    test "leaves out a column, and its heading, when it has no boxes" do
      graph = Layout.build(data(%{site_devices: []}), @account)

      assert Enum.map(graph.headings, &elem(&1, 0)) == ["WHO", "CAN REACH", "THROUGH SITE"]
      refute Enum.any?(graph.nodes, &(&1.col == :d))
      assert graph.width < Layout.build(data(), @account).width
    end

    test "leaves out resources no policy grants" do
      refute "resource:unused" in ids(Layout.build(data(), @account))
    end

    test "marks gateways by presence" do
      graph = Layout.build(data(), @account)

      assert node(graph, "device:gw-1").online
      refute node(graph, "device:gw-2").online
      assert node(graph, "site:hq").sub == "1 online"
      assert node(graph, "site:aws").sub == "0 online · 1 offline"
    end

    test "leaves out offline gateways that connected with a multi-owner token" do
      data =
        data(%{
          site_devices: [
            %{site_id: "hq", device_id: "gw-1", name: "online legacy"},
            %{site_id: "hq", device_id: "gw-3", name: "offline single-owner"},
            %{site_id: "hq", device_id: "gw-4", name: "offline legacy"}
          ],
          single_owner_ids: MapSet.new(["gw-3"])
        })

      graph = Layout.build(data, @account)

      assert "device:gw-1" in ids(graph)
      assert "device:gw-3" in ids(graph)
      refute "device:gw-4" in ids(graph)
      refute Enum.any?(graph.edges, &(&1.to == "device:gw-4"))
      assert node(graph, "site:hq").sub == "1 online · 1 offline"
    end

    test "with cols: 2 draws only groups and resources" do
      graph = Layout.build(data(), @account, cols: 2)

      assert Enum.all?(graph.nodes, &(&1.col in [:g, :r]))
      assert Enum.map(graph.headings, &elem(&1, 0)) == ["WHO", "CAN REACH"]
    end

    test "hides disabled policies unless asked" do
      data =
        data(%{
          policies: [
            policy("p1", "eng", "Engineering", "git"),
            policy("p2", "con", "Contractors", "pay", is_disabled: true)
          ]
        })

      refute "group:con" in ids(Layout.build(data, @account))

      graph = Layout.build(data, @account, show_disabled: true)
      assert "group:con" in ids(graph)
      assert %{disabled: true} = Enum.find(graph.edges, &(&1.from == "group:con"))
    end

    test "search keeps matching boxes and everything connected to them" do
      graph = Layout.build(data(), @account, search: "payroll")

      assert ids(graph) == Enum.sort(["group:fin", "resource:pay", "site:hq", "device:gw-1"])
    end

    test "search with no match draws nothing" do
      assert Layout.build(data(), @account, search: "nothing like this").nodes == []
    end

    test "a policy whose group was deleted becomes one dashed box per directory group" do
      data =
        data(%{
          policies: [
            policy("p1", nil, nil, "git", group_idp_id: "okta-123"),
            policy("p2", nil, nil, "pay", group_idp_id: "okta-123"),
            policy("p3", nil, nil, "db")
          ]
        })

      graph = Layout.build(data, @account)
      orphans = Enum.filter(graph.nodes, &(&1.kind == :orphan))

      assert Enum.map(orphans, & &1.id) |> Enum.sort() ==
               ["orphan:okta-123", "orphan:policy-p3"]

      assert %{title: "Group deleted", sub: "okta-123", dashed: true} =
               node(graph, "orphan:okta-123")

      assert graph.edges |> Enum.filter(&(&1.from == "orphan:okta-123")) |> Enum.all?(& &1.dashed)
    end

    test "lists at most 10 gateways per site, online first, then one box for the rest" do
      gateways =
        for n <- 1..13 do
          %{site_id: "hq", device_id: "gw-#{n}", name: "gw-#{String.pad_leading("#{n}", 2, "0")}"}
        end

      data =
        data(%{
          site_devices: gateways,
          online_ids: MapSet.new(["gw-13", "gw-12"]),
          single_owner_ids: MapSet.new(gateways, & &1.device_id)
        })

      graph = Layout.build(data, @account)

      shown = graph.nodes |> Enum.filter(&(&1.kind == :device)) |> Enum.map(& &1.id)
      assert length(shown) == 10
      assert "device:gw-13" in shown
      assert "device:gw-12" in shown

      assert %{title: "3 more gateways", href: "/acme/sites/hq"} = node(graph, "more:hq")
      assert Enum.any?(graph.edges, &(&1.from == "site:hq" and &1.to == "more:hq"))
      refute Enum.any?(graph.edges, &(&1.to == "device:gw-11"))
    end

    test "search finds a gateway beyond the per-site limit" do
      gateways = for n <- 1..13, do: %{site_id: "hq", device_id: "gw-#{n}", name: "gateway #{n}"}
      single_owner_ids = MapSet.new(gateways, & &1.device_id)

      graph =
        Layout.build(
          data(%{site_devices: gateways, single_owner_ids: single_owner_ids}),
          @account,
          search: "gateway 13"
        )

      assert "device:gw-13" in ids(graph)
      refute Enum.any?(graph.nodes, &(&1.kind == :more_devices))
    end

    test "the column cap drops the groups, sites and gateways left without a resource" do
      resources =
        for n <- 1..501,
            do: resource("r#{n}", "res #{String.pad_leading("#{n}", 3, "0")}", :dns, "hq")

      policies = for n <- 1..500, do: policy("p#{n}", "big", "Big", "r#{n}")

      lonely = [
        policy("p501", "lonely", "Lonely", "r501"),
        policy("p502", "lonely-site", "Lonely site", "far")
      ]

      # Resources sort by site, so the one in "zz" comes after the 501 in "hq".
      data =
        data(%{
          resources: [resource("far", "far", :dns, "zz") | resources],
          policies: policies ++ lonely,
          sites: [%{id: "hq", name: "HQ Office"}, %{id: "zz", name: "Far away"}],
          site_devices: [
            %{site_id: "hq", device_id: "gw-1", name: "hq-gw-1"},
            %{site_id: "zz", device_id: "gw-2", name: "far-gw-1"}
          ]
        })

      graph = Layout.build(data, @account)

      assert graph.notes == ["Showing 500 of 502 resources."]
      assert "group:big" in ids(graph)
      refute "group:lonely" in ids(graph)
      refute "group:lonely-site" in ids(graph)
      refute "site:zz" in ids(graph)
      refute "device:gw-2" in ids(graph)
      assert "device:gw-1" in ids(graph)
    end

    test "device pools go below the rest and point at their devices" do
      own = resource("own", "My devices", :device_pool, nil)
      own = %{own | device_membership_criteria: DeviceMembershipCriteria.own_devices()}
      listed = resource("lab", "Lab", :device_pool, nil)
      listed = %{listed | device_membership_criteria: DeviceMembershipCriteria.devices(["d-1"])}

      data =
        data(%{
          policies: [
            policy("p1", "eng", "Engineering", "own"),
            policy("p2", "eng", "Engineering", "lab")
          ],
          resources: [own, listed],
          pool_devices: [%{device_id: "d-1", name: "lab-box"}]
        })

      graph = Layout.build(data, @account)

      # The label fits its box whole.
      assert %{
               title: "Everyone's own devices",
               label: "Everyone's own devices",
               dashed: true,
               section: 2
             } =
               node(graph, "devices:own")

      assert %{title: "lab-box", section: 2} = node(graph, "device:d-1")
      assert %{dashed: true} = Enum.find(graph.edges, &(&1.to == "device:d-1"))
      assert node(graph, "resource:own").y > node(graph, "group:eng").y
    end
  end

  describe "related/2" do
    test "lists what a group reaches, flagging resources reached only with conditions" do
      graph = Layout.build(data(), @account)

      assert %{
               node: %{id: "group:eng"},
               groups: [],
               resources: resources,
               sites: sites,
               devices: devices
             } =
               Layout.related(graph, "group:eng")

      assert resources |> Enum.map(&{&1.id, &1.conditional}) |> Enum.sort() ==
               [{"resource:db", true}, {"resource:git", false}]

      assert sites |> Enum.map(& &1.id) |> Enum.sort() == ["site:aws", "site:hq"]
      assert devices |> Enum.map(& &1.id) |> Enum.sort() == ["device:gw-1", "device:gw-2"]
    end

    test "lists the groups that reach a site" do
      graph = Layout.build(data(), @account)
      %{groups: groups} = Layout.related(graph, "site:hq")

      assert groups |> Enum.map(& &1.id) |> Enum.sort() == ["group:eng", "group:fin"]
    end

    test "returns nil for nothing or a box not on the map" do
      graph = Layout.build(data(), @account)

      assert Layout.related(graph, nil) == nil
      assert Layout.related(graph, "group:missing") == nil
    end
  end

  describe "reach/2" do
    test "walks downstream and upstream but not sideways" do
      edges = [
        %{from: "a", to: "b"},
        %{from: "b", to: "c"},
        %{from: "x", to: "b"},
        %{from: "y", to: "z"}
      ]

      assert Layout.reach(edges, "a") == MapSet.new(["a", "b", "c"])
      assert Layout.reach(edges, "b") == MapSet.new(["a", "b", "c", "x"])
    end
  end
end
