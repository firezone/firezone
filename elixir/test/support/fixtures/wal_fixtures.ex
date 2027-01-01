defmodule Portal.WALFixtures do
  @moduledoc false

  # A WAL row: every column under a string key.
  def wal(row) do
    row
    |> Map.from_struct()
    |> Map.drop([:__meta__])
    |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
  end
end
