defmodule Portal.Workers.SweepOktaKeysTest do
  use Portal.DataCase, async: true
  use Oban.Testing, repo: Portal.Repo
  import ExUnit.CaptureLog
  import Plug.Conn
  import Portal.OktaDirectoryFixtures

  alias Portal.Workers.SweepOktaKeys

  @vault_url "https://customer-keys.vault.example.test"
  @day 24 * 60 * 60

  setup do
    Portal.Config.put_env_override(:customer_key_vault_url, @vault_url)

    Req.Test.stub(Portal.Azure.ManagedIdentity, fn conn ->
      Req.Test.json(conn, %{"access_token" => "vault-token", "expires_on" => "4102444800"})
    end)

    %{now: System.system_time(:second)}
  end

  defp key(name, created), do: %{name: name, created: created}

  # A vault holding `keys`, with the versions of each key in `versions`. Reports every write.
  defp vault(keys, versions \\ %{}) do
    test_pid = self()

    Req.Test.stub(Portal.Azure.KeyVault, fn conn ->
      case {conn.method, conn.request_path} do
        {"GET", "/keys"} ->
          Req.Test.json(conn, %{
            "value" =>
              for(
                k <- keys,
                do: %{
                  "kid" => "#{@vault_url}/keys/#{k.name}",
                  "attributes" => %{"created" => k.created}
                }
              )
          })

        {"GET", "/keys/" <> rest} ->
          name = String.replace_suffix(rest, "/versions", "")

          Req.Test.json(conn, %{
            "value" =>
              for(
                {version, created, enabled} <- Map.get(versions, name, []),
                do: %{
                  "kid" => "#{@vault_url}/keys/#{name}/#{version}",
                  "attributes" => %{"created" => created, "enabled" => enabled}
                }
              )
          })

        {method, path} when method in ["DELETE", "PATCH"] ->
          send(test_pid, {method, path})
          send_resp(conn, 200, "{}")
      end
    end)
  end

  defp key_id(directory_id, version \\ "v1"),
    do: "#{@vault_url}/keys/okta-#{directory_id}/#{version}"

  test "deletes a key that no directory uses once it is a day old", %{now: now} do
    vault([key("okta-gone", now - 2 * @day), key("okta-unsaved", now - 3600)])

    assert :ok = perform_job(SweepOktaKeys, %{})

    assert_received {"DELETE", "/keys/okta-gone"}
    refute_received {"DELETE", "/keys/okta-unsaved"}
  end

  test "keeps the key of a directory", %{now: now} do
    directory = okta_directory_fixture(key_id: nil)
    directory |> Ecto.Changeset.change(key_id: key_id(directory.id)) |> Repo.update!()
    vault([key("okta-#{directory.id}", now - 30 * @day)])

    assert :ok = perform_job(SweepOktaKeys, %{})

    refute_received {"DELETE", _path}
  end

  test "leaves keys of other features alone", %{now: now} do
    vault([key("device-ca-x", now - 30 * @day), key("something", now - 30 * @day)])

    assert :ok = perform_job(SweepOktaKeys, %{})

    refute_received {"DELETE", _path}
  end

  test "disables old versions that a directory no longer uses", %{now: now} do
    directory = okta_directory_fixture(key_id: nil)
    name = "okta-#{directory.id}"
    directory |> Ecto.Changeset.change(key_id: key_id(directory.id, "v3")) |> Repo.update!()

    vault([key(name, now - 30 * @day)], %{
      name => [
        {"v1", now - 30 * @day, true},
        {"v2", now - 10 * @day, false},
        {"v3", now - 10 * @day, true},
        {"v4", now - 3600, true}
      ]
    })

    assert :ok = perform_job(SweepOktaKeys, %{})

    assert_received {"PATCH", path}
    assert path == "/keys/#{name}/v1"
    refute_received {"PATCH", _other}
    refute_received {"DELETE", _path}
  end

  test "deletes nothing when most keys would go", %{now: now} do
    keys = for n <- 1..7, do: key("okta-gone-#{n}", now - 2 * @day)
    vault([key("okta-kept", now - 2 * @day) | keys])
    directory = okta_directory_fixture(key_id: nil)

    directory
    |> Ecto.Changeset.change(key_id: "#{@vault_url}/keys/okta-kept/v1")
    |> Repo.update!()

    capture_log(fn ->
      assert {:error, :too_many_keys_to_delete} = perform_job(SweepOktaKeys, %{})
    end)

    refute_received {"DELETE", _path}
  end

  test "deletes nothing when the vault cannot be read" do
    Req.Test.stub(Portal.Azure.KeyVault, &send_resp(&1, 500, "{}"))

    capture_log(fn -> assert {:error, :unavailable} = perform_job(SweepOktaKeys, %{}) end)
  end

  test "does nothing without a vault" do
    Portal.Config.put_env_override(:customer_key_vault_url, nil)
    Req.Test.stub(Portal.Azure.KeyVault, fn _conn -> flunk("there is no vault to call") end)

    assert :ok = perform_job(SweepOktaKeys, %{})
  end
end
