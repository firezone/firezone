defmodule Portal.Okta.KeyVaultTest do
  use Portal.DataCase, async: true
  import ExUnit.CaptureLog
  import Plug.Conn

  alias Portal.Okta.KeyVault

  @vault_url "https://customer-keys.vault.example.test"

  setup do
    Portal.Config.put_env_override(:customer_key_vault_url, @vault_url)

    Req.Test.stub(Portal.Azure.ManagedIdentity, fn conn ->
      Req.Test.json(conn, %{"access_token" => "vault-token", "expires_on" => "4102444800"})
    end)

    %{directory_id: Ecto.UUID.generate()}
  end

  describe "enabled?/0" do
    test "is true only when new keys are made in the vault" do
      Portal.Config.put_env_override(:okta_key_storage, :azure)
      assert KeyVault.enabled?()

      Portal.Config.put_env_override(:okta_key_storage, :db)
      refute KeyVault.enabled?()
    end
  end

  describe "create_key/1" do
    test "makes a sign-only RSA key in the vault and returns only its public half", %{
      directory_id: directory_id
    } do
      test_pid = self()
      key_id = "#{@vault_url}/keys/okta-#{directory_id}/v1"
      {_, %{"n" => n, "e" => e}} = {:rsa, 2048} |> JOSE.JWK.generate_key() |> JOSE.JWK.to_map()

      Req.Test.stub(KeyVault, fn conn ->
        {:ok, body, conn} = read_body(conn)
        send(test_pid, {conn.method, conn.request_path, JSON.decode!(body)})
        Req.Test.json(conn, %{"key" => %{"kid" => key_id, "kty" => "RSA", "n" => n, "e" => e}})
      end)

      assert {:ok, %{key_id: ^key_id, public_jwk: public_jwk}} = KeyVault.create_key(directory_id)

      assert_receive {"POST", path, body}
      assert path == "/keys/okta-#{directory_id}/create"
      assert %{"kty" => "RSA", "key_size" => 2048, "key_ops" => ["sign"]} = body
      assert body["attributes"] == %{"exportable" => false}

      assert public_jwk == %{
               "kty" => "RSA",
               "alg" => "RS256",
               "use" => "sig",
               "kid" => Portal.Crypto.JWK.thumbprint(n, e),
               "n" => n,
               "e" => e
             }
    end

    test "reports an unavailable vault", %{directory_id: directory_id} do
      Req.Test.stub(KeyVault, &send_resp(&1, 500, "{}"))

      capture_log(fn ->
        assert {:error, :unavailable} = KeyVault.create_key(directory_id)
      end)
    end
  end

  describe "fetch_public_jwk/1" do
    test "reads the public half of a key", %{directory_id: directory_id} do
      key_id = "#{@vault_url}/keys/okta-#{directory_id}/v1"

      Req.Test.stub(KeyVault, fn conn ->
        assert conn.method == "GET"
        Req.Test.json(conn, %{"key" => %{"kid" => key_id, "n" => "bW9k", "e" => "AQAB"}})
      end)

      assert {:ok, %{"kty" => "RSA", "n" => "bW9k", "e" => "AQAB", "kid" => kid}} =
               KeyVault.fetch_public_jwk(key_id)

      assert kid == Portal.Crypto.JWK.thumbprint("bW9k", "AQAB")
    end

    test "refuses a key outside the vault" do
      assert {:error, :key_outside_vault} =
               KeyVault.fetch_public_jwk("https://elsewhere.vault.example.test/keys/okta-x/v1")
    end
  end

  describe "sign/2" do
    test "has the vault sign the SHA-256 digest and returns the raw signature", %{
      directory_id: directory_id
    } do
      test_pid = self()
      key_id = "#{@vault_url}/keys/okta-#{directory_id}/v1"

      Req.Test.stub(KeyVault, fn conn ->
        {:ok, body, conn} = read_body(conn)
        send(test_pid, {conn.method, conn.request_path, JSON.decode!(body)})

        Req.Test.json(conn, %{
          "kid" => key_id,
          "value" => Base.url_encode64("signature", padding: false)
        })
      end)

      assert {:ok, "signature"} = KeyVault.sign(key_id, "header.claims")

      assert_receive {"POST", path, body}
      assert path == "/keys/okta-#{directory_id}/v1/sign"
      assert body["alg"] == "RS256"

      assert body["value"] ==
               Base.url_encode64(:crypto.hash(:sha256, "header.claims"), padding: false)
    end

    test "refuses a key outside the vault" do
      assert {:error, :key_outside_vault} =
               KeyVault.sign("https://elsewhere.vault.example.test/keys/okta-x/v1", "input")
    end

    test "tells a throttled signature apart from an outage", %{directory_id: directory_id} do
      key_id = "#{@vault_url}/keys/okta-#{directory_id}/v1"

      Req.Test.stub(KeyVault, &send_resp(&1, 429, "{}"))
      assert {:error, :throttled} = KeyVault.sign(key_id, "input")

      Req.Test.stub(KeyVault, &send_resp(&1, 503, "{}"))

      capture_log(fn ->
        assert {:error, :unavailable} = KeyVault.sign(key_id, "input")
      end)
    end
  end

  describe "delete_key/1" do
    test "deletes the key with all its versions, whatever its name", %{directory_id: directory_id} do
      test_pid = self()
      key_id = "#{@vault_url}/keys/imported-by-hand-#{directory_id}/v1"

      Req.Test.stub(KeyVault, fn conn ->
        send(test_pid, {conn.method, conn.request_path})
        send_resp(conn, 200, "{}")
      end)

      assert :ok = KeyVault.delete_key(key_id)
      assert_receive {"DELETE", path}
      assert path == "/keys/imported-by-hand-#{directory_id}"
    end

    test "treats a missing key as deleted", %{directory_id: directory_id} do
      Req.Test.stub(KeyVault, &send_resp(&1, 404, "{}"))

      assert :ok = KeyVault.delete_key("#{@vault_url}/keys/okta-#{directory_id}/v1")
    end

    test "refuses a key outside the vault" do
      assert {:error, :key_outside_vault} =
               KeyVault.delete_key("https://elsewhere.vault.example.test/keys/okta-x/v1")
    end

    test "reports a failed delete", %{directory_id: directory_id} do
      Req.Test.stub(KeyVault, &send_resp(&1, 500, "{}"))

      capture_log(fn ->
        assert {:error, :unavailable} =
                 KeyVault.delete_key("#{@vault_url}/keys/okta-#{directory_id}/v1")
      end)
    end
  end
end
