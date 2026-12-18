defmodule Portal.ComponentRollout do
  @moduledoc """
  The rollout state of a `Portal.ComponentRelease`. A release without one has
  an unpaused rollout that is not released to all.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  @timestamps_opts [type: :utc_datetime_usec]

  schema "component_rollouts" do
    field :component, Ecto.Enum, values: ~w[apple android gui headless gateway]a, primary_key: true
    field :version, :string, primary_key: true
    field :rollout_paused_at, :utc_datetime_usec
    field :rollout_paused_seconds, :integer, default: 0
    field :released_to_all, :boolean, default: false

    timestamps()
  end

  def changeset(%Ecto.Changeset{} = changeset) do
    validate_required(changeset, ~w[component version]a)
  end
end
