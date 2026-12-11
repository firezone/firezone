defmodule PortalAPI.Gateway.Views.Client do
  alias Portal.Device

  @doc """
  Renders the client a gateway authorizes. `secret` is the portal's preshared key, or
  `{:psk_public_key, key}` in device mode, where the gateway derives the preshared key itself.
  """
  @spec render(Device.t(), String.t(), String.t() | {:psk_public_key, String.t()}, String.t()) :: map()
  def render(%Device{} = client, public_key, secret, user_agent) do
    {os_name, os_version, client_version} = parse_user_agent(user_agent)

    %{
      id: client.id,
      public_key: public_key,
      ipv4: client.ipv4,
      ipv6: client.ipv6,
      version: client_version,
      device_serial: client.device_serial,
      device_os_name: os_name,
      device_os_version: os_version,
      device_uuid: client.device_uuid,
      firebase_installation_id: client.firebase_installation_id,
      identifier_for_vendor: client.identifier_for_vendor
    }
    |> Map.merge(secret_fields(secret))
  end

  defp secret_fields({:psk_public_key, psk_public_key}), do: %{psk_public_key: psk_public_key}
  defp secret_fields(preshared_key), do: %{preshared_key: preshared_key}

  # The OS name can have spaces, hence split the user-agent step by step.
  # Expected format: "OS/version connlib/version ..."
  def parse_user_agent(user_agent) do
    with [os_name, rest] when rest != "" <- String.split(user_agent, "/", parts: 2),
         [os_version, rest] when rest != "" <- String.split(rest, " ", parts: 2),
         [_, rest] when rest != "" <- String.split(rest, "/", parts: 2) do
      [client_version | _] = String.split(rest, " ", parts: 2)
      {os_name, os_version, client_version}
    else
      _ -> {user_agent, nil, nil}
    end
  end

  # DEPRECATED IN 1.4
  def render_legacy(%Device{} = client, public_key, client_payload, preshared_key) do
    %{
      id: client.id,
      payload: client_payload,
      peer: %{
        persistent_keepalive: 25,
        public_key: public_key,
        preshared_key: preshared_key,
        ipv4: client.ipv4,
        ipv6: client.ipv6
      }
    }
  end
end
