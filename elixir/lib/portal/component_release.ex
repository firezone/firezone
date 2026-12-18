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
          rollout_started_at: DateTime.t() | nil,
          rollout_paused_at: DateTime.t() | nil
        }

  schema "component_releases" do
    field :component, Ecto.Enum, values: ~w[apple android gui headless gateway]a, primary_key: true
    field :version, :string, primary_key: true
    field :available_since, :utc_datetime_usec
    field :rollout_started_at, :utc_datetime_usec, virtual: true
    field :rollout_paused_at, :utc_datetime_usec, virtual: true

    timestamps()
  end

  def changeset(%Ecto.Changeset{} = changeset) do
    validate_required(changeset, ~w[component version available_since]a)
  end
end
