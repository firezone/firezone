defmodule PortalAPI.Protocol.DevicePsk do
  @moduledoc """
  Which device-derived PSK versions a device implements, and whether the portal allows them.

  A device lists the versions it implements in its `device_psk` connect parameter, for example
  `device_psk=1` or `device_psk=1,2`. The portal turns device mode off for everyone with
  `device_psk_disabled`, and for one released binary with `device_psk_blocked_versions`.
  """

  alias Portal.ComponentVersions
  alias Portal.Device

  @type component :: :gateway | :headless | :gui | :apple | :android

  @typedoc """
  What decides whether a pair uses device mode version 1. Each is true when it allows device mode,
  except `disabled` and the two `blocked` inputs.
  """
  @type inputs :: %{
          disabled: boolean(),
          account_enabled: boolean(),
          initiator_capable: boolean(),
          receiver_capable: boolean(),
          initiator_blocked: boolean(),
          receiver_blocked: boolean(),
          has_key: boolean()
        }

  @type fallback_reason ::
          :disabled
          | :account_disabled
          | :initiator_incapable
          | :receiver_incapable
          | :initiator_blocked
          | :receiver_blocked
          | :missing_key

  @version 1

  @max_value_bytes 64
  @max_entries 8

  @doc """
  Parses the `device_psk` connect parameter into the set of versions it lists.

  Entries that aren't positive integers are ignored. A value over #{@max_value_bytes} bytes, or
  with more than #{@max_entries} entries, counts as no versions at all.
  """
  @spec parse_versions(term()) :: MapSet.t(pos_integer())
  def parse_versions(value) when is_binary(value) and byte_size(value) <= @max_value_bytes do
    entries = String.split(value, ",", trim: true)

    if length(entries) <= @max_entries do
      entries
      |> Enum.flat_map(&parse_version/1)
      |> MapSet.new()
    else
      MapSet.new()
    end
  end

  def parse_versions(_value), do: MapSet.new()

  defp parse_version(entry) do
    case Integer.parse(String.trim(entry)) do
      {version, ""} when version > 0 -> [version]
      _other -> []
    end
  end

  @doc """
  Whether a pair uses device mode (`:device`) or the portal's preshared key (`:portal`).
  """
  @spec mode(inputs()) :: :device | :portal
  def mode(inputs) do
    if fallback_reason(inputs), do: :portal, else: :device
  end

  @doc """
  The first input that keeps a pair from device mode, or `nil` when nothing does.
  """
  @spec fallback_reason(inputs()) :: fallback_reason() | nil
  def fallback_reason(%{} = inputs) do
    cond do
      inputs.disabled != false -> :disabled
      inputs.account_enabled != true -> :account_disabled
      inputs.initiator_capable != true -> :initiator_incapable
      inputs.receiver_capable != true -> :receiver_incapable
      inputs.initiator_blocked != false -> :initiator_blocked
      inputs.receiver_blocked != false -> :receiver_blocked
      inputs.has_key != true -> :missing_key
      true -> nil
    end
  end

  @doc """
  Whether a set of versions from `parse_versions/1` includes the one the portal uses.
  """
  @spec capable?(term()) :: boolean()
  def capable?(%MapSet{} = versions), do: MapSet.member?(versions, @version)
  def capable?(_versions), do: false

  @doc """
  The component a device's version belongs to, as `device_psk_blocked_versions` names it.
  """
  @spec component(Device.t()) :: component()
  def component(%Device{type: :gateway}), do: :gateway
  def component(%Device{} = device), do: ComponentVersions.get_component_type(device)

  @doc """
  Whether `device_psk_blocked_versions` lists this version of this component.

  A device without a version is never blocked here.
  """
  @spec blocked?(atom() | nil, String.t() | nil) :: boolean()
  def blocked?(component, version) when is_atom(component) and not is_nil(component) and is_binary(version) do
    blocked_versions = Portal.Config.get_env(:portal, :device_psk_blocked_versions, %{})

    case Map.get(blocked_versions, Atom.to_string(component)) do
      versions when is_list(versions) -> version in versions
      _other -> false
    end
  end

  def blocked?(_component, _version), do: false

  @doc """
  Whether the emergency switch has turned device mode off for everyone.
  """
  @spec disabled?() :: boolean()
  def disabled?, do: Portal.Config.get_env(:portal, :device_psk_disabled, false) == true

  @doc """
  Whether device mode is on for every account, without the account feature.
  """
  @spec all_accounts?() :: boolean()
  def all_accounts?, do: Portal.Config.get_env(:portal, :device_psk_all_accounts, false) == true
end
