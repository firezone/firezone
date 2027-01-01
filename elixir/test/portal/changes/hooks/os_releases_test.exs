defmodule Portal.Changes.Hooks.OSReleasesTest do
  use ExUnit.Case, async: true

  import Portal.Changes.Hooks.OSReleases

  setup do
    :ok = Portal.PubSub.subscribe("table_cache:os_releases")
  end

  test "invalidates the cache on insert" do
    assert :ok = on_insert(1, %{})
    assert_receive :invalidate
  end

  test "invalidates the cache on update" do
    assert :ok = on_update(2, %{}, %{})
    assert_receive :invalidate
  end

  test "invalidates the cache on delete" do
    assert :ok = on_delete(3, %{})
    assert_receive :invalidate
  end
end
