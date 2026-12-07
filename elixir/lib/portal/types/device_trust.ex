defmodule Portal.Types.DeviceTrust do
  @moduledoc """
  A policy's device trust: `:off`, `:any` or `:selected`.

  Rows store the names. A node still running an older release can write the strings they
  replace (`none` for `:off`, `organization` for `:selected`), so those are read too.
  """

  use Ecto.Type

  @type t :: :off | :any | :selected

  @values [:off, :any, :selected]

  def type, do: :string

  def cast(value) when value in @values, do: {:ok, value}
  def cast(value) when is_binary(value), do: load(value)
  def cast(_value), do: :error

  def load(value) when value in ["off", "none"], do: {:ok, :off}
  def load("any"), do: {:ok, :any}
  def load(value) when value in ["selected", "organization"], do: {:ok, :selected}
  def load(_value), do: :error

  def dump(:off), do: {:ok, "off"}
  def dump(:any), do: {:ok, "any"}
  def dump(:selected), do: {:ok, "selected"}
  def dump(_value), do: :error
end
