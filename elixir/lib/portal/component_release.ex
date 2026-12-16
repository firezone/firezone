defmodule Portal.ComponentRelease do
  @moduledoc """
  The current release of a Firezone component on one distribution channel, i.e.
  the way a Client or Gateway was installed.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  @timestamps_opts [type: :utc_datetime_usec]

  @channels ~w[apple_app_store macos_standalone android_play_store windows linux_apt linux_package headless gateway]a
  @components ~w[apple android gui headless gateway]a

  @type channel ::
          :apple_app_store
          | :macos_standalone
          | :android_play_store
          | :windows
          | :linux_apt
          | :linux_package
          | :headless
          | :gateway
  @type component :: :apple | :android | :gui | :headless | :gateway
  @type t :: %__MODULE__{
          channel: channel(),
          component: component(),
          version: String.t(),
          available_since: DateTime.t()
        }

  schema "component_releases" do
    field :channel, Ecto.Enum, values: @channels, primary_key: true
    field :component, Ecto.Enum, values: @components
    field :version, :string
    field :available_since, :utc_datetime_usec

    timestamps()
  end

  def changeset(%Ecto.Changeset{} = changeset) do
    validate_required(changeset, ~w[channel component version available_since]a)
  end

  @doc "The channels each component is distributed through."
  @spec channels() :: %{component() => [channel()]}
  def channels do
    %{
      apple: [:apple_app_store, :macos_standalone],
      android: [:android_play_store],
      gui: [:windows, :linux_apt, :linux_package],
      headless: [:headless],
      gateway: [:gateway]
    }
  end
end
