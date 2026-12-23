defmodule PortalAPI.DeviceCertificateControllerTest do
  use PortalAPI.ConnCase, async: true

  import Portal.AccountFixtures
  import Portal.ActorFixtures
  import Portal.DeviceFixtures
  import Portal.DeviceTrustFixtures, only: [pki: 0, client_cert: 2]
  import Portal.SiteFixtures
  import Portal.TokenFixtures
  import Portal.TrustAnchorFixtures

  alias Portal.DeviceCA

  @mdm_device_id "5f2e7b7a-9d54-4bd2-9d4f-8f6c2a01f9d3"

  setup do
    %{account: account_fixture()}
  end

  describe "create/2" do
    test "issues a certificate for a Client token", %{conn: conn, account: account} do
      token = client_token_fixture(account: account)
      {point, private_key} = device_key()

      conn = request(conn, encode_token(token), csr(point, private_key))

      assert %{"certificate" => certificate, "ca_certificate" => ca_certificate} =
               json_response(conn, 200)

      {:ok, ca} = DeviceCA.ensure(account.id)
      assert ca_certificate == Portal.Crypto.X509.pem_encode(ca.certificate)

      assert {:ok, _result} =
               :public_key.pkix_path_validation(ca.certificate, [der(certificate)], [])
    end

    test "issues a certificate for a Gateway token", %{conn: conn, account: account} do
      token = gateway_token_fixture(account: account)
      {point, private_key} = device_key()

      conn = request(conn, encode_gateway_token(token), csr(point, private_key))

      assert %{"certificate" => certificate} = json_response(conn, 200)
      {:ok, ca} = DeviceCA.ensure(account.id)

      assert {:ok, _result} =
               :public_key.pkix_path_validation(ca.certificate, [der(certificate)], [])
    end

    test "refuses a missing or invalid token", %{conn: conn} do
      {point, private_key} = device_key()

      assert %{"code" => "missing_token"} =
               conn
               |> post("/device/certificate", %{csr: csr(point, private_key)})
               |> json_response(401)

      assert %{"code" => "invalid_token"} =
               conn |> request("not-a-token", csr(point, private_key)) |> json_response(401)
    end

    test "refuses a CSR that does not prove the key", %{conn: conn, account: account} do
      token = encode_token(client_token_fixture(account: account))
      {point, _private_key} = device_key()
      {_other_point, other_key} = device_key()

      assert %{"code" => "invalid_csr"} =
               conn |> request(token, csr(point, other_key)) |> json_response(400)

      assert %{"code" => "invalid_csr"} = conn |> request(token, "%%%") |> json_response(400)
    end

    test "limits certificates per token", %{conn: conn, account: account} do
      Portal.Config.merge_env_override(PortalAPI.DeviceCertificateController, token_capacity: 1)
      token = encode_token(client_token_fixture(account: account))
      {point, private_key} = device_key()

      assert conn |> request(token, csr(point, private_key)) |> json_response(200)

      conn = request(conn, token, csr(point, private_key))
      assert json_response(conn, 429)
      assert [_retry_after] = get_resp_header(conn, "retry-after")
    end

    test "limits certificates per account", %{conn: conn, account: account} do
      Portal.Config.merge_env_override(PortalAPI.DeviceCertificateController,
        account_capacity: 1,
        account_refill_rate: 1
      )

      {point, private_key} = device_key()
      csr = csr(point, private_key)
      first_token = encode_token(client_token_fixture(account: account))
      second_token = encode_token(client_token_fixture(account: account))

      assert conn |> request(first_token, csr) |> json_response(200)
      assert conn |> request(second_token, csr) |> json_response(429)
    end

    test "a Client key makes a client device that the certificate names", %{
      conn: conn,
      account: account
    } do
      actor = actor_fixture(account: account)
      token = encode_token(client_token_fixture(account: account, actor: actor))
      {point, private_key} = device_key()

      device_id =
        conn
        |> request(token, csr(point, private_key), name: "Laptop")
        |> certificate_device_id(account)

      device = Repo.get_by!(Portal.Device, account_id: account.id, id: device_id)
      assert device.type == :client
      assert device.name == "Laptop"
      assert device.key_hash == DeviceCA.key_hash(point)
      assert is_nil(device.firezone_id)
      assert Repo.get_by!(Portal.DeviceActor, device_id: device_id).actor_id == actor.id

      other_token = encode_token(client_token_fixture(account: account))

      assert conn
             |> request(other_token, csr(point, private_key))
             |> certificate_device_id(account) == device_id
    end

    test "refuses a Client the key of a Gateway", %{conn: conn, account: account} do
      {point, private_key} = device_key()

      gateway_fixture(account: account)
      |> Ecto.Changeset.change(key_hash: DeviceCA.key_hash(point))
      |> Repo.update!()

      token = encode_token(client_token_fixture(account: account))

      assert %{"code" => "device_key_conflict"} =
               conn |> request(token, csr(point, private_key)) |> json_response(409)
    end

    test "a Site token makes a Gateway in its site", %{conn: conn, account: account} do
      site = site_fixture(account: account)
      token = encode_gateway_token(gateway_token_fixture(account: account, site: site))
      {point, private_key} = device_key()

      device_id =
        conn |> request(token, csr(point, private_key)) |> certificate_device_id(account)

      gateway =
        Portal.Device
        |> Repo.get_by!(account_id: account.id, id: device_id)
        |> Repo.preload(:site_device)

      assert gateway.type == :gateway
      assert gateway.site_device.site_id == site.id
      assert gateway.key_hash == DeviceCA.key_hash(point)

      assert conn |> request(token, csr(point, private_key)) |> certificate_device_id(account) ==
               device_id

      other_site_token =
        encode_gateway_token(
          gateway_token_fixture(account: account, site: site_fixture(account: account))
        )

      assert %{"code" => "device_key_conflict"} =
               conn |> request(other_site_token, csr(point, private_key)) |> json_response(409)
    end

    test "a token for one Gateway binds its first key", %{conn: conn, account: account} do
      gateway = gateway_fixture(account: account)
      token = encode_gateway_token(gateway_token_fixture(gateway: gateway))
      {point, private_key} = device_key()

      assert conn |> request(token, csr(point, private_key)) |> certificate_device_id(account) ==
               gateway.id

      assert Repo.get_by!(Portal.Device, id: gateway.id).key_hash == DeviceCA.key_hash(point)

      assert conn |> request(token, csr(point, private_key)) |> certificate_device_id(account) ==
               gateway.id

      {other_point, other_private_key} = device_key()

      assert %{"code" => "device_key_conflict"} =
               conn |> request(token, csr(other_point, other_private_key)) |> json_response(409)
    end

    test "a token for one Gateway does not bind a key while it is connected without one", %{
      conn: conn,
      account: account
    } do
      gateway = gateway_fixture(account: account)
      token = encode_gateway_token(gateway_token_fixture(gateway: gateway))
      :ok = Portal.PG.join(gateway.id)
      {point, private_key} = device_key()

      assert %{"code" => "device_in_use"} =
               conn |> request(token, csr(point, private_key)) |> json_response(409)

      assert is_nil(Repo.get_by!(Portal.Device, id: gateway.id).key_hash)
    end

    test "refuses a new key once the token has enrolled its limit", %{
      conn: conn,
      account: account
    } do
      actor = actor_fixture(account: account, type: :service_account)
      token = client_token_fixture(account: account, actor: actor, enrollment_limit: 1)
      {point, private_key} = device_key()

      device_id =
        conn
        |> request(encode_token(token), csr(point, private_key))
        |> certificate_device_id(account)

      assert Repo.get_by!(Portal.Device, id: device_id).enrolled_token_id == token.id

      {other_point, other_private_key} = device_key()

      assert %{"code" => "enrollment_limit_reached"} =
               conn
               |> request(encode_token(token), csr(other_point, other_private_key))
               |> json_response(409)

      assert conn
             |> request(encode_token(token), csr(point, private_key))
             |> certificate_device_id(account) == device_id
    end

    test "asks the device to wait when the vault is busy", %{conn: conn, account: account} do
      insert_vault_ca(account)
      Portal.Config.put_env_override(:device_ca_key_storage, :azure)

      Portal.Config.put_env_override(
        :device_ca_key_vault_url,
        "https://device-ca.vault.example.test"
      )

      Req.Test.stub(Portal.Azure.ManagedIdentity, fn conn ->
        Req.Test.json(conn, %{"access_token" => "vault-token", "expires_on" => "4102444800"})
      end)

      Req.Test.stub(Portal.Azure.KeyVault, fn conn ->
        conn |> Plug.Conn.put_status(429) |> Req.Test.json(%{"error" => %{"code" => "Throttled"}})
      end)

      {point, private_key} = device_key()

      conn =
        request(
          conn,
          encode_token(client_token_fixture(account: account)),
          csr(point, private_key)
        )

      assert json_response(conn, 429)
      assert get_resp_header(conn, "retry-after") == ["10"]
    end
  end

  describe "create/2 on the mutual-TLS host" do
    setup %{account: account} do
      Portal.Config.put_env_override(:portal, :mtls_external_url, "https://mtls.firezone.test/")
      pki = pki()
      trust_anchor_fixture(account: account, certs: [pki.ca_der])
      actor = actor_fixture(account: account)

      %{
        pki: pki,
        actor: actor,
        token: encode_token(client_token_fixture(account: account, actor: actor))
      }
    end

    test "gives the key to the device of the MDM certificate",
         %{conn: conn, account: account} = context do
      client =
        client_fixture(
          account: account,
          actor: context.actor,
          last_attested_mdm_device_id: @mdm_device_id
        )

      {point, private_key} = device_key()

      conn =
        conn
        |> mtls(client_cert(context.pki, :rsa))
        |> request(context.token, csr(point, private_key))

      assert certificate_device_id(conn, account) == client.id
      assert Repo.get_by!(Portal.Device, id: client.id).key_hash == DeviceCA.key_hash(point)
    end

    test "gives the MDM identity to the device of the key",
         %{conn: conn, account: account} = context do
      {point, private_key} = device_key()

      device_id =
        conn |> request(context.token, csr(point, private_key)) |> certificate_device_id(account)

      assert conn
             |> mtls(client_cert(context.pki, :rsa))
             |> request(context.token, csr(point, private_key))
             |> certificate_device_id(account) == device_id

      device = Repo.get_by!(Portal.Device, id: device_id)
      assert device.last_attested_mdm_device_id == @mdm_device_id
      assert device.last_attested_device_serial == "C02XK1ZGJGH5"
    end

    test "makes one device for a new key and a new MDM certificate",
         %{conn: conn, account: account} = context do
      {point, private_key} = device_key()

      device_id =
        conn
        |> mtls(client_cert(context.pki, :rsa))
        |> request(context.token, csr(point, private_key))
        |> certificate_device_id(account)

      device = Repo.get_by!(Portal.Device, id: device_id)
      assert device.key_hash == DeviceCA.key_hash(point)
      assert device.last_attested_mdm_device_id == @mdm_device_id
    end

    test "refuses an MDM certificate and a key of different devices",
         %{conn: conn, account: account} = context do
      client_fixture(
        account: account,
        actor: context.actor,
        last_attested_mdm_device_id: @mdm_device_id
      )

      {point, private_key} = device_key()
      conn |> request(context.token, csr(point, private_key)) |> certificate_device_id(account)

      assert %{"code" => "device_identity_conflict"} =
               conn
               |> mtls(client_cert(context.pki, :rsa))
               |> request(context.token, csr(point, private_key))
               |> json_response(409)
    end

    test "refuses a certificate that is not trusted", %{conn: conn} = context do
      {point, private_key} = device_key()

      assert %{"code" => "device_untrusted"} =
               conn
               |> mtls(client_cert(context.pki, :untrusted))
               |> request(context.token, csr(point, private_key))
               |> json_response(403)
    end

    test "renews with the device's own certificate", %{conn: conn, account: account} = context do
      {point, private_key} = device_key()
      first = request(conn, context.token, csr(point, private_key))
      device_id = certificate_device_id(first, account)
      %{"certificate" => certificate} = json_response(first, 200)

      assert conn
             |> mtls(der(certificate))
             |> request(context.token, csr(point, private_key))
             |> certificate_device_id(account) == device_id
    end
  end

  defp mtls(conn, der) do
    %{conn | host: "mtls.firezone.test", port: 443}
    |> Plug.Test.put_peer_data(%{address: {127, 0, 0, 1}, port: 443, ssl_cert: der})
  end

  defp request(conn, token, csr, params \\ []) do
    conn
    |> put_req_header("authorization", "Bearer " <> token)
    |> post("/device/certificate", Map.new(params) |> Map.put(:csr, csr))
  end

  defp certificate_device_id(conn, account) do
    %{"certificate" => certificate} = json_response(conn, 200)
    account_uri = "firezone://account-id/#{account.id}"

    assert [^account_uri, "firezone://device-id/" <> device_id] =
             certificate
             |> der()
             |> :public_key.pkix_decode_cert(:otp)
             |> Portal.Crypto.X509.san_uris()

    device_id
  end

  defp der(pem), do: pem |> :public_key.pem_decode() |> hd() |> elem(1)

  # A CA whose key lives in the vault, without asking the vault to create one.
  defp insert_vault_ca(account) do
    {:ok, ca} = DeviceCA.ensure(account.id)

    ca
    |> Ecto.Changeset.change(
      key_id: "https://device-ca.vault.example.test/keys/device-ca-#{account.id}/v1",
      private_key: nil
    )
    |> Repo.update!()
  end

  defp device_key do
    {:ECPrivateKey, _, _, _, point, _} =
      private_key = :public_key.generate_key({:namedCurve, :secp256r1})

    {point, private_key}
  end

  defp csr(point, private_key) do
    info =
      {:CertificationRequestInfo, :v1, {:rdnSequence, []},
       {:CertificationRequestInfo_subjectPKInfo,
        {:CertificationRequestInfo_subjectPKInfo_algorithm, {1, 2, 840, 10_045, 2, 1},
         {:asn1_OPENTYPE,
          :public_key.der_encode(:EcpkParameters, {:namedCurve, {1, 2, 840, 10_045, 3, 1, 7}})}},
        point}, []}

    signature =
      :public_key.sign(
        :public_key.der_encode(:CertificationRequestInfo, info),
        :sha256,
        private_key
      )

    :public_key.der_encode(
      :CertificationRequest,
      {:CertificationRequest, info,
       {:CertificationRequest_signatureAlgorithm, {1, 2, 840, 10_045, 4, 3, 2}, :asn1_NOVALUE},
       signature}
    )
    |> Base.encode64()
  end
end
