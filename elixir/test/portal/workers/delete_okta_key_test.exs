defmodule Portal.Workers.DeleteOktaKeyTest do
  use Portal.DataCase, async: true
  use Oban.Testing, repo: Portal.Repo
  import Plug.Conn

  alias Portal.Workers.DeleteOktaKey

  @vault_url "https://customer-keys.vault.example.test"

  setup do
    Portal.Config.put_env_override(:customer_key_vault_url, @vault_url)

    Req.Test.stub(Portal.Azure.ManagedIdentity, fn conn ->
      Req.Test.json(conn, %{"access_token" => "vault-token", "expires_on" => "4102444800"})
    end)
  end

  test "deletes the vault key" do
    test_pid = self()

    Req.Test.stub(Portal.Okta.KeyVault, fn conn ->
      send(test_pid, {conn.method, conn.request_path})
      send_resp(conn, 200, "{}")
    end)

    assert :ok = perform_job(DeleteOktaKey, %{key_id: "#{@vault_url}/keys/okta-x/v1"})
    assert_receive {"DELETE", "/keys/okta-x"}
  end

  test "does not queue the same key twice" do
    key_id = "#{@vault_url}/keys/okta-x/v1"

    assert {:ok, %{id: id}} = DeleteOktaKey.insert(key_id)
    assert {:ok, %{id: ^id}} = DeleteOktaKey.insert(key_id)
  end
end
