defmodule Portal.Cache.Cacheable.Policy do
  defstruct [
    :id,
    :resource_id,
    :group_id,
    :conditions,
    :postures,
    :flow_log_uploads_enabled,
    :device_trust,
    :trust_anchor_ids,
    :updated_at
  ]

  @type condition :: %{
          property:
            :remote_ip_location_region
            | :remote_ip
            | :provider_id
            | :current_utc_datetime
            | :client_verified,
          operator:
            :contains
            | :does_not_contain
            | :is_in
            | :is_not_in
            | :is_in_day_of_week_time_ranges
            | :is_in_cidr
            | :is_not_in_cidr
            | :is,
          values: [String.t()]
        }

  @type t :: %__MODULE__{
          id: Portal.Cache.Cacheable.uuid_binary(),
          resource_id: Portal.Cache.Cacheable.uuid_binary(),
          group_id: Portal.Cache.Cacheable.uuid_binary() | nil,
          conditions: [condition()],
          postures: Portal.Policies.Postures.t() | nil,
          flow_log_uploads_enabled: boolean(),
          device_trust: :off | :any | :selected,
          trust_anchor_ids: [Ecto.UUID.t()],
          updated_at: DateTime.t()
        }
end
