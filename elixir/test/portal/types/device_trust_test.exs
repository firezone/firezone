defmodule Portal.Types.DeviceTrustTest do
  use ExUnit.Case, async: true

  alias Portal.Types.DeviceTrust

  test "reads the names and the strings they replace" do
    for {stored, value} <- [
          {"off", :off},
          {"none", :off},
          {"any", :any},
          {"selected", :selected},
          {"organization", :selected}
        ] do
      assert DeviceTrust.load(stored) == {:ok, value}
      assert DeviceTrust.cast(stored) == {:ok, value}
    end

    assert DeviceTrust.load("hardware") == :error
    assert DeviceTrust.cast("hardware") == :error
    assert DeviceTrust.cast(:selected) == {:ok, :selected}
    assert DeviceTrust.cast(:hardware) == :error
  end

  test "writes the names" do
    assert DeviceTrust.dump(:off) == {:ok, "off"}
    assert DeviceTrust.dump(:any) == {:ok, "any"}
    assert DeviceTrust.dump(:selected) == {:ok, "selected"}
    assert DeviceTrust.dump(:hardware) == :error
  end
end
