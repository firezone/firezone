defmodule Portal.Changes.Hooks.ComponentReleases do
  @behaviour Portal.Changes.Hooks
  alias Portal.TableCache

  @impl true
  def on_insert(_lsn, _data), do: TableCache.invalidate("component_releases")

  @impl true
  def on_update(_lsn, _old_data, _data), do: TableCache.invalidate("component_releases")

  @impl true
  def on_delete(_lsn, _old_data), do: TableCache.invalidate("component_releases")
end
