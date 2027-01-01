defmodule Portal.TableCacheTest do
  use ExUnit.Case, async: true

  alias Portal.TableCache

  setup do
    Portal.Config.put_env_override(:portal, TableCache, enabled: true)
    id = System.unique_integer([:positive])
    name = Module.concat(__MODULE__, "Cache#{id}")
    table = "table_cache_test_#{id}"
    start_supervised!({TableCache, name: name, table: table})
    %{name: name, table: table}
  end

  defp loader(value) do
    test = self()

    fn ->
      send(test, :loaded)
      value
    end
  end

  test "loads on the first read and keeps the value", %{name: name} do
    assert TableCache.get(name, loader(:first)) == :first
    assert_received :loaded

    assert TableCache.get(name, loader(:second)) == :first
    refute_received :loaded
  end

  test "loads again after the table changes", %{name: name, table: table} do
    assert TableCache.get(name, loader(:first)) == :first
    assert_received :loaded

    :ok = TableCache.invalidate(table)
    :sys.get_state(name)

    assert TableCache.get(name, loader(:second)) == :second
    assert_received :loaded
  end

  test "keeps the value when another table changes", %{name: name} do
    assert TableCache.get(name, loader(:first)) == :first

    :ok = TableCache.invalidate("another_table")
    :sys.get_state(name)

    assert TableCache.get(name, loader(:second)) == :first
  end

  test "loads in the caller and keeps nothing when disabled", %{name: name} do
    Portal.Config.put_env_override(:portal, TableCache, enabled: false)

    assert TableCache.get(name, fn -> self() end) == self()
    assert TableCache.get(name, loader(:second)) == :second
  end
end
