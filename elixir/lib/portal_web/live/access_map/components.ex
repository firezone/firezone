defmodule PortalWeb.AccessMap.Components do
  @moduledoc """
  The access map's toolbar, the map itself, and the drawer for the selected box.
  """
  use PortalWeb, :component_library

  alias PortalWeb.AccessMap.Layout

  @drawer_width 340

  @doc """
  The search box and the Filters menu, laid out like a LiveTable's filter bar:
  each filter that is off its default shows as a chip that removes it.
  """
  attr :query, :map, required: true
  attr :graph, :map, default: nil

  def toolbar(assigns) do
    assigns =
      assign(assigns,
        chips: filter_chips(assigns.query),
        close_menu:
          JS.add_class("hidden", to: "#access-map-filters-menu")
          |> JS.set_attribute({"aria-expanded", "false"}, to: "#access-map-filters-button")
      )

    ~H"""
    <div
      id="access-map-toolbar"
      class="flex flex-wrap items-center gap-3 px-6 py-3 border-b border-border bg-raised"
    >
      <form id="access-map-search" phx-change="search" phx-submit="search" class="w-full max-w-sm">
        <label for="access-map-search-input" class="sr-only">Search the map</label>
        <div class="relative">
          <Core.icon
            name="ri-search-line"
            class="absolute left-2.5 top-1/2 -translate-y-1/2 w-4 h-4 text-subtle pointer-events-none"
          />
          <input
            id="access-map-search-input"
            type="search"
            name="q"
            value={@query.search}
            placeholder="Search groups, resources, sites, gateways"
            phx-debounce="300"
            autocomplete="off"
            class="w-full h-8 pl-8 pr-3 text-sm rounded border border-border-strong bg-surface text-heading placeholder:text-subtle focus:border-border-focus focus:ring-0"
          />
        </div>
      </form>

      <div
        id="access-map-filters-wrapper"
        class="relative shrink-0"
        phx-hook="FiltersMenu"
        phx-click-away={@close_menu}
        data-close={@close_menu}
        data-menu="access-map-filters-menu"
        data-button="access-map-filters-button"
      >
        <button
          type="button"
          id="access-map-filters-button"
          aria-expanded="false"
          aria-controls="access-map-filters-menu"
          phx-click={
            JS.toggle_class("hidden", to: "#access-map-filters-menu")
            |> JS.toggle_attribute({"aria-expanded", "true", "false"})
          }
          class={[
            "inline-flex items-center gap-1.5 px-3 h-8 rounded border text-xs font-medium cursor-pointer transition-colors",
            if(@chips != [],
              do: "border-brand/40 bg-brand-muted text-heading",
              else: "border-input-border bg-input text-body hover:text-heading"
            )
          ]}
        >
          <Core.icon name="ri-filter-3-line" class="w-3.5 h-3.5" /> Filters
          <span :if={@chips != []} class="tabular-nums">· {length(@chips)}</span>
        </button>

        <form
          id="access-map-filters-menu"
          phx-change="filter"
          aria-label="Filters"
          class={
            [
              "hidden absolute left-0 top-full mt-1 z-40",
              # 6rem leaves room for the collapsed sidebar and the bar's padding on phones.
              "w-[min(26rem,calc(100vw-6rem))]",
              "rounded border border-border bg-elevated shadow-lg"
            ]
          }
        >
          <div id="access-map-filters-menu-cols" class="px-4 py-3 border-b border-border">
            <input type="hidden" name="cols" value="4" />
            <Core.toggle
              id="access-map-hide-sites"
              name="cols"
              value="2"
              checked={@query.cols == 2}
              size="sm"
              label="Hide sites and gateways"
              label_class="text-xs font-medium text-heading select-none"
            />
          </div>

          <div id="access-map-filters-menu-disabled" class="px-4 py-3">
            <input type="hidden" name="disabled" value="false" />
            <Core.toggle
              id="access-map-show-disabled"
              name="disabled"
              value="true"
              checked={@query.show_disabled}
              size="sm"
              label="Show disabled policies"
              label_class="text-xs font-medium text-heading select-none"
            />
          </div>
        </form>
      </div>

      <span
        :for={{name, title, value} <- @chips}
        id={"access-map-filter-chip-#{name}"}
        title={if value, do: "#{title}: #{value}", else: title}
        class="inline-flex items-center h-8 max-w-full rounded border border-border-strong bg-surface text-xs overflow-hidden shrink-0"
      >
        <span :if={value} class="pl-2.5 text-subtle whitespace-nowrap">{title}:&nbsp;</span>
        <span :if={value} class="pr-1.5 font-medium text-heading whitespace-nowrap">{value}</span>
        <span :if={is_nil(value)} class="pl-2.5 pr-2 font-medium text-heading whitespace-nowrap">
          {title}
        </span>
        <button
          type="button"
          phx-click={
            JS.push("remove_filter", value: %{name: name})
            |> JS.focus(to: "#access-map-filters-button")
          }
          aria-label={"Remove #{title} filter"}
          class="flex items-center justify-center self-stretch w-7 border-l border-border text-subtle hover:text-heading hover:bg-raised cursor-pointer transition-colors"
        >
          <Core.icon name="ri-close-line" class="w-3.5 h-3.5" />
        </button>
      </span>

      <button
        :if={@chips != []}
        id="access-map-clear-filters"
        type="button"
        phx-click="clear_filters"
        class="inline-flex items-center px-2.5 h-8 rounded text-xs font-medium text-body hover:text-heading hover:bg-surface cursor-pointer transition-colors shrink-0"
        title="Clear all filters"
      >
        Clear all
      </button>

      <p :if={@graph && @graph.notes != []} id="access-map-notes" class="text-xs text-subtle">
        <Core.icon name="ri-information-line" class="w-3.5 h-3.5 align-text-bottom" />
        {Enum.join(@graph.notes, " ")} Search to narrow the map.
      </p>
    </div>
    """
  end

  @doc "The map, with its zoom controls, legend and drawer."
  attr :account, :any, required: true
  attr :graph, :map, default: nil
  attr :query, :map, required: true
  attr :drawer, :map, default: nil

  def map(assigns) do
    assigns = assign(assigns, :drawer_width, @drawer_width)

    ~H"""
    <div
      :if={is_nil(@graph)}
      id="access-map-loading"
      class="flex-1 flex items-center justify-center gap-2 text-sm text-subtle"
    >
      <Core.icon name="ri-loader-4-line" class="w-4 h-4 animate-spin" /> Loading the map
    </div>

    <div
      :if={@graph && @graph.nodes == [] && @query.search == ""}
      id="access-map-empty"
      class="flex-1 flex flex-col items-center justify-center gap-3 text-center"
    >
      <Core.icon name="ri-git-merge-line" class="w-8 h-8 text-disabled" />
      <p class="max-w-md text-sm text-subtle">
        Nothing to show yet. Add a resource, then a policy that lets a group reach it.
      </p>
    </div>

    <%!-- A search that matches nothing covers the map instead of removing it, so the
         hook keeps its zoom for when the search changes again. --%>
    <div
      :if={@graph && (@graph.nodes != [] || @query.search != "")}
      id="access-map-wrap"
      class="access-map-wrap relative flex-1 min-h-0 overflow-hidden"
      data-drawer-open={to_string(not is_nil(@drawer))}
    >
      <div
        id="access-map-viewport"
        tabindex="0"
        aria-label="Access map. Drag or scroll to move. Hold Ctrl or Command and scroll to zoom. Plus and minus zoom, 0 fits, arrow keys move."
        class="dot-grid-map absolute inset-0 bg-page outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-border-focus"
      >
        <.zoom_controls />

        <svg
          id="access-map"
          phx-hook="AccessMap"
          data-pinned={@query.pinned}
          data-empty={to_string(@graph.nodes == [])}
          data-width={@graph.width}
          data-height={@graph.height}
          data-drawer-width={@drawer_width}
          viewBox={"0 0 #{@graph.width} #{@graph.height}"}
          preserveAspectRatio="xMinYMin meet"
          class="access-map absolute inset-0 block w-full h-full select-none touch-none cursor-grab active:cursor-grabbing"
          role="group"
          aria-label="Access map"
        >
          <text
            :for={{title, x} <- @graph.headings}
            x={x}
            y="14"
            class="fill-subtle text-[10.5px] font-semibold tracking-widest"
          >
            {title}
          </text>
          <path
            :for={edge <- @graph.edges}
            data-from={edge.from}
            data-to={edge.to}
            d={edge.d}
            fill="none"
            stroke-width={if edge.conditional, do: "1.75", else: "1.25"}
            stroke-linecap={edge.conditional && "round"}
            stroke-dasharray={edge_dash(edge)}
            class={[
              "access-map-edge",
              if(edge.disabled, do: "stroke-danger", else: "stroke-border-emphasis")
            ]}
          />
          <.graph_node :for={node <- @graph.nodes} node={node} pinned={@query.pinned == node.id} />
        </svg>

        <.legend show_disabled={@query.show_disabled} />
      </div>

      <div
        :if={@graph.nodes == []}
        id="access-map-empty"
        class="absolute inset-0 z-20 flex flex-col items-center justify-center gap-3 text-center bg-page"
      >
        <Core.icon name="ri-git-merge-line" class="w-8 h-8 text-disabled" />
        <p class="text-sm text-subtle">Nothing matches "{@query.search}".</p>
      </div>

      <.drawer account={@account} drawer={@drawer} width={@drawer_width} />
    </div>
    """
  end

  # {name, title, value}; a nil value shows the title alone, as for a boolean.
  defp filter_chips(query) do
    cols = if query.cols == 2, do: [{"cols", "Hide sites and gateways", nil}], else: []
    disabled = if query.show_disabled, do: [{"disabled", "Show disabled policies", nil}], else: []
    cols ++ disabled
  end

  defp edge_dash(%{conditional: true}), do: "1 3.5"
  defp edge_dash(%{dashed: true}), do: "4 3"
  defp edge_dash(_edge), do: nil

  attr :node, :map, required: true
  attr :pinned, :boolean, required: true

  defp graph_node(assigns) do
    assigns = assign(assigns, :h, Layout.node_height())

    ~H"""
    <g
      id={"access-map-node-#{@node.id}"}
      data-node={@node.id}
      phx-click="pin"
      phx-value-node={@node.id}
      role="button"
      tabindex="0"
      aria-label={"#{kind_label(@node.kind)}: #{@node.title}"}
      aria-pressed={to_string(@pinned)}
      class="access-map-node cursor-pointer"
    >
      <title>{kind_label(@node.kind)}: {@node.title}</title>
      <rect
        x={@node.x + 0.5}
        y={@node.y + 0.5}
        width={@node.w}
        height={@h}
        rx="6"
        stroke-width={if @pinned, do: "2", else: "1"}
        stroke-dasharray={@node.dashed && "4 3"}
        class={[
          "access-map-box",
          if(@pinned, do: "fill-brand-muted stroke-brand", else: "fill-surface stroke-border-strong")
        ]}
      />
      <rect
        :if={@pinned}
        x={@node.x + 0.5}
        y={@node.y + 8}
        width="3"
        height={@h - 15}
        rx="1.5"
        class="fill-brand"
      />
      <%= if @node.kind == :device do %>
        <circle
          cx={@node.x + 16}
          cy={@node.y + div(@h, 2)}
          r="4"
          class={if @node.online, do: "fill-success", else: "fill-disabled"}
        />
        <text x={@node.x + 28} y={@node.y + 24.5} class="fill-heading text-[12.5px] font-medium">
          {@node.label}
        </text>
        <text
          x={@node.x + @node.w - 10}
          y={@node.y + 24.5}
          text-anchor="end"
          class="fill-subtle text-[10.5px]"
        >
          {if @node.online, do: "online", else: "offline"}
        </text>
      <% else %>
        <text
          x={@node.x + 14}
          y={@node.y + if(@node.sub, do: 17, else: 24.5)}
          class={[
            "text-[12.5px] font-medium",
            if(@node.kind == :orphan, do: "fill-warning", else: "fill-heading")
          ]}
        >
          {@node.label}
        </text>
        <text :if={@node.sub} x={@node.x + 14} y={@node.y + 31} class="fill-subtle text-[10.5px]">
          {@node.sub}
        </text>
      <% end %>
    </g>
    """
  end

  defp zoom_controls(assigns) do
    ~H"""
    <div
      id="access-map-zoom"
      class="access-map-zoom absolute top-3 right-3 z-10 flex items-stretch rounded-md border border-border-strong bg-surface overflow-hidden shadow-sm transition-[right] duration-200"
    >
      <button
        type="button"
        data-map-zoom="in"
        title="Zoom in (+)"
        aria-label="Zoom in"
        class="w-8 h-8 flex items-center justify-center text-body hover:bg-raised hover:text-heading"
      >
        <Core.icon name="ri-zoom-in-line" class="w-4 h-4" />
      </button>
      <button
        type="button"
        data-map-zoom="out"
        title="Zoom out (-)"
        aria-label="Zoom out"
        class="w-8 h-8 flex items-center justify-center text-body hover:bg-raised hover:text-heading border-l border-border-strong"
      >
        <Core.icon name="ri-zoom-out-line" class="w-4 h-4" />
      </button>
      <span
        data-map-scale
        class="min-w-13 px-2 flex items-center justify-center border-l border-border-strong text-xs text-subtle tabular-nums"
      >
        100%
      </span>
      <button
        type="button"
        data-map-zoom="fit"
        title="Fit the whole map (0)"
        aria-label="Fit the whole map"
        class="w-8 h-8 flex items-center justify-center text-body hover:bg-raised hover:text-heading border-l border-border-strong"
      >
        <Core.icon name="ri-fullscreen-exit-line" class="w-4 h-4" />
      </button>
    </div>
    """
  end

  attr :show_disabled, :boolean, required: true

  defp legend(assigns) do
    ~H"""
    <div
      id="access-map-legend"
      class="absolute left-3 bottom-3 z-10 flex flex-wrap items-center gap-x-4 gap-y-1 rounded-md border border-border bg-surface px-3 py-1.5 text-xs text-subtle"
    >
      <span class="inline-flex items-center gap-1.5">
        <span class="w-2 h-2 rounded-full bg-success"></span> Online
      </span>
      <span class="inline-flex items-center gap-1.5">
        <span class="w-2 h-2 rounded-full bg-disabled"></span> Offline
      </span>
      <span class="inline-flex items-center gap-1.5">
        <span class="w-5 border-t border-dotted border-subtle"></span> Policy with conditions
      </span>
      <span class="inline-flex items-center gap-1.5">
        <span class="w-5 border-t border-dashed border-subtle"></span> Device pool or deleted group
      </span>
      <span
        :if={@show_disabled}
        id="access-map-legend-disabled"
        class="inline-flex items-center gap-1.5"
      >
        <span class="w-5 border-t border-danger"></span> Disabled policy
      </span>
    </div>
    """
  end

  attr :account, :any, required: true
  attr :drawer, :map, default: nil
  attr :width, :integer, required: true

  defp drawer(assigns) do
    ~H"""
    <aside
      id="access-map-drawer"
      role="complementary"
      aria-label="Selected box"
      aria-hidden={to_string(is_nil(@drawer))}
      phx-window-keydown={@drawer && "unpin"}
      phx-key="Escape"
      class={[
        "absolute inset-y-0 right-0 z-20 w-[340px] flex flex-col border-l border-border-strong bg-elevated",
        "transition-transform duration-200 ease-out",
        if(@drawer, do: "translate-x-0 shadow-lg", else: "translate-x-full invisible")
      ]}
    >
      <%= if @drawer do %>
        <div class="flex items-start gap-3 px-4 py-4 border-b border-border">
          <div class="min-w-0">
            <p class="text-[10px] font-semibold tracking-widest uppercase text-subtle">
              {kind_label(@drawer.node.kind)}
            </p>
            <h2
              id="access-map-drawer-title"
              class="mt-0.5 text-sm font-semibold text-heading break-words"
            >
              {@drawer.node.title}
            </h2>
          </div>
          <button
            type="button"
            phx-click="unpin"
            aria-label="Close"
            class="ml-auto w-7 h-7 shrink-0 flex items-center justify-center rounded text-subtle hover:bg-raised hover:text-heading"
          >
            <Core.icon name="ri-close-line" class="w-4 h-4" />
          </button>
        </div>

        <div class="flex-1 overflow-y-auto px-4 pb-4">
          <p
            :if={@drawer.node.kind == :orphan}
            id="access-map-orphan-note"
            class="mt-4 rounded border border-warning bg-warning-light px-3 py-2 text-xs text-warning"
          >
            The group these policies grant was deleted<span :if={@drawer.node.sub}>
              from the directory (ID <span class="font-mono">{@drawer.node.sub}</span>)</span>.
            The policies grant nothing until a group with that ID syncs again.
          </p>

          <dl
            :if={@drawer.node.kind == :resource and @drawer.node.sub}
            class="mt-4 grid grid-cols-[5rem_1fr] gap-y-1 text-xs"
          >
            <dt class="text-subtle">Address</dt>
            <dd class="font-mono text-heading break-all">{@drawer.node.sub}</dd>
          </dl>

          <.drawer_section
            :if={@drawer.node.kind not in [:group, :orphan]}
            id="access-map-drawer-groups"
            title="Groups"
            rows={@drawer.groups}
          />
          <.drawer_section
            :if={@drawer.node.kind != :resource}
            id="access-map-drawer-resources"
            title="Resources"
            rows={@drawer.resources}
          />
          <.drawer_section
            :if={@drawer.node.kind != :site}
            id="access-map-drawer-sites"
            title="Sites"
            rows={@drawer.sites}
          />
          <.drawer_section
            :if={@drawer.node.kind not in [:device, :devices, :more_devices]}
            id="access-map-drawer-devices"
            title="Gateways and devices"
            rows={@drawer.devices}
          />
        </div>

        <div :if={@drawer.node.href} class="flex gap-2 px-4 py-3 border-t border-border">
          <Form.button
            id="access-map-drawer-open"
            style="primary"
            size="sm"
            icon="ri-arrow-right-up-line"
            navigate={@drawer.node.href}
            class="flex-1 justify-center"
          >
            {open_label(@drawer.node.kind)}
          </Form.button>
        </div>
      <% end %>
    </aside>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :rows, :list, required: true

  defp drawer_section(assigns) do
    ~H"""
    <section :if={@rows != []} id={@id}>
      <h3 class="flex items-center gap-1.5 mt-4 mb-1 text-[10px] font-semibold tracking-widest uppercase text-subtle">
        {@title}
        <span class="rounded-full bg-raised px-1.5 font-medium tracking-normal">{length(@rows)}</span>
      </h3>
      <ul class="divide-y divide-border">
        <li :for={row <- @rows} class="flex items-center gap-2 py-2 min-w-0 text-sm">
          <span
            :if={row.kind == :device}
            class={[
              "w-2 h-2 shrink-0 rounded-full",
              if(row.online, do: "bg-success", else: "bg-disabled")
            ]}
          ></span>
          <Core.icon
            :if={row.kind != :device}
            name={kind_icon(row.kind)}
            class="w-4 h-4 shrink-0 text-subtle"
          />
          <div class="min-w-0 flex-1">
            <.link
              :if={row.href}
              navigate={row.href}
              class="block truncate font-medium text-heading hover:underline"
            >
              {row.title}
            </.link>
            <span :if={is_nil(row.href)} class="block truncate font-medium text-heading">{row.title}</span>
            <span :if={row.sub && row.kind != :device} class="block truncate text-xs text-subtle">
              {row.sub}
            </span>
          </div>
          <span :if={row.kind == :device} class="text-xs text-subtle">
            {if row.online, do: "Online", else: "Offline"}
          </span>
          <Core.badge :if={Map.get(row, :conditional)} type="warning">Conditions</Core.badge>
        </li>
      </ul>
    </section>
    """
  end

  defp kind_label(:group), do: "Group"
  defp kind_label(:orphan), do: "Deleted group"
  defp kind_label(:resource), do: "Resource"
  defp kind_label(:site), do: "Site"
  defp kind_label(:device), do: "Gateway or device"
  defp kind_label(:devices), do: "Devices"
  defp kind_label(:more_devices), do: "Gateways"

  defp kind_icon(:group), do: "ri-team-line"
  defp kind_icon(:orphan), do: "ri-error-warning-line"
  defp kind_icon(:resource), do: "ri-server-line"
  defp kind_icon(:site), do: "ri-map-pin-line"
  defp kind_icon(_kind), do: "ri-computer-line"

  defp open_label(:group), do: "Open group"
  defp open_label(:orphan), do: "View policies"
  defp open_label(:resource), do: "Open resource"
  defp open_label(:site), do: "Open site"
  defp open_label(:more_devices), do: "Open site"
  defp open_label(_kind), do: "Open device"
end
