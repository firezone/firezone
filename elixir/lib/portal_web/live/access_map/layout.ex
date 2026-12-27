defmodule PortalWeb.AccessMap.Layout do
  @moduledoc """
  Turns the account's policies, resources, sites and devices into the boxes and
  curves of the access map, with coordinates.

  The map has four columns: groups (WHO), the resources their policies grant
  (CAN REACH), the sites those resources are in (THROUGH SITE), and the devices
  that serve each site or that a device pool reaches (GATEWAY / DEVICE). With
  `cols: 2` only the first two columns are drawn.

  Device pools and the devices they reach sit in a second section below the
  rest, since they skip the site column.

  A site lists its online gateways and its offline single-owner ones, as the
  Sites page does: a single-owner token was minted for one gateway, so that
  gateway is expected online. An offline gateway that connected with a legacy
  multi-owner token is left out, since one such token can leave many stale
  gateways behind.
  """
  use PortalWeb, :verified_routes

  @node_height 40
  @row 52
  @top 30
  @section_gap 30
  @column_gap 90
  @wrap_gap 24
  # A long column wraps into sub-columns until the map is about this much wider than tall.
  @aspect 1.4
  @min_rows 12

  @titles %{g: "WHO", r: "CAN REACH", s: "THROUGH SITE", d: "GATEWAY / DEVICE"}
  @widths %{g: 190, r: 230, s: 190, d: 210}
  @chars %{g: 24, r: 28, s: 24, d: 22}

  @gateways_per_site 10
  @column_cap 500

  @type node_kind :: :group | :orphan | :resource | :site | :device | :devices | :more_devices
  @type graph_node :: %{
          id: String.t(),
          kind: node_kind(),
          col: :g | :r | :s | :d,
          title: String.t(),
          label: String.t(),
          sub: String.t() | nil,
          href: String.t() | nil,
          dashed: boolean(),
          online: boolean(),
          section: 1 | 2
        }
  @type edge :: %{
          from: String.t(),
          to: String.t(),
          dashed: boolean(),
          conditional: boolean(),
          disabled: boolean()
        }
  @type graph :: %{
          nodes: [map()],
          edges: [map()],
          width: non_neg_integer(),
          height: non_neg_integer(),
          headings: [{String.t(), non_neg_integer()}],
          notes: [String.t()]
        }

  @doc "The height of every box, for the template."
  @spec node_height() :: pos_integer()
  def node_height, do: @node_height

  @doc """
  Builds the map.

  Options:

    * `:search` - keep only the boxes whose name or subtitle contains it, with
      everything they reach and everything that reaches them
    * `:cols` - `4` (default) or `2`
    * `:show_disabled` - draw disabled policies too (default `false`)
  """
  @spec build(map(), Portal.Account.t() | String.t(), keyword()) :: graph()
  def build(data, account, opts \\ []) do
    search = opts |> Keyword.get(:search, "") |> to_string() |> String.trim()
    cols = Keyword.get(opts, :cols, 4)
    show_disabled = Keyword.get(opts, :show_disabled, false)

    {nodes, edges} = graph(data, account, cols, show_disabled)
    {nodes, edges} = filter(nodes, edges, search)
    {nodes, edges} = limit_gateways(nodes, edges, account)
    {nodes, notes} = cap(nodes)

    ids = MapSet.new(nodes, & &1.id)
    edges = Enum.filter(edges, &(MapSet.member?(ids, &1.from) and MapSet.member?(ids, &1.to)))
    {nodes, edges} = prune(nodes, edges)

    columns = if cols == 2, do: [:g, :r], else: [:g, :r, :s, :d]
    {nodes, width, height, headings} = place(nodes, columns)
    by_id = Map.new(nodes, &{&1.id, &1})

    %{
      nodes: nodes,
      edges: Enum.map(edges, &Map.put(&1, :d, curve(by_id[&1.from], by_id[&1.to]))),
      width: width,
      height: height,
      headings: headings,
      notes: notes
    }
  end

  @doc """
  Every node downstream of `ids` (one id or a list), plus every node upstream of them.
  """
  @spec reach([edge()], String.t() | [String.t()]) :: MapSet.t()
  def reach(edges, ids) do
    ids = List.wrap(ids)
    down = edges |> Enum.group_by(& &1.from, & &1.to) |> walk(ids)
    up = edges |> Enum.group_by(& &1.to, & &1.from) |> walk(ids)
    MapSet.union(down, up)
  end

  @doc """
  What the drawer lists for the node `id`: the node and the related nodes by kind.
  Returns `nil` when the node is not on the map.
  """
  @spec related(graph(), String.t() | nil) :: map() | nil
  def related(_graph, nil), do: nil

  def related(graph, id) do
    case Enum.find(graph.nodes, &(&1.id == id)) do
      nil ->
        nil

      node ->
        reach = reach(graph.edges, id)
        others = Enum.filter(graph.nodes, &(&1.id != id and MapSet.member?(reach, &1.id)))
        conditional = conditional_targets(graph.edges, id)

        %{
          node: node,
          groups: Enum.filter(others, &(&1.kind in [:group, :orphan])),
          resources:
            others
            |> Enum.filter(&(&1.kind == :resource))
            |> Enum.map(&Map.put(&1, :conditional, MapSet.member?(conditional, &1.id))),
          sites: Enum.filter(others, &(&1.kind == :site)),
          devices: Enum.filter(others, &(&1.kind in [:device, :devices, :more_devices]))
        }
    end
  end

  # For a group, the resources it reaches only through policies with conditions.
  # For any other node, the resources that have such a policy at all.
  defp conditional_targets(edges, id) do
    if String.starts_with?(id, ["group:", "orphan:"]) do
      for %{from: ^id, conditional: true, to: to} <- edges, into: MapSet.new(), do: to
    else
      for %{conditional: true, to: to} <- edges, into: MapSet.new(), do: to
    end
  end

  # ---- Building the nodes and edges ----

  defp graph(data, account, cols, show_disabled) do
    policies =
      if show_disabled, do: data.policies, else: Enum.reject(data.policies, & &1.is_disabled)

    resource_ids = policies |> MapSet.new(& &1.resource_id)
    resources = Enum.filter(data.resources, &MapSet.member?(resource_ids, &1.id))
    resources_by_id = Map.new(resources, &{&1.id, &1})

    groups =
      policies
      |> Enum.uniq_by(&who_id/1)
      |> Enum.map(&who_node(&1, account))
      |> Enum.sort_by(&{&1.kind == :orphan, String.downcase(&1.title)})

    {pools, routed} = Enum.split_with(resources, &(&1.type == :device_pool))
    routed = Enum.sort_by(routed, &{&1.site_id || "", String.downcase(&1.name)})
    pools = Enum.sort_by(pools, &String.downcase(&1.name))

    resource_nodes =
      Enum.map(routed, &resource_node(&1, account)) ++
        Enum.map(
          pools,
          &(&1
            |> resource_node(account)
            |> Map.merge(%{dashed: true, section: 2}))
        )

    policy_edges =
      policies
      |> Enum.filter(&Map.has_key?(resources_by_id, &1.resource_id))
      |> Enum.map(fn policy ->
        orphan? = is_nil(policy.group_id)

        edge(who_id(policy), "resource:#{policy.resource_id}",
          dashed: orphan?,
          conditional: policy.conditional?,
          disabled: policy.is_disabled
        )
      end)

    if cols == 2 do
      {groups ++ resource_nodes, Enum.uniq(policy_edges)}
    else
      {site_nodes, device_nodes, site_edges} = sites_and_gateways(routed, data, account)
      {pool_nodes, pool_edges} = pool_devices(pools, data, account)
      site_device_ids = MapSet.new(device_nodes, & &1.id)
      pool_nodes = Enum.reject(pool_nodes, &MapSet.member?(site_device_ids, &1.id))

      {groups ++ resource_nodes ++ site_nodes ++ device_nodes ++ pool_nodes,
       Enum.uniq(policy_edges ++ site_edges ++ pool_edges)}
    end
  end

  # A policy whose group was deleted keeps the group's directory id, if it had one.
  # All of a deleted group's policies share one box.
  defp who_id(%{group_id: nil, group_idp_id: idp_id}) when is_binary(idp_id),
    do: "orphan:#{idp_id}"

  defp who_id(%{group_id: nil, id: policy_id}), do: "orphan:policy-#{policy_id}"
  defp who_id(%{group_id: group_id}), do: "group:#{group_id}"

  defp who_node(%{group_id: nil, group_idp_id: idp_id} = policy, account) do
    policy
    |> who_id()
    |> make_node(:orphan, :g, "Group deleted", ~p"/#{account}/policies", idp_id)
    |> Map.put(:dashed, true)
  end

  defp who_node(policy, account) do
    make_node(
      "group:#{policy.group_id}",
      :group,
      :g,
      policy.group_name,
      ~p"/#{account}/groups/#{policy.group_id}"
    )
  end

  defp resource_node(resource, account) do
    "resource:#{resource.id}"
    |> make_node(
      :resource,
      :r,
      resource.name,
      ~p"/#{account}/resources/#{resource.id}",
      resource_sub(resource)
    )
  end

  defp resource_sub(%{type: :internet}), do: "Internet"
  defp resource_sub(%{type: :device_pool}), do: "Device pool"
  defp resource_sub(resource), do: resource.address

  defp sites_and_gateways(routed, data, account) do
    used_sites = routed |> Enum.map(& &1.site_id) |> Enum.reject(&is_nil/1) |> MapSet.new()

    site_devices =
      Enum.filter(data.site_devices, fn sd ->
        MapSet.member?(used_sites, sd.site_id) and
          (MapSet.member?(data.online_ids, sd.device_id) or
             MapSet.member?(data.single_owner_ids, sd.device_id))
      end)

    devices_by_site = Enum.group_by(site_devices, & &1.site_id)

    site_nodes =
      data.sites
      |> Enum.filter(&MapSet.member?(used_sites, &1.id))
      |> Enum.map(fn site ->
        devices = Map.get(devices_by_site, site.id, [])
        online = Enum.count(devices, &MapSet.member?(data.online_ids, &1.device_id))

        make_node(
          "site:#{site.id}",
          :site,
          :s,
          site.name,
          ~p"/#{account}/sites/#{site.id}",
          gateway_count(online, length(devices) - online)
        )
      end)

    device_nodes =
      site_devices
      |> Enum.uniq_by(& &1.device_id)
      |> Enum.map(&(&1 |> device_node(account, data.online_ids) |> Map.put(:site_id, &1.site_id)))

    edges =
      for(
        resource <- routed,
        resource.site_id,
        do: edge("resource:#{resource.id}", "site:#{resource.site_id}")
      ) ++
        for(sd <- site_devices, do: edge("site:#{sd.site_id}", "device:#{sd.device_id}"))

    {site_nodes, device_nodes, edges}
  end

  # Worded as on the Sites page; offline counts only single-owner gateways.
  defp gateway_count(online, 0), do: "#{online} online"
  defp gateway_count(online, offline), do: "#{online} online · #{offline} offline"

  defp pool_devices(pools, data, account) do
    devices_by_id = Map.new(data.pool_devices, &{&1.device_id, &1})

    {nodes, edges} =
      pools
      |> Enum.map(&pool_targets(&1, devices_by_id, data.online_ids, account))
      |> Enum.unzip()

    {nodes |> List.flatten() |> Enum.uniq_by(& &1.id), List.flatten(edges)}
  end

  defp pool_targets(pool, devices_by_id, online_ids, account) do
    from = "resource:#{pool.id}"

    case pool_device_ids(pool.device_membership_criteria) do
      {:ok, ids} ->
        listed =
          for id <- ids, device = devices_by_id[id] do
            device |> device_node(account, online_ids) |> Map.put(:section, 2)
          end

        {listed, Enum.map(listed, &edge(from, &1.id, dashed: true))}

      :error ->
        id = "devices:#{pool.id}"

        summary =
          id
          |> make_node(:devices, :d, pool_label(pool.device_membership_criteria), nil)
          |> Map.merge(%{dashed: true, section: 2})

        {[summary], [edge(from, id, dashed: true)]}
    end
  end

  defp pool_device_ids(nil), do: :error

  defp pool_device_ids(criteria),
    do: Portal.Resource.DeviceMembershipCriteria.device_ids(criteria)

  defp pool_label(nil), do: "No devices"

  defp pool_label(criteria) do
    case Portal.Resource.DeviceMembershipCriteria.kind(criteria) do
      :own_devices -> "Everyone's own devices"
      :all_devices -> "All devices"
      :actor_group -> "A group's devices"
      _kind -> "Devices"
    end
  end

  defp device_node(row, account, online_ids) do
    "device:#{row.device_id}"
    |> make_node(:device, :d, row.name, ~p"/#{account}/devices/#{row.device_id}")
    |> Map.put(:online, MapSet.member?(online_ids, row.device_id))
  end

  defp make_node(id, kind, col, title, href, sub \\ nil) do
    title = title || ""

    %{
      id: id,
      kind: kind,
      col: col,
      title: title,
      label: truncate(title, @chars[col]),
      sub: sub && truncate(sub, @chars[col] + 4),
      href: href,
      dashed: false,
      online: false,
      section: 1
    }
  end

  defp edge(from, to, opts \\ []) do
    %{
      from: from,
      to: to,
      dashed: Keyword.get(opts, :dashed, false),
      conditional: Keyword.get(opts, :conditional, false),
      disabled: Keyword.get(opts, :disabled, false)
    }
  end

  defp truncate(text, max) do
    if String.length(text) > max, do: String.slice(text, 0, max - 1) <> "…", else: text
  end

  # ---- Search, limits and caps ----

  defp filter(nodes, edges, ""), do: {nodes, edges}

  defp filter(nodes, edges, search) do
    needle = String.downcase(search)

    keep =
      nodes
      |> Enum.filter(&matches?(&1, needle))
      |> Enum.map(& &1.id)
      |> then(&reach(edges, &1))

    {Enum.filter(nodes, &MapSet.member?(keep, &1.id)),
     Enum.filter(edges, &(MapSet.member?(keep, &1.from) and MapSet.member?(keep, &1.to)))}
  end

  defp matches?(node, needle) do
    String.contains?(String.downcase(node.title), needle) or
      (is_binary(node.sub) and String.contains?(String.downcase(node.sub), needle))
  end

  # Each site lists its first gateways, online ones first, and one box for the rest.
  # The search runs before this, so a gateway found by name is always shown.
  defp limit_gateways(nodes, edges, account) do
    {gateways, others} =
      Enum.split_with(nodes, &(&1.kind == :device and Map.has_key?(&1, :site_id)))

    {kept, more} =
      gateways
      |> Enum.group_by(& &1.site_id)
      |> Enum.reduce({[], []}, fn {site_id, site_gateways}, {kept, more} ->
        sorted = Enum.sort_by(site_gateways, &{not &1.online, String.downcase(&1.title)})
        {shown, hidden} = Enum.split(sorted, @gateways_per_site)

        case hidden do
          [] -> {kept ++ shown, more}
          _ -> {kept ++ shown, [more_node(site_id, length(hidden), account) | more]}
        end
      end)

    hidden = MapSet.difference(MapSet.new(gateways, & &1.id), MapSet.new(kept, & &1.id))

    edges =
      Enum.reject(edges, &MapSet.member?(hidden, &1.to)) ++
        Enum.map(more, &edge("site:#{&1.site_id}", &1.id, dashed: true))

    {others ++ kept ++ more, edges}
  end

  defp more_node(site_id, count, account) do
    label = if count == 1, do: "1 more gateway", else: "#{count} more gateways"

    "more:#{site_id}"
    |> make_node(
      :more_devices,
      :d,
      label,
      ~p"/#{account}/sites/#{site_id}",
      "Open the site to see all"
    )
    |> Map.merge(%{dashed: true, site_id: site_id})
  end

  # The cap can drop every resource of a group, or every resource behind a site.
  # Keep a group only while it still grants a resource on the map, and a site or a
  # device only while something on the map still leads to it, column by column.
  defp prune(nodes, edges) do
    kept =
      Enum.reduce([:r, :s, :d], MapSet.new(nodes, & &1.id), fn col, kept ->
        reached =
          for %{from: from, to: to} <- edges,
              MapSet.member?(kept, from),
              into: MapSet.new(),
              do: to

        nodes
        |> Enum.filter(&(&1.col == col and not MapSet.member?(reached, &1.id)))
        |> Enum.reduce(kept, &MapSet.delete(&2, &1.id))
      end)

    granting =
      for %{from: from, to: to} <- edges, MapSet.member?(kept, to), into: MapSet.new(), do: from

    kept =
      nodes
      |> Enum.filter(&(&1.col == :g and not MapSet.member?(granting, &1.id)))
      |> Enum.reduce(kept, &MapSet.delete(&2, &1.id))

    {Enum.filter(nodes, &MapSet.member?(kept, &1.id)),
     Enum.filter(edges, &(MapSet.member?(kept, &1.from) and MapSet.member?(kept, &1.to)))}
  end

  defp cap(nodes) do
    nodes
    |> Enum.group_by(& &1.col)
    |> Enum.sort_by(fn {col, _nodes} -> Enum.find_index([:g, :r, :s, :d], &(&1 == col)) end)
    |> Enum.reduce({nodes, []}, fn {col, col_nodes}, {kept, notes} ->
      if length(col_nodes) > @column_cap do
        dropped = col_nodes |> Enum.drop(@column_cap) |> MapSet.new(& &1.id)

        {Enum.reject(kept, &MapSet.member?(dropped, &1.id)),
         notes ++ ["Showing #{@column_cap} of #{length(col_nodes)} #{col_name(col)}."]}
      else
        {kept, notes}
      end
    end)
  end

  defp col_name(:g), do: "groups"
  defp col_name(:r), do: "resources"
  defp col_name(:s), do: "sites"
  defp col_name(:d), do: "gateways and devices"

  # ---- Placing the boxes ----

  # Columns too tall for the map's shape wrap into sub-columns; both sections share
  # the same columns so the headings line up. A column with no boxes, such as the
  # gateways of a site that has none to show, is left out with its heading.
  defp place(nodes, columns) do
    used = MapSet.new(nodes, & &1.col)
    columns = Enum.filter(columns, &MapSet.member?(used, &1))

    first = Enum.filter(nodes, &(&1.section == 1))
    second = Enum.filter(nodes, &(&1.section == 2))
    counts = [Enum.frequencies_by(first, & &1.col), Enum.frequencies_by(second, & &1.col)]
    rows = rows_per_column(counts, columns)
    {xs, width} = column_positions(counts, rows, columns)

    {first, bottom} = place_section(first, @top, rows, xs)
    second_top = if first == [], do: @top, else: bottom + @section_gap
    {second, bottom} = place_section(second, second_top, rows, xs)

    headings = Enum.map(columns, &{@titles[&1], xs[&1]})
    {first ++ second, width, max(bottom, @top) + 10, headings}
  end

  defp rows_per_column(counts, columns) do
    tallest = counts |> Enum.flat_map(&Map.values/1) |> Enum.max(fn -> 1 end)

    if tallest <= @min_rows do
      tallest
    else
      Enum.find(tallest..@min_rows//-1, @min_rows, fn rows ->
        {_xs, width} = column_positions(counts, rows, columns)
        height = Enum.sum(Enum.map(counts, &section_rows(&1, rows))) * @row
        width >= height * @aspect
      end)
    end
  end

  defp section_rows(counts, rows) do
    counts |> Map.values() |> Enum.map(&min(&1, rows)) |> Enum.max(fn -> 0 end)
  end

  defp wraps(counts, col, rows) do
    counts |> Enum.map(&ceil_div(Map.get(&1, col, 0), rows)) |> Enum.max() |> max(1)
  end

  defp column_positions(counts, rows, columns) do
    {xs, right} =
      Enum.reduce(columns, {%{}, 0}, fn col, {xs, x} ->
        span = wraps(counts, col, rows) * (@widths[col] + @wrap_gap) - @wrap_gap
        {Map.put(xs, col, x), x + span + @column_gap}
      end)

    {xs, right - @column_gap}
  end

  defp ceil_div(0, _rows), do: 0
  defp ceil_div(count, rows), do: div(count + rows - 1, rows)

  defp place_section([], top, _rows, _xs), do: {[], top}

  defp place_section(nodes, top, rows, xs) do
    by_col = Enum.group_by(nodes, & &1.col)
    tallest = by_col |> Map.values() |> Enum.map(&min(length(&1), rows)) |> Enum.max()
    span = (tallest - 1) * @row

    placed =
      Enum.flat_map(by_col, fn {col, col_nodes} ->
        count = length(col_nodes)
        offset = if count < rows, do: div(span - (count - 1) * @row, 2), else: 0

        col_nodes
        |> Enum.with_index()
        |> Enum.map(fn {node, index} ->
          wrap = div(index, rows)
          x = xs[col] + wrap * (@widths[col] + @wrap_gap)
          Map.merge(node, %{x: x, w: @widths[col], y: top + offset + rem(index, rows) * @row})
        end)
      end)

    {Enum.sort_by(placed, &{&1.section, &1.x, &1.y}), top + span + @node_height}
  end

  defp curve(a, b) do
    x1 = a.x + a.w
    x2 = b.x
    y1 = a.y + div(@node_height, 2)
    y2 = b.y + div(@node_height, 2)
    m = div(x1 + x2, 2)
    "M#{x1},#{y1} C#{m},#{y1} #{m},#{y2} #{x2},#{y2}"
  end

  defp walk(adjacency, starts), do: do_walk(adjacency, starts, MapSet.new(starts))

  defp do_walk(_adjacency, [], seen), do: seen

  defp do_walk(adjacency, [id | rest], seen) do
    next = adjacency |> Map.get(id, []) |> Enum.reject(&MapSet.member?(seen, &1))
    do_walk(adjacency, next ++ rest, Enum.reduce(next, seen, &MapSet.put(&2, &1)))
  end
end
