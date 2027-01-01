defmodule Portal.Azure.KeyVaultTest do
  defmodule OptionsAdapter do
    def run(request) do
      send(self(), {:allow_private_ips, request.options[:allow_private_ips]})
      {request, Req.Response.new(status: 404)}
    end
  end

  use Portal.DataCase, async: true
  import ExUnit.CaptureLog
  import Plug.Conn

  alias Portal.Azure.KeyVault

  @vault "https://customer-keys.vault.example.test"
  @elsewhere "https://elsewhere.vault.example.test"

  setup do
    Req.Test.stub(Portal.Azure.ManagedIdentity, fn conn ->
      Req.Test.json(conn, %{"access_token" => "vault-token", "expires_on" => "4102444800"})
    end)

    :ok
  end

  defp record(conn) do
    {:ok, body, conn} = read_body(conn)
    send(self(), {conn.method, conn.request_path, (body == "" && %{}) || JSON.decode!(body)})
    conn
  end

  describe "create_key/3" do
    test "makes a key that cannot be exported and returns the vault's description of it" do
      test_pid = self()

      Req.Test.stub(KeyVault, fn conn ->
        {:ok, body, conn} = read_body(conn)

        send(
          test_pid,
          {conn.method, conn.request_path, JSON.decode!(body),
           get_req_header(conn, "authorization")}
        )

        Req.Test.json(conn, %{"key" => %{"kid" => "#{@vault}/keys/a/v1", "n" => "bW9k"}})
      end)

      spec = %{kty: "RSA", key_size: 2048, key_ops: ["sign"], tags: %{owner: "x"}}

      assert {:ok, %{"kid" => "#{@vault}/keys/a/v1", "n" => "bW9k"}} ==
               KeyVault.create_key(@vault, "a", spec)

      assert_receive {"POST", "/keys/a/create", body, ["Bearer vault-token"]}
      assert %{"kty" => "RSA", "key_size" => 2048, "key_ops" => ["sign"]} = body
      assert body["attributes"] == %{"exportable" => false}
      assert body["tags"] == %{"owner" => "x"}
    end

    test "accepts a vault address with a trailing slash" do
      Req.Test.stub(KeyVault, fn conn ->
        assert conn.request_path == "/keys/a/create"
        Req.Test.json(conn, %{"key" => %{"kid" => "#{@vault}/keys/a/v1"}})
      end)

      assert {:ok, _key} = KeyVault.create_key(@vault <> "/", "a", %{kty: "RSA"})
    end

    test "reports an unavailable vault" do
      Req.Test.stub(KeyVault, &send_resp(&1, 500, "{}"))

      log =
        capture_log(fn ->
          assert {:error, :unavailable} = KeyVault.create_key(@vault, "a", %{kty: "RSA"})
        end)

      assert log =~ "Key Vault request failed"
    end

    test "has no vault to call when none is set" do
      Req.Test.stub(KeyVault, fn _conn -> flunk("there is no vault to call") end)

      assert {:error, :not_configured} = KeyVault.create_key(nil, "a", %{kty: "RSA"})
      assert {:error, :not_configured} = KeyVault.sign(nil, "#{@vault}/keys/a/v1", "RS256", "d")
      assert KeyVault.key_name(nil, "#{@vault}/keys/a/v1") == nil
    end
  end

  describe "get_key/2" do
    test "reads a key" do
      key_id = "#{@vault}/keys/a/v1"

      Req.Test.stub(KeyVault, fn conn ->
        assert conn.method == "GET"
        Req.Test.json(conn, %{"key" => %{"kid" => key_id, "n" => "bW9k", "e" => "AQAB"}})
      end)

      assert {:ok, %{"n" => "bW9k", "e" => "AQAB"}} = KeyVault.get_key(@vault, key_id)
    end

    test "refuses a key outside the vault" do
      assert {:error, :key_outside_vault} = KeyVault.get_key(@vault, "#{@elsewhere}/keys/a/v1")
    end
  end

  describe "sign/4" do
    test "has the vault sign the digest and returns the raw signature" do
      key_id = "#{@vault}/keys/a/v1"

      Req.Test.stub(KeyVault, fn conn ->
        record(conn)
        Req.Test.json(conn, %{"value" => Base.url_encode64("signature", padding: false)})
      end)

      assert {:ok, "signature"} = KeyVault.sign(@vault, key_id, "ES384", "digest")

      assert_receive {"POST", "/keys/a/v1/sign", body}
      assert body["alg"] == "ES384"
      assert body["value"] == Base.url_encode64("digest", padding: false)
    end

    test "never sends the token outside the vault" do
      Req.Test.stub(KeyVault, fn _conn -> flunk("unexpected request") end)

      assert {:error, :key_outside_vault} =
               KeyVault.sign(@vault, "#{@elsewhere}/keys/a/v1", "RS256", "d")
    end

    test "tells a throttled signature apart from an outage, without an error log" do
      key_id = "#{@vault}/keys/a/v1"
      test_pid = self()
      Portal.Config.merge_env_override(KeyVault, req_opts: [retry: :transient])

      Req.Test.stub(KeyVault, fn conn ->
        send(test_pid, :sign_request)
        send_resp(conn, 429, "{}")
      end)

      log =
        capture_log(fn ->
          assert {:error, :throttled} = KeyVault.sign(@vault, key_id, "RS256", "d")
        end)

      assert_received :sign_request
      refute_received :sign_request
      refute log =~ "Key Vault request failed"

      Req.Test.stub(KeyVault, &send_resp(&1, 503, "{}"))

      capture_log(fn ->
        assert {:error, :unavailable} = KeyVault.sign(@vault, key_id, "RS256", "d")
      end)
    end

    test "signs again at once when the pooled connection was already closed" do
      test_pid = self()
      Portal.Config.merge_env_override(KeyVault, req_opts: [retry: :transient])

      Req.Test.expect(KeyVault, fn conn ->
        send(test_pid, :sign_request)
        Req.Test.transport_error(conn, :closed)
      end)

      Req.Test.expect(KeyVault, fn conn ->
        send(test_pid, :sign_request)
        Req.Test.json(conn, %{"value" => Base.url_encode64("signature", padding: false)})
      end)

      assert {:ok, "signature"} = KeyVault.sign(@vault, "#{@vault}/keys/a/v1", "RS256", "d")
      assert_received :sign_request
      assert_received :sign_request
      refute_received :sign_request
    end

    test "rejects a signature that is not base64" do
      Req.Test.stub(KeyVault, &Req.Test.json(&1, %{"value" => "!!"}))

      assert {:error, :bad_signature} = KeyVault.sign(@vault, "#{@vault}/keys/a/v1", "RS256", "d")
    end
  end

  describe "key_name/2" do
    test "reads the name from the key or from one of its versions" do
      assert KeyVault.key_name(@vault, "#{@vault}/keys/okta-x") == "okta-x"
      assert KeyVault.key_name(@vault, "#{@vault}/keys/okta-x/v1") == "okta-x"
    end

    test "is nil for a key outside the vault" do
      assert KeyVault.key_name(@vault, "#{@elsewhere}/keys/okta-x/v1") == nil
    end
  end

  describe "list_keys/2" do
    test "follows the pages and keeps only keys with the prefix" do
      Req.Test.stub(KeyVault, fn conn ->
        conn = fetch_query_params(conn)

        case conn.query_params["page"] do
          nil ->
            Req.Test.json(conn, %{
              "value" => [
                %{"kid" => "#{@vault}/keys/okta-a", "attributes" => %{"created" => 100}},
                %{"kid" => "#{@vault}/keys/other-b", "attributes" => %{"created" => 101}}
              ],
              "nextLink" => "#{@vault}/keys?api-version=7.4&page=2"
            })

          "2" ->
            assert conn.query_params["api-version"] == "7.4"

            Req.Test.json(conn, %{
              "value" => [
                %{
                  "kid" => "#{@vault}/keys/okta-c",
                  "attributes" => %{"created" => 102, "enabled" => false}
                }
              ]
            })
        end
      end)

      assert {:ok, keys} = KeyVault.list_keys(@vault, "okta-")

      assert keys == [
               %{key_id: "#{@vault}/keys/okta-a", name: "okta-a", created: 100, enabled: true},
               %{key_id: "#{@vault}/keys/okta-c", name: "okta-c", created: 102, enabled: false}
             ]
    end

    test "does not follow a next page outside the vault" do
      Req.Test.stub(KeyVault, fn conn ->
        Req.Test.json(conn, %{"value" => [], "nextLink" => "#{@elsewhere}/keys"})
      end)

      capture_log(fn -> assert {:error, :unavailable} = KeyVault.list_keys(@vault, "okta-") end)
    end

    test "reports an unavailable vault" do
      Req.Test.stub(KeyVault, &send_resp(&1, 500, "{}"))

      capture_log(fn -> assert {:error, :unavailable} = KeyVault.list_keys(@vault, "okta-") end)
    end
  end

  describe "list_versions/2" do
    test "lists the versions of a key" do
      Req.Test.stub(KeyVault, fn conn ->
        assert conn.request_path == "/keys/okta-a/versions"

        Req.Test.json(conn, %{
          "value" => [
            %{"kid" => "#{@vault}/keys/okta-a/v1", "attributes" => %{"created" => 1}},
            %{
              "kid" => "#{@vault}/keys/okta-a/v2",
              "attributes" => %{"created" => 2, "enabled" => false}
            }
          ]
        })
      end)

      assert {:ok, [%{key_id: v1, enabled: true}, %{key_id: v2, enabled: false}]} =
               KeyVault.list_versions(@vault, "okta-a")

      assert v1 == "#{@vault}/keys/okta-a/v1"
      assert v2 == "#{@vault}/keys/okta-a/v2"
    end
  end

  describe "disable_key/2" do
    test "disables one version of a key" do
      Req.Test.stub(KeyVault, fn conn ->
        record(conn)
        Req.Test.json(conn, %{})
      end)

      assert :ok = KeyVault.disable_key(@vault, "#{@vault}/keys/okta-a/v1")
      assert_received {"PATCH", "/keys/okta-a/v1", %{"attributes" => %{"enabled" => false}}}
    end

    test "refuses a key outside the vault" do
      assert {:error, :key_outside_vault} =
               KeyVault.disable_key(@vault, "#{@elsewhere}/keys/okta-x/v1")
    end
  end

  describe "delete_key/2" do
    test "deletes a key with all its versions" do
      Req.Test.stub(KeyVault, fn conn ->
        record(conn)
        send_resp(conn, 200, "{}")
      end)

      assert :ok = KeyVault.delete_key(@vault, "okta-a")
      assert_received {"DELETE", "/keys/okta-a", _body}
    end

    test "treats a key that is gone as deleted" do
      Req.Test.stub(KeyVault, &send_resp(&1, 404, "{}"))

      assert :ok = KeyVault.delete_key(@vault, "okta-a")
    end

    test "reports a vault that fails" do
      Req.Test.stub(KeyVault, &send_resp(&1, 500, "{}"))

      capture_log(fn -> assert {:error, :unavailable} = KeyVault.delete_key(@vault, "okta-a") end)
    end
  end

  test "reaches the vault at a private address" do
    Portal.Config.delete_env_override(:portal, KeyVault, [:req_opts, :plug])
    Portal.Config.merge_env_override(KeyVault, req_opts: [adapter: __MODULE__.OptionsAdapter])

    assert :ok = KeyVault.delete_key(@vault, "okta-a")
    assert_received {:allow_private_ips, true}
  end
end
