defmodule Portal.Workers.MoveOktaKeyToVaultTest do
  use Portal.DataCase, async: true
  use Oban.Testing, repo: Portal.Repo
  import ExUnit.CaptureLog
  import Plug.Conn
  import Portal.OktaDirectoryFixtures

  alias Portal.Okta
  alias Portal.Workers.{DeleteOktaKey, MoveOktaKeyToVault}

  @vault_url "https://okta-keys.vault.example.test"

  setup do
    Portal.Config.put_env_override(:okta_key_storage, :azure)
    Portal.Config.put_env_override(:okta_key_vault_url, @vault_url)

    Req.Test.stub(Portal.Azure.ManagedIdentity, fn conn ->
      Req.Test.json(conn, %{"access_token" => "vault-token", "expires_on" => "4102444800"})
    end)

    jwk = JOSE.JWK.generate_key({:rsa, 2048})
    {_, map} = JOSE.JWK.to_map(jwk)
    directory = okta_directory_fixture(private_key_jwk: map)

    %{directory: directory, jwk: jwk}
  end

  # A vault that holds the imported key and signs with it.
  defp vault_with_key(directory, signing_key) do
    key_id = "#{@vault_url}/keys/okta-#{directory.id}/v1"

    Req.Test.stub(Okta.KeyVault, fn conn ->
      {:ok, body, conn} = read_body(conn)
      body = JSON.decode!(body)

      case conn.method do
        "PUT" ->
          Req.Test.json(conn, %{"key" => %{"kid" => key_id}})

        "POST" ->
          digest = Base.url_decode64!(body["value"], padding: false)
          {_meta, private_key} = JOSE.JWK.to_key(signing_key)
          signature = :public_key.sign({:digest, digest}, :sha256, private_key)

          Req.Test.json(conn, %{
            "kid" => key_id,
            "value" => Base.url_encode64(signature, padding: false)
          })
      end
    end)

    key_id
  end

  test "moves the key and keeps the database copy", %{directory: directory, jwk: jwk} do
    key_id = vault_with_key(directory, jwk)

    assert :ok = perform_job(MoveOktaKeyToVault, %{directory_id: directory.id})

    moved = Repo.get!(Okta.Directory, directory.id)
    assert moved.key_id == key_id
    assert moved.private_key_jwk == directory.private_key_jwk
  end

  test "does not switch to a vault key that signs differently", %{directory: directory} do
    vault_with_key(directory, JOSE.JWK.generate_key({:rsa, 2048}))

    assert {:error, :signature_mismatch} =
             perform_job(MoveOktaKeyToVault, %{directory_id: directory.id})

    assert Repo.get!(Okta.Directory, directory.id).key_id == nil
  end

  test "leaves the directory on its database key when the import fails", %{directory: directory} do
    Req.Test.stub(Okta.KeyVault, &send_resp(&1, 500, "{}"))

    capture_log(fn ->
      assert {:error, :unavailable} =
               perform_job(MoveOktaKeyToVault, %{directory_id: directory.id})
    end)

    assert Repo.get!(Okta.Directory, directory.id).key_id == nil
  end

  test "ignores a directory that is already moved or gone", %{directory: directory} do
    moved = okta_directory_fixture(key_id: "#{@vault_url}/keys/okta-x/v1")

    assert :ok = perform_job(MoveOktaKeyToVault, %{directory_id: moved.id})
    assert :ok = perform_job(MoveOktaKeyToVault, %{directory_id: Ecto.UUID.generate()})
    assert Repo.get!(Okta.Directory, directory.id).key_id == nil
  end

  test "cancels when keys are not kept in the vault", %{directory: directory} do
    Portal.Config.put_env_override(:okta_key_storage, :db)

    assert {:cancel, _reason} = perform_job(MoveOktaKeyToVault, %{directory_id: directory.id})
  end

  test "backfill queues only the directories whose key is still in the database", %{
    directory: directory
  } do
    okta_directory_fixture(key_id: "#{@vault_url}/keys/okta-x/v1")

    assert MoveOktaKeyToVault.backfill() >= 1
    assert_enqueued(worker: MoveOktaKeyToVault, args: %{directory_id: directory.id})
    refute_enqueued(worker: MoveOktaKeyToVault, args: %{directory_id: Ecto.UUID.generate()})
  end

  test "deletes the key of a deleted directory" do
    Req.Test.stub(Okta.KeyVault, &send_resp(&1, 404, "{}"))

    assert :ok = perform_job(DeleteOktaKey, %{directory_id: Ecto.UUID.generate()})
  end
end
