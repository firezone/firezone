defprotocol Portal.Cache.Cacheable do
  @type uuid_binary :: <<_::128>>

  @doc "Converts a Portal struct to its cache representation."
  def to_cache(struct)
end

defimpl Portal.Cache.Cacheable, for: Portal.Site do
  def to_cache(%Portal.Site{} = site) do
    %Portal.Cache.Cacheable.Site{
      id: Ecto.UUID.dump!(site.id),
      name: site.name
    }
  end
end

defimpl Portal.Cache.Cacheable, for: Portal.Resource do
  def to_cache(%Portal.Resource{} = resource) do
    site =
      if is_struct(resource.site, Portal.Site) do
        Portal.Cache.Cacheable.to_cache(resource.site)
      else
        nil
      end

    %Portal.Cache.Cacheable.Resource{
      id: Ecto.UUID.dump!(resource.id),
      type: resource.type,
      device_membership_criteria: resource.device_membership_criteria,
      name: resource.name,
      address: resource.address,
      address_description: resource.address_description,
      ip_stack: resource.ip_stack,
      filters: Enum.map(resource.filters, &Map.from_struct/1),
      site: site,
      updated_at: resource.updated_at
    }
  end
end

defimpl Portal.Cache.Cacheable, for: Portal.Policy do
  def to_cache(%Portal.Policy{} = policy) do
    %Portal.Cache.Cacheable.Policy{
      id: Ecto.UUID.dump!(policy.id),
      resource_id: Ecto.UUID.dump!(policy.resource_id),
      # group_id is nullable for orphaned policies (before IdP group reconciliation).
      group_id: dump_uuid_or_nil(policy.group_id),
      conditions: Enum.map(policy.conditions, &Map.from_struct/1),
      postures: policy.postures,
      flow_log_uploads_enabled: policy.flow_log_uploads_enabled,
      device_trust: policy.device_trust,
      trust_anchor_ids: policy.trust_anchor_ids,
      updated_at: policy.updated_at
    }
  end

  defp dump_uuid_or_nil(nil), do: nil
  defp dump_uuid_or_nil(uuid), do: Ecto.UUID.dump!(uuid)
end
