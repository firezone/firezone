defmodule Portal.ComponentRelease do
  @moduledoc """
  A published release of a Firezone component.

  The rollout fields are read from its `Portal.ComponentRollout`.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  @timestamps_opts [type: :utc_datetime_usec]

  @type component :: :apple | :android | :gui | :headless | :gateway
  @type t :: %__MODULE__{
          component: component(),
          version: String.t(),
          available_since: DateTime.t(),
          rollout_paused_at: DateTime.t() | nil,
          rollout_paused_seconds: non_neg_integer(),
          released_to_all: boolean()
        }

  schema "component_releases" do
    field :component, Ecto.Enum, values: ~w[apple android gui headless gateway]a, primary_key: true
    field :version, :string, primary_key: true
    field :available_since, :utc_datetime_usec
    field :rollout_paused_at, :utc_datetime_usec, virtual: true
    field :rollout_paused_seconds, :integer, virtual: true, default: 0
    field :released_to_all, :boolean, virtual: true, default: false

    timestamps()
  end

  def changeset(%Ecto.Changeset{} = changeset) do
    validate_required(changeset, ~w[component version available_since]a)
  end
end
