defmodule PortalAPI.Protocol.Psk do
  @moduledoc """
  The WireGuard preshared key of a pair of devices.

  A device that derives preshared keys itself (see `PortalAPI.Protocol.Authorizations.derives_psk?/1`)
  sends its PSK public key and gets its peer's. For a device that doesn't, the portal plays its
  side with a stand-in key pair and hands it the derived preshared key instead, so the portal never
  learns the key of a pair where both derive. A pair where neither derives uses
  `Portal.Crypto.psk/4`.
  """
  alias Portal.{Crypto, Device}
  require Logger

  @doc """
  The PSK fields of the initiator's request. `initiator_psk_public_key` is `nil` unless the
  initiator derives.

    * `psk_public_key`: the initiator's, or its stand-in's, for a receiver that derives.
    * `preshared_key`: for a receiver that doesn't derive.
    * `receiver_stand_in_psk_public_key`: for an initiator that derives, if the receiver doesn't.
  """
  @spec request(Device.t(), String.t() | nil, %Device{psk_base: binary()}, String.t()) :: map()
  def request(%Device{} = initiator, initiator_psk_public_key, %Device{} = receiver, receiver_public_key)
      when is_binary(initiator_psk_public_key) do
    {stand_in, stand_in_public} = Crypto.psk_stand_in_key_pair(receiver.psk_base, receiver_public_key)

    preshared_key =
      derive(stand_in, receiver_public_key, initiator.public_key, initiator_psk_public_key, fn ->
        Crypto.psk(initiator, initiator.public_key, receiver, receiver_public_key)
      end)

    %{
      psk_public_key: initiator_psk_public_key,
      preshared_key: preshared_key,
      receiver_stand_in_psk_public_key: stand_in_public
    }
  end

  def request(%Device{} = initiator, nil, %Device{} = receiver, receiver_public_key) do
    {_stand_in, stand_in_public} = Crypto.psk_stand_in_key_pair(initiator.psk_base, initiator.public_key)

    %{
      psk_public_key: stand_in_public,
      preshared_key: Crypto.psk(initiator, initiator.public_key, receiver, receiver_public_key),
      receiver_stand_in_psk_public_key: nil
    }
  end

  @doc """
  The receiver's PSK public key for an initiator that derives. `reply` carries the receiver's own
  key if it derives.
  """
  @spec receiver_psk_public_key(map(), String.t()) :: String.t()
  def receiver_psk_public_key(reply, receiver_stand_in_psk_public_key),
    do: Map.get(reply, :psk_public_key) || receiver_stand_in_psk_public_key

  @doc """
  The preshared key for an initiator that doesn't derive. `preshared_key` is the one for a receiver
  that doesn't derive either; `reply` carries the receiver's PSK public key if it does.
  """
  @spec initiator_preshared_key(Device.t(), map(), String.t() | nil) :: String.t() | nil
  def initiator_preshared_key(%Device{} = initiator, reply, preshared_key) do
    case Map.get(reply, :psk_public_key) do
      nil ->
        preshared_key

      receiver_psk_public_key ->
        {stand_in, _public} = Crypto.psk_stand_in_key_pair(initiator.psk_base, initiator.public_key)

        derive(stand_in, initiator.public_key, reply.public_key, receiver_psk_public_key, fn ->
          preshared_key
        end)
    end
  end

  # A peer key the derivation rejects fails the peer's own derivation too, so any key will do.
  defp derive(stand_in, own_public_key, peer_public_key, peer_psk_public_key, fallback) do
    case Crypto.device_psk(stand_in, own_public_key, peer_public_key, peer_psk_public_key) do
      {:ok, preshared_key} ->
        preshared_key

      :error ->
        Logger.warning("Failed to derive a preshared key from a PSK public key")
        fallback.()
    end
  end
end
