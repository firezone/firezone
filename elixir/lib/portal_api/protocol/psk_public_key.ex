defmodule PortalAPI.Protocol.PskPublicKey do
  @moduledoc """
  A device's public key for deriving WireGuard preshared keys. The portal only passes it on.

  The key is standard base64 with padding: 44 characters that decode to 32 bytes. The portal
  passes on the exact string the device sent. It can't tell whether the key is a small-order
  point; the devices check that.
  """

  @spec parse(term()) :: {:ok, String.t() | nil} | {:error, :invalid_psk_public_key}
  def parse(nil), do: {:ok, nil}

  def parse(key) when is_binary(key) and byte_size(key) == 44 do
    case Base.decode64(key) do
      {:ok, <<_::binary-size(32)>>} -> {:ok, key}
      _other -> {:error, :invalid_psk_public_key}
    end
  end

  def parse(_key), do: {:error, :invalid_psk_public_key}
end
