defmodule Portal.Okta.KeyVaultTest do
  use Portal.DataCase, async: true
  import ExUnit.CaptureLog
  import Plug.Conn

  alias Portal.Okta.KeyVault

  @vault_url "https://okta-keys.vault.example.test"

  setup do
    Portal.Config.put_env_override(:okta_key_storage, :azure)
    Portal.Config.put_env_override(:okta_key_vault_url, @vault_url)

    Req.Test.stub(Portal.Azure.ManagedIdentity, fn conn ->
      Req.Test.json(conn, %{"access_token" => "vault-token", "expires_on" => "4102444800"})
    end)

    {_, jwk} = {:rsa, 2048} |> JOSE.JWK.generate_key() |> JOSE.JWK.to_map()
    %{jwk: jwk, directory_id: Ecto.UUID.generate()}
  end

  describe "enabled?/0" do
    test "is true only when keys are kept in the vault" do
      assert KeyVault.enabled?()

      Portal.Config.put_env_override(:okta_key_storage, :db)
      refute KeyVault.enabled?()
    end
  end

  describe "import_key/2" do
    test "imports the private key as a sign-only key and returns its id", %{
      jwk: jwk,
      directory_id: directory_id
    } do
      test_pid = self()
      key_id = "#{@vault_url}/keys/okta-#{directory_id}/v1"

      Req.Test.stub(KeyVault, fn conn ->
        {:ok, body, conn} = read_body(conn)

        send(
          test_pid,
          {conn.method, conn.request_path, JSON.decode!(body),
           get_req_header(conn, "authorization")}
        )

        Req.Test.json(conn, %{"key" => %{"kid" => key_id}})
      end)

      assert {:ok, ^key_id} = KeyVault.import_key(directory_id, jwk)

      assert_receive {"PUT", path, body, ["Bearer vault-token"]}
      assert path == "/keys/okta-#{directory_id}"
      assert body["key"]["key_ops"] == ["sign"]
      assert body["key"]["n"] == jwk["n"]
      assert body["key"]["d"] == jwk["d"]
      assert body["tags"] == %{"directory_id" => directory_id}
    end

    test "does not send a key that has no private part", %{jwk: jwk, directory_id: directory_id} do
      public = Map.take(jwk, ["kty", "n", "e"])

      assert {:error, :incomplete_key} = KeyVault.import_key(directory_id, public)
    end

    test "reports an unavailable vault", %{jwk: jwk, directory_id: directory_id} do
      Req.Test.stub(KeyVault, &send_resp(&1, 500, ~s({"error":{"code":"Boom"}})))

      log =
        capture_log(fn ->
          assert {:error, :unavailable} = KeyVault.import_key(directory_id, jwk)
        end)

      assert log =~ "Okta Key Vault request failed"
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
    test "treats a missing key as deleted", %{directory_id: directory_id} do
      test_pid = self()

      Req.Test.stub(KeyVault, fn conn ->
        send(test_pid, {conn.method, conn.request_path})
        send_resp(conn, 404, "{}")
      end)

      assert :ok = KeyVault.delete_key(directory_id)
      assert_receive {"DELETE", path}
      assert path == "/keys/okta-#{directory_id}"
    end

    test "reports a failed delete", %{directory_id: directory_id} do
      Req.Test.stub(KeyVault, &send_resp(&1, 500, "{}"))

      capture_log(fn ->
        assert {:error, :unavailable} = KeyVault.delete_key(directory_id)
      end)
    end
  end
end
