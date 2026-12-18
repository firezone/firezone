defmodule Portal.Crypto do
  alias Portal.Device

  @user_friendly_alphabet "abcdefghijkmnopqrstuvwxyz123456789"
  @user_friendly_alphabet_size byte_size(@user_friendly_alphabet)
  @user_friendly_byte_limit div(256, @user_friendly_alphabet_size) * @user_friendly_alphabet_size

  @doc """
  Generates a WireGuard pre-shared key for a client-gateway or client-to-client pair.
  A distinct salt prefix is used for each pair type to avoid key reuse.
  """
  def psk(
        %Device{type: :client, id: client_a_id, psk_base: client_a_psk_base},
        client_a_pubkey,
        %Device{type: :client, id: client_b_id, psk_base: client_b_psk_base},
        client_b_pubkey
      )
      when not (is_nil(client_a_id) or is_nil(client_a_pubkey) or is_nil(client_a_psk_base) or
                  is_nil(client_b_id) or is_nil(client_b_pubkey) or is_nil(client_b_psk_base)) do
    salt =
      "WG_PSK_CC|CA_ID:#{client_a_id}|CB_ID:#{client_b_id}|CA_PK:#{client_a_pubkey}|CB_PK:#{client_b_pubkey}"

    derive_psk(client_a_psk_base <> client_b_psk_base, salt)
  end

  def psk(
        %Device{type: :client, id: client_id, psk_base: client_psk_base},
        client_pubkey,
        %Device{type: :gateway, id: gateway_id, psk_base: gateway_psk_base},
        gateway_pubkey
      )
      when not (is_nil(client_id) or is_nil(client_pubkey) or is_nil(client_psk_base) or
                  is_nil(gateway_id) or is_nil(gateway_pubkey) or is_nil(gateway_psk_base)) do
    salt =
      "WG_PSK|C_ID:#{client_id}|G_ID:#{gateway_id}|C_PK:#{client_pubkey}|G_PK:#{gateway_pubkey}"

    derive_psk(client_psk_base <> gateway_psk_base, salt)
  end

  # PBKDF2 is overkill since inputs are high entropy, but still better than maintaining our own HKDF implementation.
  defp derive_psk(secret_bytes, salt) do
    :crypto.pbkdf2_hmac(:sha256, secret_bytes, salt, 1, 32)
    |> Base.encode64()
  end

  @doc """
  The X25519 key pair the portal uses on behalf of a device that doesn't derive preshared keys
  itself, so its peers that do can still derive one with it.

  It is keyed by the device's secret `psk_base` and changes with its WireGuard public key, like the
  device's own key pair would. Returns the secret key and the base64-encoded public key.
  """
  @spec psk_stand_in_key_pair(binary(), String.t()) :: {binary(), String.t()}
  def psk_stand_in_key_pair(psk_base, wg_public_key) when is_binary(psk_base) do
    secret =
      :crypto.mac(
        :hmac,
        :sha256,
        psk_base,
        "firezone-psk-stand-in-v1" <> Base.decode64!(wg_public_key)
      )

    {public, _secret} = :crypto.generate_key(:ecdh, :x25519, secret)

    {secret, Base.encode64(public)}
  end

  @doc """
  Derives the WireGuard preshared key exactly like a device does: HKDF-SHA256 over the X25519
  shared secret, bound to both WireGuard and both PSK public keys, ordered by WireGuard public key.

  This is version 1 of the derivation, which released devices implement. It must not change.
  """
  @spec device_psk(binary(), String.t(), String.t(), String.t()) :: {:ok, String.t()} | :error
  def device_psk(own_secret, own_wg_public_key, peer_wg_public_key, peer_psk_public_key) do
    {own_psk_public_key, _secret} = :crypto.generate_key(:ecdh, :x25519, own_secret)

    with {:ok, own_wg} <- decode_key(own_wg_public_key),
         {:ok, peer_wg} <- decode_key(peer_wg_public_key),
         {:ok, peer_dh} <- decode_key(peer_psk_public_key),
         true <- own_wg != peer_wg,
         {:ok, shared} <- x25519(own_secret, peer_dh) do
      info =
        if own_wg < peer_wg,
          do: own_wg <> peer_wg <> own_psk_public_key <> peer_dh,
          else: peer_wg <> own_wg <> peer_dh <> own_psk_public_key

      prk = :crypto.mac(:hmac, :sha256, "firezone-wg-psk-dh-v1", shared)
      psk = :crypto.mac(:hmac, :sha256, prk, info <> <<1>>)

      {:ok, Base.encode64(psk)}
    else
      _other -> :error
    end
  end

  defp decode_key(key) when is_binary(key) do
    case Base.decode64(key) do
      {:ok, <<_::binary-size(32)>> = bytes} -> {:ok, bytes}
      _other -> :error
    end
  end

  defp decode_key(_key), do: :error

  # A small-order public key gives an all-zero shared secret.
  defp x25519(secret, public) do
    case :crypto.compute_key(:ecdh, public, secret, :x25519) do
      <<0::256>> -> :error
      shared -> {:ok, shared}
    end
  rescue
    _error -> :error
  end

  def random_token(length \\ 16, opts \\ []) do
    generator = Keyword.get(opts, :generator, :binary)
    default_encoder = if generator == :numeric, do: :raw, else: :url_encode64
    encoder = Keyword.get(opts, :encoder, default_encoder)

    generate_random_token(length, generator)
    |> encode_random_token(length, encoder)
  end

  defp generate_random_token(bytes, :binary) do
    :crypto.strong_rand_bytes(bytes)
  end

  defp generate_random_token(length, :numeric) do
    max = Integer.pow(10, length)
    n = :crypto.strong_rand_range(max)
    :io_lib.format("~#{length}..0B", [n]) |> List.to_string()
  end

  defp encode_random_token(binary, _length, :raw) do
    binary
  end

  defp encode_random_token(binary, _length, :url_encode64) do
    Base.url_encode64(binary, padding: false)
  end

  defp encode_random_token(binary, _length, :base64) do
    Base.encode64(binary)
  end

  defp encode_random_token(binary, _length, :hex32) do
    Base.hex_encode32(binary)
  end

  defp encode_random_token(binary, length, :user_friendly) do
    encode_user_friendly(binary, length, [])
  end

  defp encode_user_friendly(_binary, 0, acc), do: IO.iodata_to_binary(acc)

  defp encode_user_friendly(<<>>, remaining, acc),
    do: encode_user_friendly(:crypto.strong_rand_bytes(remaining), remaining, acc)

  # Drop bytes past the last full multiple of the alphabet size so every symbol is equally likely.
  defp encode_user_friendly(<<byte, rest::binary>>, remaining, acc)
       when byte < @user_friendly_byte_limit do
    symbol = :binary.part(@user_friendly_alphabet, rem(byte, @user_friendly_alphabet_size), 1)
    encode_user_friendly(rest, remaining - 1, [acc, symbol])
  end

  defp encode_user_friendly(<<_byte, rest::binary>>, remaining, acc),
    do: encode_user_friendly(rest, remaining, acc)

  def hash(:argon2, value) when byte_size(value) > 0 do
    Argon2.hash_pwd_salt(value)
  end

  def hash(algo, value) when byte_size(value) > 0 do
    :crypto.hash(algo, value)
    |> Base.encode16()
    |> String.downcase()
  end

  @doc """
  Compares two secret and hash in a constant-time avoiding timing attacks.
  """
  def equal?(:argon2, secret, hash) when is_nil(secret) or is_nil(hash),
    do: Argon2.no_user_verify()

  def equal?(:argon2, secret, hash) when secret == "" or hash == "",
    do: Argon2.no_user_verify()

  def equal?(:argon2, secret, hash),
    do: Argon2.verify_pass(secret, hash)

  def equal?(algo, secret, hash) when is_nil(secret) or is_nil(hash),
    do: Plug.Crypto.secure_compare(hash(algo, "a"), "b")

  def equal?(algo, secret, hash) when secret == "" or hash == "",
    do: Plug.Crypto.secure_compare(hash(algo, "a"), "b")

  def equal?(algo, secret, hash),
    do: Plug.Crypto.secure_compare(hash(algo, secret), hash)
end
