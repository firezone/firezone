defmodule PortalWeb.Resources.Components do
  use PortalWeb, :component_library
  alias PortalWeb.Policies.PostureComponents

  alias PortalWeb.Policies.Components, as: PolicyComponents

  alias PortalWeb.Devices.Components, as: DeviceComponents

  alias __MODULE__.Database
  alias PortalWeb.Format

  @resource_types %{
    internet: %{index: 1, label: nil},
    dns: %{index: 2, label: "DNS"},
    ip: %{index: 3, label: "IP"},
    cidr: %{index: 4, label: "CIDR"},
    device_pool: %{index: 5, label: "Device Pools"}
  }

  def fetch_resource_option(id, subject) do
    resource = Database.get_resource!(id, subject)
    {:ok, resource_option(resource)}
  end

  def list_resource_options(search_query_or_nil, subject) do
    filter =
      if search_query_or_nil != "" and search_query_or_nil != nil,
        do: [name_or_address: search_query_or_nil],
        else: []

    {:ok, resources, metadata} =
      Database.list_resources(subject,
        preload: [site: Database.account_sites(subject)],
        limit: 25,
        filter: filter
      )

    {:ok, grouped_resource_options(resources), metadata}
  end

  defp grouped_resource_options(resources) do
    resources
    |> Enum.group_by(& &1.type)
    |> Enum.sort_by(fn {type, _} ->
      Map.fetch!(@resource_types, type) |> Map.fetch!(:index)
    end)
    |> Enum.map(fn {type, resources} ->
      options =
        resources
        |> Enum.sort_by(fn resource -> resource.name end)
        |> Enum.map(&resource_option(&1))

      label = Map.fetch!(@resource_types, type) |> Map.fetch!(:label)

      {label, options}
    end)
  end

  defp resource_option(resource) do
    {resource.id, resource.name, resource}
  end

  def nil_site_label(%{type: :device_pool}), do: "No Site Needed"
  def nil_site_label(_resource), do: "No Site Associated"

  def map_filters_form_attrs(attrs) do
    Map.update(attrs, "filters", [], fn filters ->
      filters =
        for {id, filter_attrs} <- filters,
            filter_attrs["enabled"] == "true",
            into: %{} do
          {id,
           %{
             "protocol" => filter_attrs["protocol"],
             "ports" => ports_to_list(filter_attrs["ports"])
           }}
        end

      filters
    end)
  end

  defp ports_to_list(nil), do: []

  defp ports_to_list(ports) do
    ports
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
  end

  attr :form, :any, required: true
  attr :resource, :any, default: nil

  def resource_type_picker(assigns) do
    ~H"""
    <div :if={is_nil(@resource) || @resource.type != :internet}>
      <span class="block text-xs font-medium text-body mb-1.5">
        Type <span class="text-error">*</span>
      </span>
      <ul class="grid w-full gap-3 grid-cols-4">
        <li>
          <Form.input
            id="resource-form-type--dns"
            type="radio_button_group"
            field={@form[:type]}
            value="dns"
            checked={to_string(@form[:type].value) == "dns"}
            required
          />
          <label
            for="resource-form-type--dns"
            class="inline-flex items-center justify-between w-full p-3 text-body bg-surface border border-border rounded cursor-pointer peer-checked:border-brand peer-checked:text-brand hover:text-heading hover:bg-raised transition-colors"
          >
            <div class="block">
              <div class="w-full font-semibold mb-1 text-xs">
                <Core.icon name="ri-global-line" class="w-4 h-4 mr-1" /> DNS
              </div>
              <div class="w-full text-[10px]">
                By DNS address
              </div>
            </div>
          </label>
        </li>
        <li>
          <Form.input
            id="resource-form-type--ip"
            type="radio_button_group"
            field={@form[:type]}
            value="ip"
            checked={to_string(@form[:type].value) == "ip"}
            required
          />
          <label
            for="resource-form-type--ip"
            class="inline-flex items-center justify-between w-full p-3 text-body bg-surface border border-border rounded cursor-pointer peer-checked:border-brand peer-checked:text-brand hover:text-heading hover:bg-raised transition-colors"
          >
            <div class="block">
              <div class="w-full font-semibold mb-1 text-xs">
                <Core.icon name="ri-server-line" class="w-4 h-4 mr-1" /> IP
              </div>
              <div class="w-full text-[10px]">
                By IP address
              </div>
            </div>
          </label>
        </li>
        <li>
          <Form.input
            id="resource-form-type--cidr"
            type="radio_button_group"
            field={@form[:type]}
            value="cidr"
            checked={to_string(@form[:type].value) == "cidr"}
            required
          />
          <label
            for="resource-form-type--cidr"
            class="inline-flex items-center justify-between w-full p-3 text-body bg-surface border border-border rounded cursor-pointer peer-checked:border-brand peer-checked:text-brand hover:text-heading hover:bg-raised transition-colors"
          >
            <div class="block">
              <div class="w-full font-semibold mb-1 text-xs">
                <Core.icon name="ri-server-line" class="w-4 h-4 mr-1" /> CIDR
              </div>
              <div class="w-full text-[10px]">
                By CIDR range
              </div>
            </div>
          </label>
        </li>
        <li>
          <Form.input
            id="resource-form-type--device-pool"
            type="radio_button_group"
            field={@form[:type]}
            value="device_pool"
            checked={to_string(@form[:type].value) == "device_pool"}
            required
          />
          <label
            for="resource-form-type--device-pool"
            class="inline-flex items-center justify-between w-full p-3 text-body bg-surface border border-border rounded cursor-pointer peer-checked:border-brand peer-checked:text-brand hover:text-heading hover:bg-raised transition-colors"
          >
            <div class="block">
              <div class="w-full font-semibold mb-1 text-xs flex items-center">
                <Core.icon name="ri-computer-line" class="w-4 h-4 mr-1" /> Device Pool
              </div>
              <div class="w-full text-[10px]">
                Access other devices directly
              </div>
            </div>
          </label>
        </li>
      </ul>
    </div>
    """
  end

  attr :form, :any, required: true
  attr :subject, :any, required: true
  attr :selected_devices, :list, default: []
  attr :pool_counts, :map, default: %{}

  def resource_pool_members_section(assigns) do
    assigns =
      assign(assigns,
        members: pool_members(assigns.form),
        group_id: pool_group_id(assigns.form),
        members_changed?: pool_members_changed?(assigns.form, assigns.selected_devices)
      )

    ~H"""
    <div class="space-y-3">
      <div class="flex items-center gap-2 rounded border border-border bg-raised px-3 py-2 text-[11px] text-subtle">
        <Core.icon name="ri-information-line" class="h-4 w-4 shrink-0 text-brand" />
        <span>
          Requires a recent Firezone client.
          <Navigation.website_link path="/kb/concepts/resources" fragment="device-pools">
            See supported versions
          </Navigation.website_link>
        </span>
      </div>
      <div>
        <span class="block text-xs font-medium text-body mb-1.5">
          Pool membership criteria <span class="text-error">*</span>
        </span>
        <p class="mb-2 text-xs text-subtle">
          Select which devices this pool should match.
        </p>
        <ul class="grid w-full gap-3 grid-cols-4">
          <.pool_members_choice
            :for={{value, icon, title, hint} <- pool_members_choices()}
            form={@form}
            value={value}
            checked={@members == value}
            icon={icon}
            title={title}
            count={pool_choice_count(value, @members == value, @pool_counts, @selected_devices)}
          >
            {hint}
          </.pool_members_choice>
        </ul>
      </div>
      <.live_component
        :if={@members == :actor_group}
        module={PortalWeb.Components.Form.SelectWithGroups}
        id="resource-form-group-id"
        label="Group"
        placeholder="Select Group"
        field={@form[:group_id]}
        fetch_option_callback={
          &PortalWeb.Policies.Components.Database.fetch_group_option(&1, @subject)
        }
        list_options_callback={
          &PortalWeb.Policies.Components.Database.list_group_options(&1, @subject)
        }
        value={@group_id}
        required
      >
        <:options_group :let={options_group}>{options_group}</:options_group>
        <:option :let={row}>{row.group.name}</:option>
      </.live_component>
      <p :if={@members_changed?} class="text-xs text-warning">
        Changing how this pool picks its devices expires every active connection through it;
        devices may experience a few seconds of interrupted connectivity.
      </p>
    </div>
    """
  end

  # The listed count comes off the picker so it follows every add and remove; the others are
  # counted with the rule the portal authorizes by. A rule that needs a pick of its own shows
  # a dash until it has one.
  defp pool_choice_count(:listed, true, _counts, selected_devices),
    do: to_string(length(selected_devices))

  defp pool_choice_count(:listed, false, _counts, _selected_devices), do: "-"

  defp pool_choice_count(:actor_group, true, counts, _selected_devices) do
    case Map.get(counts, :actor_group) do
      nil -> "-"
      count -> to_string(count)
    end
  end

  defp pool_choice_count(:actor_group, false, _counts, _selected_devices), do: "-"

  defp pool_choice_count(value, _picked?, counts, _selected_devices) do
    case Map.get(counts, value) do
      nil -> nil
      count -> to_string(count)
    end
  end

  attr :form, :any, required: true
  attr :value, :atom, required: true
  attr :checked, :boolean, required: true
  attr :icon, :string, required: true
  attr :title, :string, required: true
  attr :count, :string, default: nil
  slot :inner_block, required: true

  defp pool_members_choice(assigns) do
    assigns =
      assign(assigns,
        id: "resource-form-members--#{String.replace(to_string(assigns.value), "_", "-")}"
      )

    ~H"""
    <li>
      <Form.input
        id={@id}
        type="radio_button_group"
        field={@form[:members]}
        value={to_string(@value)}
        checked={@checked}
        required
      />
      <label
        for={@id}
        class="relative inline-flex items-center justify-between w-full p-3 text-body bg-surface border border-border rounded cursor-pointer peer-checked:border-brand peer-checked:text-brand hover:text-heading hover:bg-raised transition-colors"
      >
        <span
          :if={@count}
          data-pool-count-for={@value}
          class={[
            "absolute top-2 right-2 tabular-nums px-1.5 py-0.5 rounded text-[10px] font-semibold",
            if(@checked, do: "bg-brand-wash text-heading", else: "bg-raised text-subtle")
          ]}
        >
          {@count}
        </span>
        <div class="block">
          <div class="w-full font-semibold mb-1 pr-8 text-xs flex items-center">
            <Core.icon name={@icon} class="w-4 h-4 mr-1" /> {@title}
          </div>
          <div class="w-full text-[10px]">
            {render_slot(@inner_block)}
          </div>
        </div>
      </label>
    </li>
    """
  end

  defp pool_members_choices do
    [
      {:own_devices, "ri-user-line", "My devices", "Each actor's own devices"},
      {:all_devices, "ri-device-line", "All devices", "Every device in the account"},
      {:actor_group, "ri-group-line", "A group's devices", "Devices of a group's members"},
      {:listed, "ri-list-check", "Static list", "Explicitly choose the devices in this pool"}
    ]
  end

  @members_kinds %{
    "listed" => :listed,
    "all_devices" => :all_devices,
    "own_devices" => :own_devices,
    "actor_group" => :actor_group
  }

  @doc "Which kind of members a pool form describes, from the members choice or the resource."
  @spec pool_members(Phoenix.HTML.Form.t()) :: Portal.Resource.DeviceMembershipCriteria.kind()
  def pool_members(form) do
    case Map.fetch(@members_kinds, to_string(form[:members].value)) do
      {:ok, kind} -> kind
      :error -> pool_kind(form.data)
    end
  end

  @doc "The group a pool form picks, from the form or the resource."
  @spec pool_group_id(Phoenix.HTML.Form.t()) :: Ecto.UUID.t() | nil
  def pool_group_id(form) do
    case form[:group_id].value do
      value when is_binary(value) and value != "" -> value
      _other -> stored_group_id(form.data)
    end
  end

  defp stored_group_id(%{type: :device_pool, device_membership_criteria: criteria}) do
    case Portal.Resource.DeviceMembershipCriteria.group_id(criteria) do
      {:ok, group_id} -> group_id
      :error -> nil
    end
  end

  defp stored_group_id(_resource), do: nil

  # Warn only on an existing pool, and only for a change that expires the whole pool.
  # Editing the devices a pool names drops the connections to the devices removed and
  # leaves the rest alone, so it needs no warning.
  defp pool_members_changed?(form, _selected_devices) do
    case form.data do
      %{id: id, type: :device_pool, device_membership_criteria: criteria} when not is_nil(id) ->
        pool_members(form) != Portal.Resource.DeviceMembershipCriteria.kind(criteria) or
          pool_group_id(form) != stored_group_id(form.data)

      _resource ->
        false
    end
  end

  @doc "Whether a device pool lists its devices instead of picking them by a rule."
  @spec lists_devices?(map()) :: boolean()
  def lists_devices?(%{type: :device_pool} = resource), do: pool_kind(resource) == :listed
  def lists_devices?(_resource), do: false

  defp pool_kind(%{
         type: :device_pool,
         device_membership_criteria: %Portal.Resource.DeviceMembershipCriteria{} = criteria
       }),
       do: Portal.Resource.DeviceMembershipCriteria.kind(criteria)

  defp pool_kind(_resource), do: :listed

  attr :form, :any, required: true
  attr :resource, :any, default: nil

  def resource_core_fields(assigns) do
    ~H"""
    <div>
      <label
        for={@form[:name].id}
        class="block text-xs font-medium text-body mb-1.5"
      >
        Name <span class="text-error">*</span>
      </label>
      <Form.input
        field={@form[:name]}
        type="text"
        placeholder="Name this resource"
        phx-debounce="300"
        required
      />
    </div>

    <div :if={
      (is_nil(@resource) || @resource.type != :internet) &&
        to_string(@form[:type].value) != "device_pool"
    }>
      <label
        for={@form[:address].id}
        class="block text-xs font-medium text-body mb-1.5"
      >
        Address <span class="text-error">*</span>
      </label>
      <Form.input
        field={@form[:address]}
        autocomplete="off"
        placeholder={
          cond do
            to_string(@form[:type].value) == "dns" -> "gitlab.company.com"
            to_string(@form[:type].value) == "cidr" -> "10.0.0.0/24"
            to_string(@form[:type].value) == "ip" -> "10.3.2.1"
            true -> "First select a type above"
          end
        }
        disabled={is_nil(@form[:type].value)}
        phx-debounce="300"
        required
        class="font-mono"
      />
    </div>

    <div :if={
      (is_nil(@resource) || @resource.type != :internet) &&
        to_string(@form[:type].value) != "device_pool"
    }>
      <label
        for={@form[:address_description].id}
        class="block text-xs font-medium text-body mb-1.5"
      >
        Address Description <span class="text-subtle font-normal">(optional)</span>
      </label>
      <Form.input
        field={@form[:address_description]}
        type="text"
        placeholder="Enter a description or URL"
        phx-debounce="300"
      />
      <p class="mt-1 text-xs text-subtle">
        Optional description or URL shown in Clients.
      </p>
    </div>
    """
  end

  attr :selected_devices, :list, required: true
  attr :device_search_results, :any, default: nil
  attr :device_search, :string, default: ""
  attr :device_search_online_only, :boolean, default: false
  attr :device_search_recently_seen, :boolean, default: false
  attr :device_search_loading, :boolean, default: false

  def resource_device_pool_section(assigns) do
    ~H"""
    <div>
      <span class="block text-xs font-medium text-body mb-1.5">
        Devices
      </span>
      <p class="mb-2 text-xs text-subtle">
        Adding or removing a device only affects that device's connections.
      </p>
      <.device_picker
        selected_devices={@selected_devices}
        device_search={@device_search}
        device_search_results={@device_search_results}
        device_search_online_only={@device_search_online_only}
        device_search_recently_seen={@device_search_recently_seen}
        device_search_loading={@device_search_loading}
      />
    </div>
    """
  end

  attr :form, :any, required: true

  def resource_dns_ip_stack_section(assigns) do
    ~H"""
    <div>
      <%!-- Hidden radio inputs for form submission --%>
      <Form.input
        id="resource-form-ip-stack--dual"
        type="radio_button_group"
        field={@form[:ip_stack]}
        value="dual"
        checked={"#{@form[:ip_stack].value}" == "" or "#{@form[:ip_stack].value}" == "dual"}
      />
      <Form.input
        id="resource-form-ip-stack--ipv4"
        type="radio_button_group"
        field={@form[:ip_stack]}
        value="ipv4_only"
        checked={"#{@form[:ip_stack].value}" == "ipv4_only"}
      />
      <Form.input
        id="resource-form-ip-stack--ipv6"
        type="radio_button_group"
        field={@form[:ip_stack]}
        value="ipv6_only"
        checked={"#{@form[:ip_stack].value}" == "ipv6_only"}
      />
      <span class="block text-xs font-medium text-body mb-1.5">
        IP Stack
      </span>
      <div class="inline-flex rounded border border-border overflow-hidden">
        <label
          for="resource-form-ip-stack--dual"
          class={[
            "px-4 py-1.5 text-xs transition-colors border-l border-border first:border-l-0 cursor-pointer",
            if(
              "#{@form[:ip_stack].value}" == "" or "#{@form[:ip_stack].value}" == "dual",
              do: "bg-brand text-white",
              else: "bg-surface text-body hover:text-heading"
            )
          ]}
        >
          Both
        </label>
        <label
          for="resource-form-ip-stack--ipv4"
          class={[
            "px-4 py-1.5 text-xs transition-colors border-l border-border first:border-l-0 cursor-pointer",
            if(
              "#{@form[:ip_stack].value}" == "ipv4_only",
              do: "bg-brand text-white",
              else: "bg-surface text-body hover:text-heading"
            )
          ]}
        >
          IPv4
        </label>
        <label
          for="resource-form-ip-stack--ipv6"
          class={[
            "px-4 py-1.5 text-xs transition-colors border-l border-border first:border-l-0 cursor-pointer",
            if(
              "#{@form[:ip_stack].value}" == "ipv6_only",
              do: "bg-brand text-white",
              else: "bg-surface text-body hover:text-heading"
            )
          ]}
        >
          IPv6
        </label>
      </div>
      <p class="mt-1.5 text-xs text-body leading-snug">
        {case "#{@form[:ip_stack].value}" do
          "ipv4_only" ->
            "Resolves only A records. Clients connect over IPv4."

          "ipv6_only" ->
            "Resolves only AAAA records. Clients connect over IPv6."

          _ ->
            "Resolves A and AAAA records. Clients connect over IPv4 or IPv6, whichever is available. We recommend setting this to IPv4-only if you experience connectivity issues."
        end}
      </p>
    </div>
    """
  end

  attr :resource, :any, default: nil
  attr :form, :any, required: true
  attr :active_protocols, :list, default: []
  attr :filters_dropdown_open, :boolean, default: false
  attr :filter_ports, :map, default: %{}
  attr :filter_errors, :map, default: %{}

  def resource_traffic_restrictions_section(assigns) do
    ~H"""
    <div :if={is_nil(@resource) || @resource.type != :internet}>
      <div class="flex items-center justify-between mb-2">
        <span class="block text-xs font-medium text-body">
          Traffic Restrictions <span class="font-normal text-subtle">(optional)</span>
        </span>
        <div class="relative">
          <Form.button
            type="button"
            phx-click="toggle_resource_filters_dropdown"
            size="xs"
            icon="ri-add-line"
          >
            Add protocol <Core.icon name="ri-arrow-down-s-line" class="w-3 h-3" />
          </Form.button>
          <div
            :if={@filters_dropdown_open}
            phx-click-away="close_resource_filters_dropdown"
            class="absolute right-0 top-full mt-1 z-20 bg-elevated border border-border rounded shadow-md min-w-[120px]"
          >
            <button
              :if={:tcp not in @active_protocols}
              type="button"
              phx-click="add_resource_filter"
              phx-value-protocol="tcp"
              class="flex items-center w-full px-3 py-2 text-xs text-heading hover:bg-raised transition-colors"
            >
              TCP
            </button>
            <button
              :if={:udp not in @active_protocols}
              type="button"
              phx-click="add_resource_filter"
              phx-value-protocol="udp"
              class="flex items-center w-full px-3 py-2 text-xs text-heading hover:bg-raised transition-colors"
            >
              UDP
            </button>
            <button
              :if={:icmp not in @active_protocols}
              type="button"
              phx-click="add_resource_filter"
              phx-value-protocol="icmp"
              class="flex items-center w-full px-3 py-2 text-xs text-heading hover:bg-raised transition-colors"
            >
              ICMP
            </button>
            <div
              :if={
                :tcp in @active_protocols and :udp in @active_protocols and :icmp in @active_protocols
              }
              class="px-3 py-2 text-xs text-subtle"
            >
              All protocols added
            </div>
          </div>
        </div>
      </div>

      <div
        :if={@active_protocols == []}
        class="flex items-center justify-center rounded border border-dashed border-border-strong px-4 py-5 text-xs text-subtle"
      >
        No restrictions — All protocols/ports permitted
      </div>

      <div :if={@active_protocols != []} class="flex flex-col gap-2">
        <div
          :for={protocol <- @active_protocols}
          class="flex items-center gap-2 rounded border border-border bg-surface px-3 py-2"
        >
          <input type="hidden" name={"resource[filters][#{protocol}][enabled]"} value="true" />
          <input
            type="hidden"
            name={"resource[filters][#{protocol}][protocol]"}
            value={"#{protocol}"}
          />
          <span class="w-10 shrink-0 text-xs font-medium text-heading uppercase">
            {protocol}
          </span>
          <div :if={protocol != :icmp} class="flex-1">
            <input
              type="text"
              name={"resource[filters][#{protocol}][ports]"}
              value={Map.get(@filter_ports, protocol, "")}
              placeholder="All ports"
              class={[
                "w-full px-3 py-2 text-sm rounded-md border font-mono bg-input text-heading placeholder:text-subtle outline-none transition-colors focus:ring-1 focus:ring-border-focus/30",
                if(Map.has_key?(@filter_errors, protocol),
                  do: "border-error focus:border-error",
                  else: "border-input-border focus:border-border-focus"
                )
              ]}
            />
            <p
              :if={Map.has_key?(@filter_errors, protocol)}
              class="mt-1 text-xs text-error"
            >
              {Map.get(@filter_errors, protocol)}
            </p>
          </div>
          <span
            :if={protocol == :icmp}
            class="flex-1 text-xs text-subtle italic"
          >
            echo request/reply
          </span>
          <button
            type="button"
            phx-click="remove_resource_filter"
            phx-value-protocol={"#{protocol}"}
            class="shrink-0 text-subtle hover:text-heading transition-colors"
            aria-label={"Remove #{protocol} filter"}
          >
            <Core.icon name="ri-close-line" class="w-3.5 h-3.5" />
          </button>
        </div>
      </div>
    </div>
    """
  end

  attr :form, :any, required: true
  attr :sites, :list, required: true

  def resource_site_selector(assigns) do
    ~H"""
    <div :if={to_string(@form[:type].value) != "device_pool"}>
      <label
        for={@form[:site_id].id}
        class="block text-xs font-medium text-body mb-1.5"
      >
        Site <span class="text-error">*</span>
      </label>
      <Form.input
        field={@form[:site_id]}
        type="select"
        options={Enum.map(@sites, fn s -> {s.name, s.id} end)}
        prompt="Select a Site"
        required
      />
    </div>
    """
  end

  attr :selected_devices, :list, required: true
  attr :device_search_results, :any, default: nil
  attr :device_search, :string, default: ""
  attr :device_search_online_only, :boolean, default: false
  attr :device_search_recently_seen, :boolean, default: false
  attr :device_search_loading, :boolean, default: false
  attr :unavailable, :map, default: %{}, doc: "Why a listed device cannot be picked, by device id"

  attr :notes, :map,
    default: %{},
    doc: "A warning shown on a listed device that can still be picked, by device id"

  def device_picker(assigns) do
    ~H"""
    <div class="space-y-1" phx-click-away="blur_device_search">
      <div class="relative mb-2">
        <Core.icon
          name={if @device_search_loading, do: "ri-loader-4-line", else: "ri-search-line"}
          class={[
            "absolute left-2.5 top-1/2 -translate-y-1/2 w-3 h-3 text-subtle pointer-events-none",
            @device_search_loading && "animate-spin"
          ]}
        />
        <input
          type="text"
          name="device_search"
          value={@device_search}
          placeholder="Search devices to add…"
          phx-change="search_device"
          phx-debounce="300"
          phx-focus="focus_device_search"
          autocomplete="off"
          data-1p-ignore
          class="w-full pl-7 pr-3 py-1.5 text-xs rounded border border-border bg-raised text-heading placeholder:text-subtle outline-none focus:border-border-focus focus:ring-1 focus:ring-border-focus/30 transition-colors"
        />
      </div>

      <div class="flex items-center gap-1.5 mb-2">
        <span class="text-[10px] text-subtle">Filters:</span>
        <.device_search_filter_chip
          filter="online_only"
          label="Online only"
          active={@device_search_online_only}
        />
        <.device_search_filter_chip
          filter="recently_seen"
          label="Seen in last 30 days"
          active={@device_search_recently_seen}
        />
      </div>

      <div class="grid grid-cols-1 gap-3 sm:grid-cols-3">
        <div class="flex flex-col min-w-0">
          <p class="mb-1 text-[10px] font-medium text-subtle">
            Selected ({Format.number(length(@selected_devices))})
          </p>
          <ul
            :if={@selected_devices != []}
            id="device-picker-selected"
            class="h-64 overflow-y-auto space-y-1 pr-1"
          >
            <li :for={device <- @selected_devices} class="min-w-0">
              <.device_chip device={device} selected />
            </li>
          </ul>
          <div
            :if={@selected_devices == []}
            class="flex items-center justify-center h-64 rounded border border-dashed border-border text-xs text-subtle"
          >
            No devices selected
          </div>
        </div>

        <div class="flex flex-col min-w-0 sm:col-span-2">
          <div class="flex items-center justify-between mb-1 text-[10px] text-subtle">
            <p class="font-medium">Search results</p>
            <p
              :if={@device_search_loading && @device_search_results}
              id="device-search-loading"
              role="status"
              class="flex items-center gap-1"
            >
              <Core.icon name="ri-loader-4-line" class="w-3 h-3 animate-spin" /> Searching…
            </p>
          </div>
          <ul
            :if={@device_search_results && @device_search_results.devices != []}
            aria-busy={to_string(@device_search_loading)}
            class={[
              "grid grid-cols-1 gap-1 sm:h-64 sm:grid-cols-2 sm:grid-rows-5 sm:grid-flow-col transition-opacity",
              @device_search_loading && "opacity-50 pointer-events-none"
            ]}
          >
            <li :for={device <- @device_search_results.devices} class="min-w-0">
              <.device_chip
                device={device}
                unavailable={Map.get(@unavailable, device.id)}
                note={Map.get(@notes, device.id)}
              />
            </li>
          </ul>
          <div
            :if={@device_search_results && @device_search_results.total == 0}
            class={[
              "flex items-center justify-center h-64 rounded border border-dashed border-border text-xs text-subtle",
              @device_search_loading && "opacity-50"
            ]}
          >
            No devices found
          </div>
          <div
            :if={is_nil(@device_search_results)}
            class="flex items-center justify-center gap-1.5 h-64 rounded border border-dashed border-border text-xs text-subtle"
          >
            <%= if @device_search_loading do %>
              <span id="device-search-loading" role="status" class="flex items-center gap-1.5">
                <Core.icon name="ri-loader-4-line" class="w-3.5 h-3.5 animate-spin" /> Searching…
              </span>
            <% else %>
              Search or filter above to add devices
            <% end %>
          </div>
          <.device_search_pager
            :if={
              @device_search_results &&
                @device_search_results.total > @device_search_results.page_size
            }
            results={@device_search_results}
          />
        </div>
      </div>
    </div>
    """
  end

  attr :filter, :string, required: true
  attr :label, :string, required: true
  attr :active, :boolean, required: true

  defp device_search_filter_chip(assigns) do
    ~H"""
    <button
      type="button"
      role="switch"
      phx-click="toggle_device_search_filter"
      phx-value-filter={@filter}
      aria-checked={to_string(@active)}
      class={[
        "inline-flex items-center gap-1 px-2 py-0.5 text-[10px] font-medium rounded-full border transition-colors",
        if(@active,
          do: "border-brand bg-brand-muted text-brand",
          else:
            "border-dashed border-border-strong bg-transparent text-subtle hover:text-heading hover:border-border-emphasis"
        )
      ]}
    >
      <Core.icon
        name={if @active, do: "ri-checkbox-fill", else: "ri-checkbox-blank-line"}
        class="w-3 h-3"
      />
      {@label}
    </button>
    """
  end

  attr :results, :map, required: true

  defp device_search_pager(assigns) do
    %{page: page, page_size: page_size, total: total} = assigns.results
    last_page = div(total + page_size - 1, page_size)

    assigns =
      assign(assigns,
        range:
          "#{Format.number((page - 1) * page_size + 1)}–#{Format.number(min(page * page_size, total))} " <>
            "of #{Format.number(total)}",
        position: "#{Format.number(page)} / #{Format.number(last_page)}",
        last_page: last_page
      )

    ~H"""
    <div class="flex items-center justify-between pt-1 text-[10px] text-subtle">
      <span>{@range}</span>
      <div class="flex items-center gap-1">
        <button
          type="button"
          phx-click="device_search_page"
          phx-value-page={@results.page - 1}
          disabled={@results.page <= 1}
          class="flex items-center justify-center w-5 h-5 rounded hover:text-heading disabled:opacity-40 disabled:pointer-events-none transition-colors"
          aria-label="Previous page"
        >
          <Core.icon name="ri-arrow-left-s-line" class="w-3.5 h-3.5" />
        </button>
        <span>{@position}</span>
        <button
          type="button"
          phx-click="device_search_page"
          phx-value-page={@results.page + 1}
          disabled={@results.page >= @last_page}
          class="flex items-center justify-center w-5 h-5 rounded hover:text-heading disabled:opacity-40 disabled:pointer-events-none transition-colors"
          aria-label="Next page"
        >
          <Core.icon name="ri-arrow-right-s-line" class="w-3.5 h-3.5" />
        </button>
      </div>
    </div>
    """
  end

  attr :device, Portal.Device, required: true
  attr :selected, :boolean, default: false
  attr :unavailable, :string, default: nil
  attr :note, :string, default: nil

  defp device_chip(assigns) do
    ~H"""
    <div
      class={[
        "relative flex items-center gap-2 px-2.5 py-1.5 w-full rounded border transition-colors",
        device_chip_class(@selected, @unavailable)
      ]}
      aria-disabled={@unavailable && "true"}
    >
      <button
        :if={not @selected and is_nil(@unavailable)}
        type="button"
        phx-click="add_device"
        phx-value-device_id={@device.id}
        class="absolute inset-0 rounded cursor-pointer"
        aria-label={"Add #{@device.name}"}
      />
      <span class={[
        "w-1.5 h-1.5 rounded-full shrink-0",
        if(@device.online?, do: "bg-success", else: "bg-neutral-status")
      ]} />
      <div class="flex-1 min-w-0">
        <p class={[
          "text-xs font-medium truncate",
          if(@selected, do: "text-brand", else: "text-heading")
        ]}>
          {@device.name}
        </p>
        <p :if={device_owner(@device)} class="text-[10px] text-subtle truncate">
          {device_owner(@device)}
        </p>
        <p :if={@unavailable} class="text-[10px] text-warning truncate" title={@unavailable}>
          {@unavailable}
        </p>
        <p :if={@note && is_nil(@unavailable)} class="text-[10px] text-warning truncate" title={@note}>
          {@note}
        </p>
      </div>
      <Core.popover class="relative z-10 shrink-0 flex items-center justify-center w-5 h-5 rounded text-subtle hover:text-heading cursor-help transition-colors">
        <:target>
          <Core.icon name="ri-information-line" class="w-3.5 h-3.5" />
          <span class="sr-only">Details for {@device.name}</span>
        </:target>
        <:content>
          <dl class="grid grid-cols-[auto_1fr] gap-x-3 gap-y-0.5 text-[10px]">
            <%= for {label, value} <- device_details(@device) do %>
              <dt class="text-subtle">{label}</dt>
              <dd class="font-mono text-body break-all">{value}</dd>
            <% end %>
          </dl>
        </:content>
      </Core.popover>
      <button
        :if={@selected}
        type="button"
        phx-click="remove_device"
        phx-value-device_id={@device.id}
        class="shrink-0 flex items-center justify-center w-5 h-5 rounded text-brand/50 hover:text-brand transition-colors"
        aria-label="Remove device"
      >
        <Core.icon name="ri-close-line" class="w-3.5 h-3.5" />
      </button>
    </div>
    """
  end

  defp device_chip_class(true, _unavailable), do: "border-brand bg-brand-muted"

  defp device_chip_class(false, nil),
    do: "border-border bg-raised hover:border-border-emphasis hover:bg-surface"

  defp device_chip_class(false, _unavailable),
    do: "border-border bg-raised opacity-60 cursor-not-allowed"

  defp device_owner(%{actor: %Portal.Actor{} = actor}), do: actor.email || actor.name
  defp device_owner(_device), do: nil

  defp device_details(device) do
    [
      {"IPv4", Portal.Types.INET.to_string(device.ipv4)},
      {"IPv6", Portal.Types.INET.to_string(device.ipv6)},
      {"FQDN", Portal.Device.fqdn(device)},
      {"Serial", device.device_serial},
      {"UUID", device.device_uuid},
      {"ID", device.id}
    ]
    |> Enum.reject(fn {_label, value} -> value in [nil, ""] end)
  end

  attr :open, :boolean, required: true
  slot :inner_block, required: true

  def panel_shell(assigns) do
    ~H"""
    <div
      id="resource-panel"
      class={[
        "absolute inset-y-0 right-0 z-10 flex flex-col w-full lg:w-3/4 xl:w-2/3",
        "bg-elevated border-l border-border-strong",
        "shadow-[-4px_0px_20px_rgba(0,0,0,0.07)]",
        "transition-transform duration-200 ease-in-out",
        if(@open, do: "translate-x-0", else: "translate-x-full")
      ]}
      phx-window-keydown="handle_keydown"
      phx-key="Escape"
    >
      {render_slot(@inner_block)}
    </div>
    """
  end

  attr :account, :any, required: true
  attr :subject, :any, required: true
  attr :resource, :any, default: nil
  attr :panel_view, :atom, required: true
  attr :form_state, :map, required: true

  def resource_form_panel(assigns) do
    assigns = assign(assigns, assigns.form_state)

    ~H"""
    <div class="flex flex-col h-full overflow-hidden">
      <div class="shrink-0 px-5 pt-4 pb-3 border-b border-border bg-elevated">
        <div class="flex items-center justify-between gap-3">
          <h2 class="text-sm font-semibold text-heading">
            {if @panel_view == :new_form, do: "Add Resource", else: "Edit Resource"}
          </h2>
          <Form.icon_button icon="ri-close-line" title="Close (Esc)" phx-click="cancel_resource_form" />
        </div>
      </div>
      <.form
        id="resource-form"
        for={@resource_form}
        phx-submit="submit_resource_form"
        phx-change="change_resource_form"
        class="flex flex-col flex-1 min-h-0 overflow-hidden"
      >
        <div class="flex-1 overflow-y-auto px-5 py-4 space-y-4">
          <.resource_type_picker form={@resource_form} resource={@resource} />

          <.resource_core_fields form={@resource_form} resource={@resource} />

          <.resource_pool_members_section
            :if={to_string(@resource_form[:type].value) == "device_pool"}
            form={@resource_form}
            subject={@subject}
            selected_devices={@resource_form_selected_devices}
            pool_counts={@resource_form_pool_counts}
          />

          <.resource_device_pool_section
            :if={
              to_string(@resource_form[:type].value) == "device_pool" and
                pool_members(@resource_form) == :listed
            }
            selected_devices={@resource_form_selected_devices}
            device_search={@resource_form_device_search}
            device_search_results={@resource_form_device_search_results}
            device_search_online_only={@resource_form_device_search_online_only}
            device_search_recently_seen={@resource_form_device_search_recently_seen}
            device_search_loading={@resource_form_device_search_loading}
          />

          <.resource_dns_ip_stack_section
            :if={"#{@resource_form[:type].value}" == "dns"}
            form={@resource_form}
          />

          <.resource_traffic_restrictions_section
            resource={@resource}
            form={@resource_form}
            active_protocols={@resource_form_active_protocols}
            filters_dropdown_open={@resource_form_filters_dropdown_open}
            filter_ports={@filter_ports}
            filter_errors={@filter_errors}
          />

          <.resource_site_selector form={@resource_form} sites={@resource_form_sites} />
        </div>

        <Form.panel_footer>
          <Form.panel_footer_button type="button" phx-click="cancel_resource_form">
            Cancel
          </Form.panel_footer_button>
          <Form.panel_footer_button type="submit" style="primary">
            {if @panel_view == :new_form, do: "Create Resource", else: "Save Changes"}
          </Form.panel_footer_button>
        </Form.panel_footer>
      </.form>
    </div>
    """
  end

  attr :account, :any, required: true
  attr :resource, :any, required: true
  attr :pool_member_ids, :list, default: []
  attr :pool_devices, :list, default: []
  attr :devices_expanded_id, :string, default: nil
  attr :online_ids, :any, default: %MapSet{}
  attr :online_site_ids, :any, default: %MapSet{}
  attr :pool_group_ids, :any, default: nil
  attr :groups, :list, default: []
  attr :policy_authorizations, :list, default: []
  attr :policy_authorizations_page, :integer, default: 1
  attr :policy_authorizations_has_next, :boolean, default: false
  attr :policy_authorizations_expanded_id, :string, default: nil
  attr :panel_view, :atom, required: true
  attr :tab, :atom, default: :groups
  attr :grant_state, :map, required: true
  attr :ui_state, :map, required: true

  def resource_details_panel(assigns) do
    assigns = assign(assigns, assigns.ui_state)

    ~H"""
    <div class="flex flex-col h-full overflow-hidden">
      <div class="shrink-0 px-5 py-4 border-b border-border bg-elevated">
        <div class="flex items-center gap-4">
          <%!-- Left: name + status + address --%>
          <div class="min-w-0 flex-1">
            <div class="flex items-center gap-2">
              <h2 class="text-sm font-semibold text-heading truncate">
                {@resource.name}
              </h2>
              <.resource_status_badge
                resource={@resource}
                online_site_ids={@online_site_ids}
                pool_member_ids={@pool_member_ids}
                online_ids={@online_ids}
                pool_group_ids={@pool_group_ids}
              />
            </div>
            <p
              :if={@resource.type not in [:internet, :device_pool]}
              class="font-mono text-xs text-subtle mt-0.5 truncate"
            >
              {@resource.address}
            </p>
            <p
              :if={@resource.type == :device_pool}
              class="text-xs italic text-subtle mt-0.5 truncate"
            >
              Multiple Addresses
            </p>
          </div>
          <%!-- Right: actions --%>
          <div class="flex items-center gap-1.5 shrink-0">
            <Form.button
              :if={not @confirm_delete_resource && @resource.type != :internet}
              phx-click="open_edit_form"
              size="sm"
              icon="ri-pencil-line"
            >
              Edit
            </Form.button>
            <Form.icon_button icon="ri-close-line" title="Close (Esc)" phx-click="close_panel" />
          </div>
        </div>
      </div>
      <div class="flex flex-1 min-h-0 divide-x divide-border">
        <div class="flex-1 flex flex-col overflow-hidden">
          <.resource_tabs
            resource={@resource}
            tab={@tab}
            groups_count={length(@groups)}
            devices_count={length(@pool_devices)}
            panel_view={@panel_view}
          />
          <.resource_devices_tab
            :if={@tab == :devices}
            account={@account}
            devices={@pool_devices}
            online_ids={@online_ids}
            online_site_ids={@online_site_ids}
            expanded_id={@devices_expanded_id}
          />
          <.resource_access_list
            :if={@tab == :groups && @panel_view == :list}
            account={@account}
            groups={@groups}
            ui_state={@ui_state}
          />
          <.resource_grant_form
            :if={@tab == :groups && @panel_view == :grant_form}
            account={@account}
            resource={@resource}
            grant_state={@grant_state}
          />
          <.resource_policy_authorizations_tab
            :if={@tab == :authorizations}
            policy_authorizations={@policy_authorizations}
            page={@policy_authorizations_page}
            has_next={@policy_authorizations_has_next}
            expanded_id={@policy_authorizations_expanded_id}
            account={@account}
            resource={@resource}
          />
        </div>
        <.resource_sidebar
          account={@account}
          resource={@resource}
          online_site_ids={@online_site_ids}
          ui_state={@ui_state}
        />
      </div>
    </div>
    """
  end

  attr :resource, :any, required: true
  attr :tab, :atom, required: true
  attr :groups_count, :integer, default: 0
  attr :devices_count, :integer, default: 0
  attr :panel_view, :atom, required: true

  def resource_tabs(assigns) do
    ~H"""
    <div
      role="tablist"
      class="flex items-end gap-0 px-5 border-b border-border bg-raised shrink-0"
    >
      <button
        :if={lists_devices?(@resource)}
        role="tab"
        aria-selected={@tab == :devices}
        phx-click="switch_resource_tab"
        phx-value-tab="devices"
        class={[
          "flex items-center gap-1.5 px-1 py-2.5 mr-5 text-xs font-medium border-b-2 transition-colors",
          if(@tab == :devices,
            do: "border-brand text-brand",
            else: "border-transparent text-body hover:text-heading"
          )
        ]}
      >
        Pool Members
        <span class={[
          "tabular-nums px-1.5 py-0.5 rounded text-[10px] font-semibold",
          if(@tab == :devices,
            do: "bg-brand-wash text-heading",
            else: "bg-raised text-subtle"
          )
        ]}>
          {@devices_count}
        </span>
      </button>
      <button
        role="tab"
        aria-selected={@tab == :groups}
        phx-click="switch_resource_tab"
        phx-value-tab="groups"
        class={[
          "flex items-center gap-1.5 px-1 py-2.5 mr-5 text-xs font-medium border-b-2 transition-colors",
          if(@tab == :groups,
            do: "border-brand text-brand",
            else: "border-transparent text-body hover:text-heading"
          )
        ]}
      >
        Groups
        <span class={[
          "tabular-nums px-1.5 py-0.5 rounded text-[10px] font-semibold",
          if(@tab == :groups,
            do: "bg-brand-wash text-heading",
            else: "bg-raised text-subtle"
          )
        ]}>
          {@groups_count}
        </span>
      </button>
      <button
        role="tab"
        aria-selected={@tab == :authorizations}
        phx-click="switch_resource_tab"
        phx-value-tab="authorizations"
        class={[
          "flex items-center gap-1.5 px-1 py-2.5 mr-5 text-xs font-medium border-b-2 transition-colors",
          if(@tab == :authorizations,
            do: "border-brand text-brand",
            else: "border-transparent text-body hover:text-heading"
          )
        ]}
      >
        Authorizations
      </button>
      <div :if={@tab == :groups && @panel_view == :list} class="ml-auto pb-2 flex items-center">
        <Form.button phx-click="open_grant_form" size="xs" icon="ri-add-line">
          Grant access
        </Form.button>
      </div>
    </div>
    """
  end

  attr :account, :any, required: true
  attr :devices, :list, default: []
  attr :online_ids, :any, default: %MapSet{}
  attr :online_site_ids, :any, default: %MapSet{}
  attr :expanded_id, :string, default: nil

  def resource_devices_tab(assigns) do
    ~H"""
    <div class="flex-1 flex flex-col overflow-hidden">
      <div
        :if={@devices == []}
        class="flex flex-col items-center justify-center h-full gap-2 px-6 text-center"
      >
        <Core.icon name="ri-error-warning-line" class="w-8 h-8 text-warning" />
        <p class="text-sm font-medium text-heading">No devices in this pool</p>
        <p class="text-xs text-subtle max-w-sm">
          An empty pool has nothing to connect to, so any Policy granting access to it has no
          effect. Edit this Resource to add devices.
        </p>
      </div>
      <div :if={@devices != []} class="flex-1 overflow-y-auto">
        <table class="w-full text-xs">
          <thead class="sticky top-0 bg-surface z-10">
            <tr class="border-b border-border text-subtle">
              <th class="text-left px-4 py-2 font-medium">Name</th>
              <th class="text-left px-4 py-2 font-medium">Owner</th>
              <th class="text-left px-4 py-2 font-medium">Tunnel IPv4</th>
              <th class="text-left px-4 py-2 font-medium">Status</th>
              <th class="w-6"></th>
            </tr>
          </thead>
          <tbody>
            <%= for device <- @devices do %>
              <tr
                phx-click="toggle_pool_device_row"
                phx-keydown="toggle_pool_device_row"
                phx-key="Enter"
                phx-value-id={device.id}
                tabindex="0"
                class="border-b border-border hover:bg-raised cursor-pointer focus:outline-none focus:bg-raised"
              >
                <td class="px-4 py-2 text-heading">
                  <div class="flex items-center gap-1.5">
                    <span class="truncate">{device.name}</span>
                    <DeviceComponents.device_verified_badge device={device} />
                  </div>
                </td>
                <td class="px-4 py-2 text-body">
                  {if device.actor, do: device.actor.name, else: "—"}
                </td>
                <td class="px-4 py-2 text-subtle font-mono">
                  <Core.copy
                    id={"pool-member-#{device.id}-ipv4"}
                    class="flex items-center gap-1.5"
                  >
                    {device.ipv4}
                  </Core.copy>
                </td>
                <td class="px-4 py-2">
                  <DeviceComponents.device_status_badge
                    device={device}
                    online?={MapSet.member?(@online_ids, device.id)}
                  />
                </td>
                <td class="px-4 py-2 text-subtle">
                  <Core.icon
                    name={
                      if @expanded_id == device.id,
                        do: "ri-arrow-up-s-line",
                        else: "ri-arrow-down-s-line"
                    }
                    class="w-4 h-4"
                  />
                </td>
              </tr>
              <tr :if={@expanded_id == device.id} class="border-b border-border bg-raised">
                <td colspan="5" class="px-4 py-3">
                  <div class="grid grid-cols-2 gap-x-8 gap-y-3 text-xs">
                    <div :if={device.actor}>
                      <p class="text-subtle font-medium mb-1">Owner</p>
                      <Navigation.link
                        navigate={~p"/#{@account}/actors/#{device.actor.id}"}
                        class="text-brand hover:underline"
                      >
                        {device.actor.name}
                      </Navigation.link>
                      <p :if={device.actor.email} class="text-subtle mt-0.5">
                        {device.actor.email}
                      </p>
                    </div>
                    <div :if={device.last_seen_at}>
                      <p class="text-subtle font-medium mb-1">Operating System</p>
                      <DeviceComponents.device_os device={device} />
                    </div>
                    <div>
                      <p class="text-subtle font-medium mb-1">Tunnel IPv4</p>
                      <Core.copy
                        id={"pool-member-#{device.id}-detail-ipv4"}
                        class="flex items-center gap-1.5 text-heading font-mono"
                      >
                        {device.ipv4}
                      </Core.copy>
                    </div>
                    <div>
                      <p class="text-subtle font-medium mb-1">Tunnel IPv6</p>
                      <Core.copy
                        id={"pool-member-#{device.id}-detail-ipv6"}
                        class="flex items-start gap-1.5 text-heading font-mono break-all"
                      >
                        {device.ipv6}
                      </Core.copy>
                    </div>
                    <div>
                      <p class="text-subtle font-medium mb-1">Tunnel DNS Name</p>
                      <Core.copy
                        id={"pool-member-#{device.id}-detail-dns-name"}
                        class="flex items-start gap-1.5 text-heading font-mono break-all"
                      >
                        {Portal.Device.fqdn(device)}
                      </Core.copy>
                    </div>
                    <div :if={device.last_seen_at}>
                      <p class="text-subtle font-medium mb-1">Last Seen</p>
                      <p class="text-heading">
                        <Core.relative_datetime datetime={device.last_seen_at} />
                      </p>
                    </div>
                    <div :if={device.device_serial}>
                      <p class="text-subtle font-medium mb-1">Serial Number</p>
                      <p class="text-heading font-mono">{device.device_serial}</p>
                    </div>
                    <div>
                      <p class="text-subtle font-medium mb-1">Device</p>
                      <Navigation.link
                        navigate={~p"/#{@account}/devices/#{device.id}"}
                        class="text-brand hover:underline font-mono break-all"
                      >
                        {device.id}
                      </Navigation.link>
                    </div>
                  </div>
                </td>
              </tr>
            <% end %>
          </tbody>
        </table>
      </div>
    </div>
    """
  end

  attr :account, :any, required: true
  attr :groups, :list, default: []
  attr :ui_state, :map, required: true

  def resource_access_list(assigns) do
    assigns = assign(assigns, assigns.ui_state)

    ~H"""
    <div class="flex-1 overflow-y-auto">
      <ul>
        <li
          :for={row <- @groups}
          class={[
            "border-b border-border transition-colors",
            if(@group_actions_open_id == row.group.id, do: "relative z-20", else: "")
          ]}
        >
          <div
            :if={@confirm_remove_group_id == row.group.id}
            class="flex items-center justify-between gap-2 px-4 py-2.5 bg-raised"
          >
            <span class="text-xs text-body truncate">
              Remove <span class="font-medium text-heading">{row.group.name}</span>'s access?
              <span class="block text-subtle">
                All group members will immediately lose access.
              </span>
            </span>
            <div class="flex items-center gap-1.5 shrink-0">
              <Form.button type="button" phx-click="cancel_remove_group" size="xs">
                Cancel
              </Form.button>
              <Form.button
                type="button"
                phx-click="remove_group_access"
                phx-value-group_id={row.group.id}
                style="danger"
                size="xs"
              >
                Remove
              </Form.button>
            </div>
          </div>
          <div
            :if={@confirm_remove_group_id != row.group.id}
            class="flex items-center gap-1 pr-4 hover:bg-raised group/item"
          >
            <Navigation.link
              navigate={~p"/#{@account}/policies/#{row.policy_id}"}
              class={[
                "flex items-center gap-3 px-5 py-3 flex-1 min-w-0",
                row.policy_is_disabled && "opacity-50 hover:opacity-75"
              ]}
            >
              <Core.provider_icon
                provider={Core.provider_type_from_group(row)}
                size="sm"
                variant="circle"
              />
              <div class="flex-1 min-w-0 flex items-center gap-2">
                <p class="text-sm font-medium text-heading group-hover/item:text-brand transition-colors truncate">
                  {row.group.name}
                </p>
                <span
                  :if={row.policy_is_disabled}
                  class="inline-flex items-center px-1.5 py-0.5 rounded text-[10px] font-medium bg-neutral-status-light text-subtle"
                >
                  disabled
                </span>
              </div>
            </Navigation.link>
            <div class="relative shrink-0">
              <button
                type="button"
                phx-click="toggle_group_actions"
                phx-value-group_id={row.group.id}
                class="flex items-center justify-center w-6 h-6 rounded text-subtle hover:text-heading hover:bg-surface transition-colors"
                title="More actions"
              >
                <Core.icon name="ri-more-2-line" class="w-3.5 h-3.5" />
              </button>
              <div
                :if={@group_actions_open_id == row.group.id}
                phx-click-away="close_group_actions"
                class="absolute right-0 top-full mt-1 w-40 rounded-md border border-border bg-elevated shadow-lg z-10 py-1"
              >
                <Navigation.link
                  navigate={~p"/#{@account}/groups/#{row.group.id}"}
                  class="flex items-center gap-2 w-full px-3 py-1.5 text-xs text-body hover:text-heading hover:bg-raised transition-colors"
                >
                  <Core.icon name="ri-group-line" class="w-3.5 h-3.5 shrink-0" /> Go to Group
                </Navigation.link>
                <button
                  :if={!row.policy_is_disabled}
                  type="button"
                  phx-click="disable_policy"
                  phx-value-group_id={row.group.id}
                  class="flex items-center gap-2 w-full px-3 py-1.5 text-xs text-body hover:text-heading hover:bg-raised transition-colors"
                >
                  <Core.icon name="ri-pause-circle-line" class="w-3.5 h-3.5 shrink-0" />
                  Disable Access
                </button>
                <button
                  :if={row.policy_is_disabled}
                  type="button"
                  phx-click="enable_policy"
                  phx-value-group_id={row.group.id}
                  class="flex items-center gap-2 w-full px-3 py-1.5 text-xs text-body hover:text-heading hover:bg-raised transition-colors"
                >
                  <Core.icon name="ri-play-circle-line" class="w-3.5 h-3.5 shrink-0" /> Enable Access
                </button>
                <button
                  type="button"
                  phx-click="confirm_remove_group"
                  phx-value-group_id={row.group.id}
                  class="flex items-center gap-2 w-full px-3 py-1.5 text-xs text-error hover:bg-raised transition-colors"
                >
                  <Core.icon name="ri-delete-bin-line" class="w-3.5 h-3.5 shrink-0" /> Remove access
                </button>
              </div>
            </div>
          </div>
        </li>
      </ul>
      <div
        :if={@groups == []}
        class="flex items-center justify-center h-32 text-sm text-subtle"
      >
        No groups have access yet.
      </div>
    </div>
    """
  end

  attr :account, :any, required: true
  attr :resource, :any, required: true
  attr :grant_state, :map, required: true

  def resource_grant_form(assigns) do
    assigns = assign(assigns, assigns.grant_state)

    assigns =
      assign(
        assigns,
        :policy_conditions_enabled?,
        Portal.Account.policy_conditions_enabled?(assigns.account)
      )

    assigns =
      assign(assigns, :conditions_state, %{
        timezone: assigns.timezone,
        location_search: assigns.location_search,
        location_operator: assigns.location_operator,
        location_values: assigns.location_values,
        ip_range_operator: assigns.ip_range_operator,
        ip_range_values: assigns.ip_range_values,
        ip_range_input: assigns.ip_range_input,
        auth_provider_operator: assigns.auth_provider_operator,
        auth_provider_values: assigns.auth_provider_values,
        tod_values: assigns.tod_values,
        tod_adding: assigns.tod_adding?,
        tod_pending: assigns.tod_pending,
        tod_pending_error: assigns.tod_pending_error
      })

    ~H"""
    <div class="flex items-center justify-between px-5 py-2.5 border-b border-border bg-raised shrink-0">
      <div class="flex items-center gap-2">
        <button
          type="button"
          phx-click="close_grant_form"
          class="flex items-center justify-center w-5 h-5 rounded text-subtle hover:text-heading hover:bg-surface transition-colors"
          title="Back to group list"
        >
          <Core.icon name="ri-arrow-left-s-line" class="w-3.5 h-3.5" />
        </button>
        <span class="text-xs font-semibold text-heading">Grant access</span>
      </div>
    </div>
    <.form
      for={@grant_form}
      phx-submit="submit_grant"
      id="grant-form"
      class="flex-1 flex flex-col overflow-hidden"
    >
      <div class="flex-1 overflow-y-auto">
        <div class="px-5 py-4 space-y-5">
          <div>
            <label class="block text-xs font-medium text-body mb-2">
              Groups <span class="text-error">*</span>
            </label>
            <% filtered_available =
              @available_groups
              |> Enum.reject(&(&1.group.id in @grant_selected_group_ids))
              |> then(fn groups ->
                if @grant_search == "" do
                  groups
                else
                  Enum.filter(groups, fn row ->
                    String.contains?(
                      String.downcase(row.group.name),
                      String.downcase(@grant_search)
                    )
                  end)
                end
              end)

            selected_groups =
              Enum.filter(@available_groups, &(&1.group.id in @grant_selected_group_ids)) %>
            <div class="flex gap-2 h-52">
              <div class="flex-1 flex flex-col min-w-0 rounded border border-border overflow-hidden">
                <div class="flex items-center justify-between px-2.5 py-1.5 border-b border-border bg-raised shrink-0">
                  <span class="text-[10px] font-semibold uppercase tracking-wider text-subtle">
                    Available
                  </span>
                  <span class="text-[10px] text-subtle">
                    {length(filtered_available)}
                  </span>
                </div>
                <div class="px-2 pt-1.5 shrink-0">
                  <div class="relative">
                    <Core.icon
                      name="ri-search-line"
                      class="absolute left-2 top-1/2 -translate-y-1/2 w-3 h-3 text-subtle pointer-events-none"
                    />
                    <input
                      type="text"
                      placeholder="Search…"
                      value={@grant_search}
                      phx-keyup="search_grant_groups"
                      phx-debounce="200"
                      class="w-full pl-6 pr-2 py-1 text-xs rounded border border-border bg-surface text-heading placeholder:text-subtle outline-none focus:border-border-focus focus:ring-1 focus:ring-border-focus/30 transition-colors"
                    />
                  </div>
                </div>
                <ul class="flex-1 overflow-y-auto px-2 py-1.5 space-y-0.5">
                  <li :for={row <- filtered_available}>
                    <button
                      type="button"
                      phx-click="toggle_grant_group"
                      phx-value-group_id={row.group.id}
                      class="flex items-center gap-2 px-2 py-1.5 w-full rounded text-left transition-colors hover:bg-surface cursor-pointer"
                    >
                      <Core.provider_icon
                        provider={Core.provider_type_from_group(row)}
                        size="xs"
                        variant="circle"
                      />
                      <span class="text-xs text-heading truncate">
                        {row.group.name}
                      </span>
                    </button>
                  </li>
                  <li
                    :if={@available_groups == []}
                    class="flex items-center justify-center h-16 text-xs text-subtle"
                  >
                    All groups already have access.
                  </li>
                  <li
                    :if={@available_groups != [] && filtered_available == []}
                    class="flex items-center justify-center h-12 text-xs text-subtle"
                  >
                    No groups match.
                  </li>
                </ul>
              </div>
              <div class="flex-1 flex flex-col min-w-0 rounded border border-border overflow-hidden">
                <div class="flex items-center justify-between px-2.5 py-1.5 border-b border-border bg-raised shrink-0">
                  <span class="text-[10px] font-semibold uppercase tracking-wider text-subtle">
                    Selected
                  </span>
                  <span class="text-[10px] font-medium text-subtle">
                    {length(@grant_selected_group_ids)}
                  </span>
                </div>
                <ul class="flex-1 overflow-y-auto px-2 py-1.5 space-y-0.5">
                  <li :for={row <- selected_groups}>
                    <button
                      type="button"
                      phx-click="toggle_grant_group"
                      phx-value-group_id={row.group.id}
                      class="flex items-center gap-2 px-2 py-1.5 w-full rounded text-left hover:bg-surface transition-colors cursor-pointer group"
                    >
                      <Core.provider_icon
                        provider={Core.provider_type_from_group(row)}
                        size="xs"
                        variant="circle"
                      />
                      <span class="flex-1 text-xs text-heading truncate">
                        {row.group.name}
                      </span>
                      <Core.icon
                        name="ri-close-line"
                        class="w-3.5 h-3.5 text-subtle opacity-0 group-hover:opacity-100 shrink-0 transition-opacity"
                      />
                    </button>
                  </li>
                  <li
                    :if={selected_groups == []}
                    class="flex items-center justify-center h-16 text-xs text-subtle"
                  >
                    No groups selected.
                  </li>
                </ul>
              </div>
            </div>
          </div>
          <div class="border-t border-border pt-4">
            <PolicyComponents.flow_log_uploads_toggle
              form={@grant_form}
              internet_resource?={@resource.type == :internet}
            />
          </div>
          <PostureComponents.policy_restrictions
            id="resource-grant-postures"
            account={@account}
            state={@postures}
          >
            <div class="border-t border-border pt-4">
              <div class="flex items-center justify-between mb-3">
                <h4 class="text-[10px] font-semibold tracking-widest uppercase text-subtle">
                  Conditions
                  <span class="ml-1 font-normal normal-case tracking-normal text-subtle">
                    (optional)
                  </span>
                </h4>
                <div
                  :if={
                    @policy_conditions_enabled? and
                      PolicyComponents.available_conditions(@resource) -- @active_conditions != []
                  }
                  class="relative"
                >
                  <button
                    type="button"
                    phx-click="toggle_conditions_dropdown"
                    class="flex items-center gap-1 px-2 py-1 rounded text-[10px] border border-border-strong text-body hover:text-heading hover:border-border-emphasis bg-surface transition-colors"
                  >
                    <Core.icon name="ri-add-line" class="w-2.5 h-2.5" /> Add condition
                  </button>
                  <div :if={@conditions_dropdown_open}>
                    <div class="fixed inset-0 z-10" phx-click="toggle_conditions_dropdown"></div>
                    <div class="absolute right-0 top-full mt-1 z-20 min-w-44 rounded-lg border border-border-strong bg-elevated shadow-lg py-1 overflow-hidden">
                      <button
                        :for={
                          type <-
                            PolicyComponents.available_conditions(@resource) -- @active_conditions
                        }
                        type="button"
                        phx-click="add_condition"
                        phx-value-type={type}
                        class="w-full text-left px-3 py-1.5 text-xs text-body hover:text-heading hover:bg-raised transition-colors"
                      >
                        {PolicyComponents.condition_type_label(type)}
                      </button>
                    </div>
                  </div>
                </div>
              </div>
              <%= if @policy_conditions_enabled? == false do %>
                <Form.upgrade_locked_section
                  id="resource-grant-conditions-locked-container"
                  account={@account}
                  message="Upgrade your plan to unlock policy conditions."
                  description="Add policy restrictions like IP ranges, identity providers, and time windows."
                >
                  <PostureComponents.conditions_preview />
                </Form.upgrade_locked_section>
              <% else %>
                <p
                  :if={@active_conditions == []}
                  class="text-xs text-subtle text-center py-4 rounded-lg border border-dashed border-border"
                >
                  No conditions — access is unrestricted
                </p>
                <div :if={@active_conditions != []} class="space-y-2">
                  <PolicyComponents.grant_condition_card
                    :for={type <- @active_conditions}
                    type={type}
                    providers={@providers}
                    conditions_state={@conditions_state}
                  />
                </div>
              <% end %>
            </div>
          </PostureComponents.policy_restrictions>
        </div>
      </div>
      <div
        :if={@grant_form && @grant_form.errors != []}
        class="px-5 py-2 text-xs text-error"
      >
        <p :for={{_field, {msg, _}} <- @grant_form.errors}>{msg}</p>
      </div>
      <Form.panel_footer>
        <Form.panel_footer_button type="button" phx-click="close_grant_form">
          Cancel
        </Form.panel_footer_button>
        <Form.panel_footer_button
          type="submit"
          style="primary"
          disabled={
            PortalWeb.Policies.Postures.blocked?(@postures) or @grant_selected_group_ids == []
          }
        >
          Grant access
        </Form.panel_footer_button>
      </Form.panel_footer>
    </.form>
    """
  end

  attr :policy_authorizations, :list, default: []
  attr :page, :integer, default: 1
  attr :has_next, :boolean, default: false
  attr :expanded_id, :string, default: nil
  attr :account, :any, required: true
  attr :resource, :any, required: true

  def resource_policy_authorizations_tab(assigns) do
    ~H"""
    <div class="flex-1 flex flex-col overflow-hidden">
      <Authorization.authorization_flow_logs_notice account={@account} />
      <div
        :if={@policy_authorizations == []}
        class="flex flex-1 flex-col items-center justify-center gap-2 text-subtle"
      >
        <Core.icon name="ri-shield-check-line" class="w-8 h-8" />
        <p class="text-sm">No recent policy authorizations</p>
      </div>
      <div :if={@policy_authorizations != []} class="flex-1 flex flex-col overflow-hidden">
        <div class="flex-1 overflow-y-auto">
          <table class="w-full text-xs">
            <thead class="sticky top-0 bg-surface z-10">
              <tr class="border-b border-border text-subtle">
                <th class="text-left px-4 py-2 font-medium">Actor</th>
                <th class="text-left px-4 py-2 font-medium">Group</th>
                <th class="text-left px-4 py-2 font-medium">Authorized</th>
                <th class="text-left px-4 py-2 font-medium">Expires</th>
                <th class="w-6"></th>
              </tr>
            </thead>
            <tbody>
              <%= for row <- @policy_authorizations do %>
                <tr
                  phx-click="toggle_policy_authorization_row"
                  phx-keydown="toggle_policy_authorization_row"
                  phx-key="Enter"
                  phx-value-id={row.authorization.id}
                  tabindex="0"
                  class="border-b border-border hover:bg-raised cursor-pointer focus:outline-none focus:bg-raised"
                >
                  <td class="px-4 py-2 text-heading">
                    {if row.actor, do: row.actor.name, else: "—"}
                  </td>
                  <td class="px-4 py-2 text-body">
                    {if row.group, do: row.group.name, else: "(deleted group)"}
                  </td>
                  <td class="px-4 py-2 text-subtle">
                    <Core.relative_datetime datetime={row.authorization.inserted_at} />
                  </td>
                  <td class="px-4 py-2 text-subtle">
                    <Core.relative_datetime datetime={row.authorization.expires_at} />
                  </td>
                  <td class="px-4 py-2 text-subtle">
                    <Core.icon
                      name={
                        if @expanded_id == row.authorization.id,
                          do: "ri-arrow-up-s-line",
                          else: "ri-arrow-down-s-line"
                      }
                      class="w-4 h-4"
                    />
                  </td>
                </tr>
                <tr
                  :if={@expanded_id == row.authorization.id}
                  class="border-b border-border bg-raised"
                >
                  <td colspan="5" class="px-4 py-3">
                    <div class="grid grid-cols-2 gap-x-8 gap-y-2 text-xs">
                      <div>
                        <p class="text-subtle font-medium mb-1">
                          {case row.initiating_device && row.initiating_device.type do
                            :gateway -> "Initiator (Gateway)"
                            :client -> "Initiator (Device)"
                            _ -> "Initiator"
                          end}
                        </p>
                        <p class="text-heading">
                          {if row.initiating_device, do: row.initiating_device.name, else: "—"}
                        </p>
                        <p class="text-subtle font-mono mt-0.5">
                          {if row.authorization.initiator_remote_ip,
                            do: Portal.Types.INET.to_string(row.authorization.initiator_remote_ip),
                            else: "—"}
                        </p>
                      </div>
                      <div>
                        <p class="text-subtle font-medium mb-1">
                          {case row.receiving_device && row.receiving_device.type do
                            :gateway -> "Receiver (Gateway)"
                            :client -> "Receiver (Device)"
                            _ -> "Receiver"
                          end}
                        </p>
                        <p class="text-heading">
                          {if row.receiving_device, do: row.receiving_device.name, else: "—"}
                        </p>
                        <p class="text-subtle font-mono mt-0.5">
                          {if row.authorization.receiver_remote_ip,
                            do: Portal.Types.INET.to_string(row.authorization.receiver_remote_ip),
                            else: "—"}
                        </p>
                      </div>
                      <div>
                        <p class="text-subtle font-medium mb-1">Owner</p>
                        <p class="text-heading">
                          {if row.actor, do: row.actor.name, else: "—"}
                        </p>
                      </div>
                      <div>
                        <p class="text-subtle font-medium mb-1">Policy</p>
                        <Navigation.link
                          navigate={~p"/#{@account}/policies/#{row.authorization.policy_id}"}
                          class="text-brand hover:underline"
                        >
                          {if row.group, do: row.group.name, else: "Everyone"} → {@resource.name}
                        </Navigation.link>
                      </div>
                    </div>
                  </td>
                </tr>
              <% end %>
            </tbody>
          </table>
        </div>
        <div class="flex items-center justify-between px-4 py-2 border-t border-border shrink-0">
          <button
            phx-click="change_policy_authorizations_page"
            phx-value-page={@page - 1}
            disabled={@page == 1}
            class="flex items-center gap-1 text-xs transition-colors disabled:text-disabled disabled:cursor-not-allowed text-body hover:enabled:text-heading"
          >
            <Core.icon name="ri-arrow-left-s-line" class="w-4 h-4" /> Previous
          </button>
          <span class="text-xs text-subtle">Page {@page}</span>
          <button
            phx-click="change_policy_authorizations_page"
            phx-value-page={@page + 1}
            disabled={not @has_next}
            class="flex items-center gap-1 text-xs transition-colors disabled:text-disabled disabled:cursor-not-allowed text-body hover:enabled:text-heading"
          >
            Next <Core.icon name="ri-arrow-right-s-line" class="w-4 h-4" />
          </button>
        </div>
      </div>
    </div>
    """
  end

  attr :account, :any, required: true
  attr :resource, :any, required: true
  attr :online_site_ids, :any, default: %MapSet{}
  attr :ui_state, :map, required: true

  def resource_sidebar(assigns) do
    assigns = assign(assigns, assigns.ui_state)

    ~H"""
    <div class="w-1/3 shrink-0 overflow-y-auto p-4 space-y-5">
      <section>
        <h3 class="text-[10px] font-semibold tracking-widest uppercase text-subtle mb-3">
          Details
        </h3>
        <dl class="space-y-2.5">
          <div>
            <dt class="text-[10px] text-subtle mb-0.5">Resource ID</dt>
            <dd class="font-mono text-[11px] text-body break-all font-medium">
              {@resource.id}
            </dd>
          </div>
          <div>
            <dt class="text-[10px] text-subtle mb-0.5">Type</dt>
            <dd>
              <span class={ResourceType.type_badge_class(@resource.type)}>
                {ResourceType.resource_type_label(@resource.type)}
              </span>
            </dd>
          </div>
          <div :if={@resource.type == :dns}>
            <dt class="text-[10px] text-subtle mb-0.5">IP Stack</dt>
            <dd class="text-xs text-body font-medium">
              {case @resource.ip_stack do
                :dual -> "Dual-stack (A + AAAA)"
                :ipv4_only -> "IPv4 only (A)"
                :ipv6_only -> "IPv6 only (AAAA)"
                _ -> "Dual-stack (A + AAAA)"
              end}
            </dd>
          </div>
          <div :if={@resource.type not in [:internet, :device_pool]}>
            <dt class="text-[10px] text-subtle mb-0.5">Address</dt>
            <dd class="font-mono text-xs text-body font-medium break-all">
              {@resource.address}
            </dd>
          </div>
          <div :if={@resource.type == :device_pool}>
            <dt class="text-[10px] text-subtle mb-0.5">Address</dt>
            <dd class="text-xs italic text-subtle">Multiple Addresses</dd>
          </div>
          <div>
            <dt class="text-[10px] text-subtle mb-0.5">Description</dt>
            <dd class={[
              "text-xs font-medium",
              if(@resource.address_description,
                do: "text-body",
                else: "text-subtle italic"
              )
            ]}>
              {@resource.address_description || "No Address Description"}
            </dd>
          </div>
        </dl>
      </section>
      <div :if={@resource.type != :internet} class="border-t border-border"></div>
      <section :if={@resource.type != :internet}>
        <h3 class="text-[10px] font-semibold tracking-widest uppercase text-subtle mb-3">
          Traffic Restrictions
        </h3>
        <p
          :if={@resource.filters == []}
          class="text-xs text-subtle italic"
        >
          None — all protocols/ports permitted
        </p>
        <ul :if={@resource.filters != []} class="space-y-1">
          <li
            :for={filter <- @resource.filters}
            class="text-xs font-mono text-body"
          >
            {format_filter(filter)}
          </li>
        </ul>
      </section>
      <div class="border-t border-border"></div>
      <section>
        <h3 class="text-[10px] font-semibold tracking-widest uppercase text-subtle mb-3">
          Infrastructure
        </h3>
        <dl class="space-y-2.5">
          <div>
            <dt class="text-[10px] text-subtle mb-1">Site</dt>
            <%= if @resource.site do %>
              <dd class="flex items-center gap-1.5 flex-wrap text-body font-medium">
                <Navigation.link
                  navigate={~p"/#{@account}/sites/#{@resource.site}"}
                  class="text-xs underline font-medium text-body hover:text-heading transition-colors"
                >
                  {@resource.site.name}
                </Navigation.link>
                <span
                  :if={resource_online?(@resource, @online_site_ids)}
                  class="relative flex items-center justify-center w-1.5 h-1.5"
                >
                  <span class="absolute inline-flex rounded-full opacity-60 animate-ping w-1.5 h-1.5 bg-success"></span>
                  <span class="relative inline-flex rounded-full w-1.5 h-1.5 bg-success"></span>
                </span>
              </dd>
            <% else %>
              <dd class="text-xs italic text-subtle">{nil_site_label(@resource)}</dd>
            <% end %>
          </div>
        </dl>
      </section>
      <div class="border-t border-border"></div>
      <section :if={@resource.type != :internet}>
        <h3 class="text-[10px] font-semibold tracking-widest uppercase text-error mb-3">
          Danger Zone
        </h3>
        <button
          :if={not @confirm_delete_resource}
          type="button"
          phx-click="confirm_delete_resource"
          class="w-full flex items-center gap-2 px-3 py-2 rounded border border-error/20 text-xs text-error hover:bg-error-light transition-colors"
        >
          <Core.icon name="ri-delete-bin-line" class="w-4 h-4 shrink-0" /> Delete resource
        </button>
        <div
          :if={@confirm_delete_resource}
          class="px-3 py-2.5 rounded border border-error/20 bg-error-light"
        >
          <p class="text-xs font-medium text-error mb-1">
            Delete this resource?
          </p>
          <p class="text-xs text-error/70 mb-3">
            All Policies associated with this Resource will also be deleted and all devices will immediately lose access.
          </p>
          <div class="flex items-center gap-1.5">
            <Form.button type="button" phx-click="cancel_delete_resource" size="xs">
              Cancel
            </Form.button>
            <Form.button type="button" phx-click="delete_resource" style="danger" size="xs">
              Delete
            </Form.button>
          </div>
        </div>
      </section>
    </div>
    """
  end

  @spec format_filter(map()) :: String.t()
  def format_filter(%{protocol: :icmp}), do: "ICMP: Allowed"

  def format_filter(%{protocol: protocol, ports: []}),
    do: "#{String.upcase("#{protocol}")}: All ports"

  def format_filter(%{protocol: protocol, ports: ports}),
    do: "#{String.upcase("#{protocol}")}: #{Enum.join(ports, ", ")}"

  @spec to_grant_form(Portal.Resource.t()) :: Phoenix.HTML.Form.t()
  def to_grant_form(resource) do
    %Portal.Policy{flow_log_uploads_enabled: resource.type != :internet}
    |> Ecto.Changeset.change()
    |> to_form(as: :policy)
  end

  @spec resource_online?(map(), MapSet.t()) :: boolean()
  def resource_online?(%{site_id: site_id}, online_site_ids) do
    MapSet.member?(online_site_ids, site_id)
  end

  attr :resource, :any, required: true
  attr :online_site_ids, :any, default: %MapSet{}
  attr :pool_member_ids, :list, default: []
  attr :online_ids, :any, default: %MapSet{}
  attr :pool_group_ids, :any, default: nil

  def resource_status_badge(
        %{
          resource: %{
            type: :device_pool,
            device_membership_criteria: %Portal.Resource.DeviceMembershipCriteria{
              provider: :device,
              field: :id,
              op: :in
            }
          }
        } = assigns
      ) do
    online = Enum.count(assigns.pool_member_ids, &MapSet.member?(assigns.online_ids, &1))
    assigns = assign(assigns, online: online, total: length(assigns.pool_member_ids))

    ~H"""
    <Core.status_badge :if={@total == 0} style={:warning}>
      No devices
    </Core.status_badge>
    <Core.status_badge :if={@total > 0} style={if @online > 0, do: :success, else: :neutral}>
      {@online} / {@total} online
    </Core.status_badge>
    """
  end

  def resource_status_badge(%{resource: %{type: :device_pool}} = assigns) do
    assigns =
      if pool_group_missing?(assigns.resource, assigns.pool_group_ids) do
        assign(assigns, style: :warning, label: "Group deleted")
      else
        assign(assigns, style: :neutral, label: pool_kind_label(pool_kind(assigns.resource)))
      end

    ~H"""
    <Core.status_badge style={@style}>
      {@label}
    </Core.status_badge>
    """
  end

  def resource_status_badge(assigns) do
    assigns =
      assign(assigns, :online?, resource_online?(assigns.resource, assigns.online_site_ids))

    ~H"""
    <Core.status_badge style={if @online?, do: :success, else: :neutral}>
      {if @online?, do: "Online", else: "Offline"}
    </Core.status_badge>
    """
  end

  # A pool keeps its rule when the group goes away, so it holds nobody until an admin
  # picks another group. `nil` means the caller did not look the groups up.
  defp pool_group_missing?(_resource, nil), do: false

  defp pool_group_missing?(resource, group_ids) do
    case stored_group_id(resource) do
      nil -> false
      group_id -> not MapSet.member?(group_ids, group_id)
    end
  end

  defp pool_kind_label(:own_devices), do: "My devices"
  defp pool_kind_label(:all_devices), do: "All devices"
  defp pool_kind_label(:actor_group), do: "Group's devices"
  defp pool_kind_label(:listed), do: "Static list"

  defmodule Database do
    import Ecto.Query
    alias Portal.{Device, Resource, Safe}

    @device_identifier_fields ~w[
      firezone_id
      device_serial
      device_uuid
      identifier_for_vendor
      firebase_installation_id
      last_attested_device_serial
      last_attested_device_uuid
      last_attested_mdm_device_id
    ]a

    def get_resource!(id, subject) do
      from(r in Resource, as: :resources)
      |> where([resources: r], r.id == ^id)
      |> Safe.scoped(subject)
      |> Safe.one!()
    end

    # Sites are keyed by (account_id, id); preloading through this query looks them up by
    # their primary key rather than by id alone.
    def account_sites(subject) do
      from(s in Portal.Site, where: s.account_id == ^subject.account.id)
    end

    def list_resources(subject, opts \\ []) do
      from(r in Resource, as: :resources)
      |> Safe.scoped(subject)
      |> Safe.list(Database.ListQuery, opts)
    end

    def all_sites(subject) do
      from(s in Portal.Site, as: :sites)
      |> where([sites: s], s.managed_by != :system)
      |> Safe.scoped(subject)
      |> Safe.all()
    end

    def get_device(device_id, subject) do
      from(d in Device, as: :devices)
      |> where(^Resource.DeviceMembershipCriteria.targets())
      |> where([devices: d], d.id == ^device_id)
      |> Safe.scoped(subject)
      |> Safe.one()
      |> case do
        %Device{} = device ->
          device
          |> List.wrap()
          |> Portal.Devices.put_latest_actor(subject)
          |> Portal.Presence.Devices.preload_presence()
          |> hd()

        other ->
          other
      end
    end

    @device_search_page_size 10
    @recently_seen_days 30

    @type device_search_opts :: [
            page: pos_integer(),
            online_only: boolean(),
            recently_seen: boolean()
          ]
    @type device_search_page :: %{
            devices: [Device.t()],
            reserve: [Device.t()],
            page: pos_integer(),
            page_size: pos_integer(),
            total: non_neg_integer()
          }

    @spec search_devices(
            String.t() | nil,
            Portal.Authentication.Subject.t(),
            [Device.t()],
            device_search_opts()
          ) ::
            device_search_page() | nil
    def search_devices(search_term, subject, selected_devices, opts \\ []) do
      online_only? = Keyword.get(opts, :online_only, false)
      recently_seen? = Keyword.get(opts, :recently_seen, false)

      if search_term in [nil, ""] and not online_only? and not recently_seen? do
        nil
      else
        online_ids = Portal.Presence.Devices.online_ids(subject.account.id)

        query =
          from(d in Device, as: :devices)
          |> where(^Resource.DeviceMembershipCriteria.targets())
          |> where([devices: d], d.id not in ^Enum.map(selected_devices, & &1.id))
          |> filter_device_search(search_term)
          |> filter_online_only(online_only?, online_ids)
          |> filter_recently_seen(recently_seen?, online_ids)

        {devices, page, total} =
          fetch_device_search_page(query, subject, Keyword.get(opts, :page, 1), online_ids)

        {devices, reserve} = Enum.split(devices, @device_search_page_size)

        %{
          devices: devices,
          reserve: reserve,
          page: page,
          page_size: @device_search_page_size,
          total: total
        }
      end
    end

    # A page past the end returns no rows, and so no total to clamp it with. That only happens
    # when the results shrank under a later page, so count separately just for that case.
    defp fetch_device_search_page(query, subject, page, online_ids) do
      page = max(page, 1)

      case fetch_device_search_rows(query, subject, page, online_ids) do
        {[], 0} when page > 1 ->
          total = count_devices(query, subject)
          page = clamp_page(page, total)
          {devices, _total} = fetch_device_search_rows(query, subject, page, online_ids)
          {devices, page, total}

        {devices, total} ->
          {devices, page, total}
      end
    end

    # One scan both pages and counts the matches. The window runs over the ids and sort keys
    # only: carrying whole rows through it spills to disk on large accounts, which made
    # broad searches slower than counting separately. The full rows are joined for just the page.
    defp fetch_device_search_rows(query, subject, page, online_ids) do
      page_query =
        query
        |> where([devices: d], d.account_id == ^subject.account.id)
        |> order_by([devices: d],
          desc: d.id in ^online_ids,
          desc_nulls_last: d.last_seen_at,
          asc: d.id
        )
        # Fetch the next page too: the scan dominates the cost, so the extra rows are nearly free
        # and let the picker backfill the page as devices are added without another query.
        |> limit(^(@device_search_page_size * 2))
        |> offset(^((page - 1) * @device_search_page_size))
        |> select([devices: d], %{
          id: d.id,
          account_id: d.account_id,
          online: d.id in ^online_ids,
          last_seen_at: d.last_seen_at,
          total: over(count(d.id))
        })

      from(d in Device, as: :devices)
      |> join(:inner, [devices: d], p in subquery(page_query),
        on: p.id == d.id and p.account_id == d.account_id,
        as: :page
      )
      |> order_by([page: p], desc: p.online, desc_nulls_last: p.last_seen_at, asc: p.id)
      |> select([devices: d, page: p], {d, p.total})
      |> Safe.scoped(subject)
      |> Safe.all()
      |> case do
        {:error, _} ->
          {[], 0}

        rows ->
          {devices, totals} = Enum.unzip(rows)

          devices =
            devices
            |> Portal.Devices.put_latest_actor(subject)
            |> Enum.map(&%{&1 | online?: &1.id in online_ids})

          {devices, List.first(totals, 0)}
      end
    end

    defp filter_device_search(query, search_term) when search_term in [nil, ""], do: query

    defp filter_device_search(query, search_term),
      do: where(query, ^device_search_filter("%#{search_term}%"))

    defp filter_online_only(query, false, _online_ids), do: query

    defp filter_online_only(query, true, online_ids),
      do: where(query, [devices: d], d.id in ^online_ids)

    defp filter_recently_seen(query, false, _online_ids), do: query

    defp filter_recently_seen(query, true, online_ids) do
      where(
        query,
        [devices: d],
        d.id in ^online_ids or d.last_seen_at > ago(^@recently_seen_days, "day")
      )
    end

    defp count_devices(query, subject) do
      case query |> Safe.scoped(subject) |> Safe.aggregate(:count) do
        {:error, _} -> 0
        count -> count
      end
    end

    defp clamp_page(page, total) do
      last_page = max(div(total + @device_search_page_size - 1, @device_search_page_size), 1)
      page |> max(1) |> min(last_page)
    end

    defp device_search_filter(pattern) do
      dynamic(
        [devices: d],
        ilike(d.name, ^pattern) or
          exists(
            from(da in Portal.DeviceActor,
              join: a in Portal.Actor,
              on: a.account_id == da.account_id and a.id == da.actor_id,
              where:
                da.account_id == parent_as(:devices).account_id and
                  da.device_id == parent_as(:devices).id and
                  (ilike(a.name, ^pattern) or ilike(coalesce(a.email, ""), ^pattern))
            )
          ) or
          ilike(type(d.id, :string), ^pattern) or
          ilike(type(d.ipv4, :string), ^pattern) or
          ilike(type(d.ipv6, :string), ^pattern) or
          ilike(coalesce(d.slug, ""), ^pattern) or
          ^device_identifier_filter(pattern)
      )
    end

    defp device_identifier_filter(pattern) do
      Enum.reduce(@device_identifier_fields, dynamic(false), fn field, dyn ->
        dynamic([devices: d], ^dyn or ilike(coalesce(field(d, ^field), ""), ^pattern))
      end)
    end

    def validate_selected_devices([], _subject), do: {:ok, []}

    def validate_selected_devices(selected_devices, subject) do
      ids =
        selected_devices
        |> Enum.map(& &1.id)
        |> Enum.uniq()

      from(d in Device, as: :devices)
      |> where(^Resource.DeviceMembershipCriteria.targets())
      |> where([devices: d], d.id in ^ids)
      |> Safe.scoped(subject)
      |> Safe.all()
      |> case do
        {:error, _} ->
          {:error, :invalid_devices}

        devices when length(devices) == length(ids) ->
          {:ok, devices}

        _ ->
          {:error, :invalid_devices}
      end
    end
  end

  defmodule Database.ListQuery do
    import Ecto.Query
    import Portal.Repo.Query

    def cursor_fields do
      [
        {:resources, :asc, :name},
        {:resources, :asc, :id}
      ]
    end

    def preloads, do: []

    def filters do
      [
        %Portal.Repo.Filter{
          name: :name_or_address,
          title: "Name or Address",
          type: {:string, :websearch},
          fun: &filter_by_name_fts_or_address/2
        }
      ]
    end

    def filter_by_name_fts_or_address(queryable, name_or_address) do
      {queryable,
       dynamic(
         [resources: resources],
         fulltext_search(resources.name, ^name_or_address) or
           fulltext_search(resources.address, ^name_or_address)
       )}
    end
  end
end
