defmodule PortalWeb.AccessMap do
  @moduledoc """
  A read-only map of who can reach what: groups, the resources their policies
  grant, the sites those resources are in, and the gateways or devices that
  carry the traffic.

  The map, its search, its filters and the selected box all live in the
  URL, so other pages can link to a box with `?pin=<kind>:<id>`.
  """
  use PortalWeb, :live_view

  require Logger

  alias Portal.Changes.Change
  alias Portal.Presence
  alias Portal.PubSub
  alias PortalWeb.AccessMap.Components
  alias PortalWeb.AccessMap.Layout
  alias __MODULE__.Database

  @change_entities [:policies, :groups, :resources, :sites, :site_devices]
  @reload_after_ms 1_000

  def mount(_params, _session, socket) do
    account_id = socket.assigns.account.id

    socket =
      socket
      |> assign(page_title: "Access map")
      |> assign(data: nil, graph: nil, drawer: nil, reload_scheduled?: false)
      |> assign(map_query: %{search: "", cols: 4, show_disabled: false, pinned: nil})

    socket =
      if connected?(socket) do
        Enum.each(@change_entities, &(:ok = PubSub.Changes.subscribe(account_id, &1)))
        :ok = Presence.Devices.Account.subscribe(account_id)
        load(socket)
      else
        socket
      end

    {:ok, socket}
  end

  def handle_params(params, _uri, socket) do
    query = %{
      search: params |> Map.get("q", "") |> String.trim(),
      cols: if(params["cols"] == "2", do: 2, else: 4),
      show_disabled: params["disabled"] == "1",
      pinned: blank_to_nil(params["pin"])
    }

    {:noreply, socket |> assign(map_query: query) |> build_graph()}
  end

  def render(assigns) do
    ~H"""
    <div class="relative flex flex-col h-full overflow-hidden">
      <Page.page_header>
        <:icon>
          <Core.icon name="ri-git-merge-line" class="w-16 h-16 text-brand" />
        </:icon>
        <:title>Access map</:title>
        <:description>
          Which groups can reach which resources, through which site and gateway.
          Hover a box to trace its path, click it to see everything connected to it.
        </:description>
      </Page.page_header>

      <Components.toolbar query={@map_query} graph={@graph} />

      <Components.map
        account={@account}
        graph={@graph}
        query={@map_query}
        drawer={@drawer}
      />
    </div>
    """
  end

  def handle_event("search", %{"q" => search}, socket) do
    {:noreply, patch(socket, %{search: String.trim(search)}, replace: true)}
  end

  def handle_event("filter", params, socket) do
    {:noreply,
     patch(socket, %{
       cols: if(params["cols"] == "2", do: 2, else: 4),
       show_disabled: params["disabled"] == "true"
     })}
  end

  def handle_event("remove_filter", %{"name" => "cols"}, socket) do
    {:noreply, patch(socket, %{cols: 4})}
  end

  def handle_event("remove_filter", %{"name" => "disabled"}, socket) do
    {:noreply, patch(socket, %{show_disabled: false})}
  end

  def handle_event("clear_filters", _params, socket) do
    {:noreply, patch(socket, %{cols: 4, show_disabled: false})}
  end

  def handle_event("pin", %{"node" => id}, socket) do
    pinned = if socket.assigns.map_query.pinned == id, do: nil, else: id
    {:noreply, patch(socket, %{pinned: pinned}, replace: true)}
  end

  def handle_event("unpin", _params, socket) do
    {:noreply, patch(socket, %{pinned: nil}, replace: true)}
  end

  def handle_async(:load, {:ok, data}, socket) do
    {:noreply, socket |> assign(data: data) |> build_graph()}
  end

  def handle_async(:load, {:exit, reason}, socket) do
    Logger.error("Could not load the access map", reason: inspect(reason))

    {:noreply,
     put_flash(socket, :error, "Could not load the access map. Reload the page to try again.")}
  end

  # Changes and presence diffs often come in bursts, so they schedule one reload.
  def handle_info(%Change{}, socket), do: {:noreply, schedule_reload(socket)}

  def handle_info(%Phoenix.Socket.Broadcast{topic: "presences:account_devices:" <> _}, socket),
    do: {:noreply, schedule_reload(socket)}

  def handle_info(:reload, socket) do
    {:noreply, socket |> assign(reload_scheduled?: false) |> load()}
  end

  def handle_info(message, socket),
    do: PortalWeb.Live.Helpers.handle_info_fallback(message, socket)

  defp load(socket) do
    subject = socket.assigns.subject
    start_async(socket, :load, fn -> Database.load(subject) end)
  end

  defp schedule_reload(%{assigns: %{reload_scheduled?: true}} = socket), do: socket

  defp schedule_reload(socket) do
    Process.send_after(self(), :reload, @reload_after_ms)
    assign(socket, reload_scheduled?: true)
  end

  defp build_graph(%{assigns: %{data: nil}} = socket), do: socket

  defp build_graph(socket) do
    query = socket.assigns.map_query

    graph =
      Layout.build(socket.assigns.data, socket.assigns.account,
        search: query.search,
        cols: query.cols,
        show_disabled: query.show_disabled
      )

    # A link can name a box that is gone or filtered out; then nothing is selected.
    drawer = Layout.related(graph, query.pinned)
    query = if drawer, do: query, else: %{query | pinned: nil}

    assign(socket, graph: graph, drawer: drawer, map_query: query)
  end

  defp patch(socket, changes, opts \\ []) do
    query = Map.merge(socket.assigns.map_query, changes)
    push_patch(socket, Keyword.put(opts, :to, map_path(socket.assigns.account, query)))
  end

  defp map_path(account, query) do
    params =
      [
        q: query.search != "" && query.search,
        cols: query.cols == 2 && "2",
        disabled: query.show_disabled && "1",
        pin: query.pinned
      ]
      |> Enum.filter(fn {_key, value} -> value end)

    ~p"/#{account}/access/map?#{params}"
  end

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  defmodule Database do
    import Ecto.Query
    alias Portal.Device
    alias Portal.DeviceToken
    alias Portal.Group
    alias Portal.Policy
    alias Portal.Resource
    alias Portal.Safe
    alias Portal.Site
    alias Portal.SiteDevice

    @doc "Everything the map draws, for the subject's account."
    @spec load(Portal.Authentication.Subject.t()) :: map()
    def load(subject) do
      resources = list_resources(subject)

      pool_device_ids =
        Enum.flat_map(resources, fn resource ->
          case resource.device_membership_criteria &&
                 Portal.Resource.DeviceMembershipCriteria.device_ids(
                   resource.device_membership_criteria
                 ) do
            {:ok, ids} -> ids
            _other -> []
          end
        end)

      %{
        policies: list_policies(subject),
        resources: resources,
        sites: list_sites(subject),
        site_devices: list_site_devices(subject),
        single_owner_ids: MapSet.new(list_single_owner_ids(subject)),
        pool_devices: list_devices(pool_device_ids, subject),
        online_ids: MapSet.new(Portal.Presence.Devices.online_ids(subject.account.id))
      }
    end

    defp list_policies(subject) do
      from(p in Policy,
        left_join: g in Group,
        on: g.id == p.group_id and g.account_id == p.account_id,
        select: {p, g.name}
      )
      |> Safe.scoped(subject)
      |> Safe.all()
      |> ok_list()
      |> Enum.map(fn {policy, group_name} ->
        %{
          id: policy.id,
          group_id: policy.group_id,
          group_idp_id: policy.group_idp_id,
          group_name: group_name,
          resource_id: policy.resource_id,
          is_disabled: policy.is_disabled,
          conditional?: conditional?(policy)
        }
      end)
    end

    # True when something on the device can make the policy fail.
    defp conditional?(policy) do
      policy.conditions != [] or not is_nil(policy.postures) or policy.require_attestation == true
    end

    defp list_resources(subject) do
      from(r in Resource,
        order_by: [asc: r.name],
        select: map(r, [:id, :name, :address, :type, :site_id, :device_membership_criteria])
      )
      |> Safe.scoped(subject)
      |> Safe.all()
      |> ok_list()
    end

    defp list_sites(subject) do
      from(s in Site, order_by: [asc: s.name], select: map(s, [:id, :name]))
      |> Safe.scoped(subject)
      |> Safe.all()
      |> ok_list()
    end

    defp list_site_devices(subject) do
      from(sd in SiteDevice,
        join: d in Device,
        on: d.id == sd.device_id and d.account_id == sd.account_id,
        order_by: [asc: d.name],
        select: %{site_id: sd.site_id, device_id: d.id, name: d.name}
      )
      |> Safe.scoped(subject)
      |> Safe.all()
      |> ok_list()
    end

    # Gateways bound to a single-owner token; legacy multi-owner tokens have no device.
    defp list_single_owner_ids(subject) do
      from(t in DeviceToken,
        where: not is_nil(t.device_id),
        distinct: true,
        select: t.device_id
      )
      |> Safe.scoped(subject)
      |> Safe.all()
      |> ok_list()
    end

    defp list_devices([], _subject), do: []

    defp list_devices(ids, subject) do
      from(d in Device,
        where: d.id in ^Enum.uniq(ids),
        order_by: [asc: d.name],
        select: %{device_id: d.id, name: d.name}
      )
      |> Safe.scoped(subject)
      |> Safe.all()
      |> ok_list()
    end

    defp ok_list({:error, _reason}), do: []
    defp ok_list(rows), do: rows
  end
end
