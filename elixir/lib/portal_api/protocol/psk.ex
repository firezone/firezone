defmodule PortalAPI.Protocol.Psk do
  @moduledoc """
  The WireGuard preshared key of a pair of devices.

  A device that derives preshared keys itself (see `PortalAPI.Protocol.Authorizations.derives_psk?/1`)
  sends its PSK public key and gets its peer's. For a device that doesn't, its own connection plays
  its side with a stand-in key pair and hands it the derived preshared key instead, so the portal
  never learns the key of a pair where both derive. A pair where neither derives uses
  `Portal.Crypto.psk/4`.

  A stand-in is bound to the WireGuard public key its device connected with. Only the device's own
  connection knows that key for certain, and it is the one the peer is told.
  """
  alias Portal.{Crypto, Device}
  require Logger

  @doc """
  The PSK fields of the initiator's request. `initiator_psk_public_key` is `nil` unless the
  initiator derives.

    * `initiator_derives_psk`: whether `psk_public_key` is the initiator's own.
    * `psk_public_key`: the initiator's, or its stand-in's, for a receiver that derives.
    * `preshared_key`: for a receiver that doesn't derive, of an initiator that doesn't either.
      If the initiator derives, the receiver's connection derives it, see `receiver_stand_in/2`.
  """
  @spec request(Device.t(), String.t() | nil, struct(), String.t()) :: map()
  def request(%Device{}, initiator_psk_public_key, %Device{}, _receiver_public_key)
      when is_binary(initiator_psk_public_key) do
    %{initiator_derives_psk: true, psk_public_key: initiator_psk_public_key, preshared_key: nil}
  end

  def request(%Device{} = initiator, nil, %Device{} = receiver, receiver_public_key) do
    {_stand_in, stand_in_public} =
      Crypto.psk_stand_in_key_pair(initiator.psk_base, initiator.public_key)

    %{
      initiator_derives_psk: false,
      psk_public_key: stand_in_public,
      preshared_key: Crypto.psk(initiator, initiator.public_key, receiver, receiver_public_key)
    }
  end

  @doc """
  The preshared key for a receiver that doesn't derive, and the PSK public key of its stand-in if
  the initiator derives. `receiver` is the device of the receiver's own connection.
  """
  @spec receiver_stand_in(Device.t(), map()) :: {String.t() | nil, String.t() | nil}
  def receiver_stand_in(%Device{} = receiver, %{initiator_derives_psk: true} = request) do
    {stand_in, stand_in_public} =
      Crypto.psk_stand_in_key_pair(receiver.psk_base, receiver.public_key)

    preshared_key =
      derive(
        stand_in,
        receiver.public_key,
        request.initiator.public_key,
        request.psk_public_key,
        fn ->
          Base.encode64(:crypto.strong_rand_bytes(32))
        end
      )

    {preshared_key, stand_in_public}
  end

  def receiver_stand_in(%Device{}, request), do: {request.preshared_key, nil}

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
        {stand_in, _public} =
          Crypto.psk_stand_in_key_pair(initiator.psk_base, initiator.public_key)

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
