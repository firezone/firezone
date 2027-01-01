defmodule Portal.Actor.Preferences do
  use Ecto.Schema
  import Ecto.Changeset

  @start_page_values [:sites, :resources, :groups, :policies, :devices, :actors]

  # Where the actor is with the getting started guide:
  #
  #   * `nil`: never offered it, as for every actor that existed before it
  #   * `:pending`: sign up set it; the guide opens by itself
  #   * `:closed`: closed the guide before picking a goal; it stays in the sidebar
  #   * `:device_mesh` / `:remote_access`: the goal they picked
  #   * `:dismissed` / `:completed`: chose to explore alone, or finished; it's gone
  @getting_started_values [
    :pending,
    :closed,
    :device_mesh,
    :remote_access,
    :dismissed,
    :completed
  ]

  @sensitive_change_notifications [
    :trust_anchors,
    :auth_providers,
    :directories,
    :account_slug,
    :dns_settings,
    :api_tokens,
    :service_account_tokens,
    :gateway_tokens,
    :policies,
    :admins,
    :admin_sign_in
  ]

  @notifications [
                   :outdated_gateways,
                   :seat_limit_warnings,
                   :product_announcements,
                   :product_feedback_requests
                 ] ++ @sensitive_change_notifications
  @default_channels [:email]

  @type t :: %__MODULE__{}
  @type sensitive_change_notification ::
          :trust_anchors
          | :auth_providers
          | :directories
          | :account_slug
          | :dns_settings
          | :api_tokens
          | :service_account_tokens
          | :gateway_tokens
          | :policies
          | :admins
          | :admin_sign_in
  @type notification ::
          :outdated_gateways
          | :seat_limit_warnings
          | :product_announcements
          | :product_feedback_requests
          | sensitive_change_notification()
  @type channel :: :email

  @primary_key false
  embedded_schema do
    field :start_page, Ecto.Enum, values: @start_page_values, default: :sites
    field :getting_started, Ecto.Enum, values: @getting_started_values

    # What the "reach a remote network" guide created, so it can pick up where it
    # left off: the Resource, and the Gateway pre-created for its install command.
    field :getting_started_resource_id, :binary_id
    field :getting_started_gateway_id, :binary_id

    # The channels each notification is sent on. `nil` means the actor never
    # chose, so the defaults apply; `[]` means it is turned off.
    embeds_one :notifications, Notifications, primary_key: false, on_replace: :update do
      field :outdated_gateways, {:array, Ecto.Enum}, values: [:email]
      field :seat_limit_warnings, {:array, Ecto.Enum}, values: [:email]
      field :product_announcements, {:array, Ecto.Enum}, values: [:email]
      field :product_feedback_requests, {:array, Ecto.Enum}, values: [:email]

      field :trust_anchors, {:array, Ecto.Enum}, values: [:email]
      field :auth_providers, {:array, Ecto.Enum}, values: [:email]
      field :directories, {:array, Ecto.Enum}, values: [:email]
      field :account_slug, {:array, Ecto.Enum}, values: [:email]
      field :dns_settings, {:array, Ecto.Enum}, values: [:email]
      field :api_tokens, {:array, Ecto.Enum}, values: [:email]
      field :service_account_tokens, {:array, Ecto.Enum}, values: [:email]
      field :gateway_tokens, {:array, Ecto.Enum}, values: [:email]
      field :policies, {:array, Ecto.Enum}, values: [:email]
      field :admins, {:array, Ecto.Enum}, values: [:email]
      field :admin_sign_in, {:array, Ecto.Enum}, values: [:email]
    end
  end

  @spec start_page_values() :: [atom()]
  def start_page_values, do: @start_page_values

  @spec notifications() :: [notification()]
  def notifications, do: @notifications

  @doc "The notifications sent when an admin makes a change that needs a recent sign-in."
  @spec sensitive_change_notifications() :: [sensitive_change_notification()]
  def sensitive_change_notifications, do: @sensitive_change_notifications

  @doc """
  The channels a notification is sent on for these preferences, with the
  defaults for a notification the actor never chose.
  """
  @spec channels(t() | nil, notification()) :: [channel()]
  def channels(
        %__MODULE__{notifications: %__MODULE__.Notifications{} = notifications},
        notification
      )
      when notification in @notifications do
    Map.fetch!(notifications, notification) || @default_channels
  end

  def channels(_preferences, notification) when notification in @notifications,
    do: @default_channels

  @spec changeset(struct() | nil, map()) :: Ecto.Changeset.t()
  def changeset(preferences \\ %__MODULE__{}, attrs) do
    (preferences || %__MODULE__{})
    |> cast(attrs, [:start_page])
    |> validate_inclusion(:start_page, @start_page_values)
  end

  @spec getting_started_changeset(struct() | nil, map()) :: Ecto.Changeset.t()
  def getting_started_changeset(preferences \\ %__MODULE__{}, attrs) do
    (preferences || %__MODULE__{})
    |> cast(attrs, [:getting_started, :getting_started_resource_id, :getting_started_gateway_id])
    |> validate_required([:getting_started])
  end
end
