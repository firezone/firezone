defmodule PortalAPI.Protocol.PskPublicKeyTest do
  use ExUnit.Case, async: true
  alias PortalAPI.Protocol.PskPublicKey

  @key Base.encode64(:binary.copy(<<0xAB>>, 32))

  describe "parse/1" do
    test "accepts a missing key" do
      assert PskPublicKey.parse(nil) == {:ok, nil}
    end

    test "passes a valid key on unchanged" do
      assert byte_size(@key) == 44
      assert PskPublicKey.parse(@key) == {:ok, @key}
    end

    test "rejects keys of the wrong length" do
      assert PskPublicKey.parse(binary_part(@key, 0, 43)) == {:error, :invalid_psk_public_key}
      assert PskPublicKey.parse(@key <> "A") == {:error, :invalid_psk_public_key}
      assert PskPublicKey.parse("") == {:error, :invalid_psk_public_key}
    end

    test "rejects base64 of anything but 32 bytes" do
      short = Base.encode64(:binary.copy(<<1>>, 31))
      long = Base.encode64(:binary.copy(<<1>>, 33))

      assert PskPublicKey.parse(short) == {:error, :invalid_psk_public_key}
      assert PskPublicKey.parse(long) == {:error, :invalid_psk_public_key}
    end

    test "rejects the URL-safe alphabet" do
      key = Base.url_encode64(:binary.copy(<<0xFB, 0xFF>>, 16))
      assert String.contains?(key, ["-", "_"])

      assert PskPublicKey.parse(key) == {:error, :invalid_psk_public_key}
    end

    test "rejects 44 characters that aren't base64" do
      assert PskPublicKey.parse(String.duplicate("!", 44)) == {:error, :invalid_psk_public_key}
    end

    test "rejects anything that isn't a string" do
      for key <- [1, :key, [@key], %{"key" => @key}] do
        assert PskPublicKey.parse(key) == {:error, :invalid_psk_public_key}
      end
    end
  end

  describe "production logs" do
    test "redact both PSK public key fields, including inside a payload" do
      config = Config.Reader.read!("config/prod.exs", env: :prod)
      [{LoggerJSON.Redactors.RedactKeys, keys}] = config[:logger_json][:config][:redactors]

      metadata = %{
        payload: %{"psk_public_key" => @key, "gateway_psk_public_key" => @key, "resource_id" => "id"}
      }

      assert LoggerJSON.Formatter.RedactorEncoder.encode(metadata, [{LoggerJSON.Redactors.RedactKeys, keys}]) ==
               %{
                 payload: %{
                   "psk_public_key" => "[REDACTED]",
                   "gateway_psk_public_key" => "[REDACTED]",
                   "resource_id" => "id"
                 }
               }

      assert "psk_public_key" in config[:phoenix][:filter_parameters]
      assert "gateway_psk_public_key" in config[:phoenix][:filter_parameters]
    end
  end
end
