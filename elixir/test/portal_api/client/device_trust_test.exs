defmodule PortalAPI.Client.DeviceTrustTest do
  use Portal.DataCase, async: true
  use Oban.Testing, repo: Portal.Repo

  import Portal.RevocationFixtures
  import Portal.AccountFixtures
  import Portal.SubjectFixtures
  import Portal.TrustAnchorFixtures
  import Portal.DeviceTrustFixtures

  alias PortalAPI.Client.DeviceTrust
  alias Portal.Crypto.X509

  @attestation_url "https://mtls.firezone.test:4443/"
  @attestation_host "mtls.firezone.test"
  @attestation_port 4443

  describe "attest/2 when there is nothing to attest" do
    setup do
      account = account_fixture()
      subject = subject_fixture(account: account)
      pki = pki()

      %{account: account, subject: subject, pki: pki}
    end

    test "does not attest when no attestation host is configured", %{
      account: account,
      subject: subject,
      pki: pki
    } do
      trust_anchor_fixture(account: account, certs: [pki.ca_der])

      assert DeviceTrust.attest(connect_info(leaf(pki, :rsa)), subject) ==
               {:error, :not_attestation_host}
    end

    test "reports no anchors when the account has none uploaded", %{
      subject: subject,
      pki: pki
    } do
      configure_attestation_host()

      assert DeviceTrust.attest(connect_info(leaf(pki, :rsa)), subject) ==
               {:error, :no_trust_anchors}
    end
  end

  describe "attest/2" do
    setup do
      configure_attestation_host()
      start_revocation_endpoint_queue()

      account = account_fixture()
      pki = pki()
      trust_anchor_fixture(account: account, certs: [pki.ca_der])
      subject = subject_fixture(account: account)

      %{account: account, pki: pki, subject: subject}
    end

    test "verifies an RSA leaf and extracts typed identifiers", %{pki: pki, subject: subject} do
      assert {:ok, verified} = DeviceTrust.attest(connect_info(leaf(pki, :rsa)), subject)
      assert verified.identifiers.last_attested_device_serial == "C02XK1ZGJGH5"

      assert verified.identifiers.last_attested_device_uuid ==
               "7a461ff9-0be2-64a9-a418-539d9a21827b"

      assert verified.identifiers.last_attested_mdm_device_id ==
               "5f2e7b7a-9d54-4bd2-9d4f-8f6c2a01f9d3"

      assert is_binary(verified.last_attested_cert_fingerprint)
      assert is_binary(verified.last_attested_cert_serial)
    end

    test "finds the device row another actor's connect wrote", %{
      account: account,
      pki: pki,
      subject: subject
    } do
      {:ok, attested} = DeviceTrust.attest(connect_info(leaf(pki, :rsa)), subject)

      existing =
        Portal.DeviceFixtures.client_fixture(
          account: account,
          actor: Portal.ActorFixtures.actor_fixture(account: account),
          firezone_id: nil,
          last_attested_mdm_device_id: attested.identifiers.last_attested_mdm_device_id,
          last_attested_cert_fingerprint: "fp-other",
          last_attested_at: DateTime.utc_now()
        )

      assert {:ok, %{device: %Portal.Device{id: id}, matched_on: :mdm_device_id}} =
               DeviceTrust.attest(connect_info(leaf(pki, :rsa)), subject)

      assert id == existing.id
    end

    test "verifies an EC P-256 leaf", %{pki: pki, subject: subject} do
      assert {:ok, verified} = DeviceTrust.attest(connect_info(leaf(pki, :ec)), subject)
      assert verified.identifiers.last_attested_device_serial == "C02XK1ZGJGH5"
    end

    test "chains through an uploaded intermediate", %{
      account: account,
      pki: pki,
      subject: subject
    } do
      trust_anchor_fixture(account: account, certs: [pki.intermediate_der])
      connect_info = connect_info(leaf(pki, :via_intermediate))

      assert {:ok, verified} = DeviceTrust.attest(connect_info, subject)
      assert verified.identifiers.last_attested_device_serial == "DMPXK1ZGXYZ9"
    end

    test "rejects a leaf whose intermediate was not uploaded", %{pki: pki, subject: subject} do
      connect_info = connect_info(leaf(pki, :via_intermediate))

      assert DeviceTrust.attest(connect_info, subject) == {:error, :untrusted_chain}
    end

    test "backtracks across intermediates sharing a subject DN", %{
      account: account,
      pki: pki,
      subject: subject
    } do
      trust_anchor_fixture(account: account, certs: [decoy_intermediate_der(pki)])
      trust_anchor_fixture(account: account, certs: [pki.intermediate_der])
      connect_info = connect_info(leaf(pki, :via_intermediate))

      assert {:ok, verified} = DeviceTrust.attest(connect_info, subject)
      assert verified.identifiers.last_attested_device_serial == "DMPXK1ZGXYZ9"
    end

    test "rejects a trusted cert carrying no device identifiers", %{pki: pki, subject: subject} do
      connect_info = connect_info(leaf(pki, :no_identifiers))

      assert DeviceTrust.attest(connect_info, subject) == {:error, :no_device_identifiers}
    end

    test "rejects a cert whose only identifier exceeds the length bound", %{
      pki: pki,
      subject: subject
    } do
      long_serial = String.duplicate("AB", 130)

      connect_info =
        connect_info(
          leaf(pki, sans: [{:uniformResourceIdentifier, ~c"firezone://serial/#{long_serial}"}])
        )

      assert DeviceTrust.attest(connect_info, subject) == {:error, :no_device_identifiers}
    end

    test "rejects a leaf without client-auth EKU", %{pki: pki, subject: subject} do
      connect_info = connect_info(leaf(pki, :no_eku))

      assert DeviceTrust.attest(connect_info, subject) == {:error, :missing_client_auth_eku}
    end

    test "rejects a leaf whose key usage omits digitalSignature", %{pki: pki, subject: subject} do
      connect_info = connect_info(leaf(pki, :no_digital_signature))

      assert DeviceTrust.attest(connect_info, subject) ==
               {:error, :missing_digital_signature_key_usage}
    end

    test "rejects an expired leaf", %{pki: pki, subject: subject} do
      connect_info = connect_info(leaf(pki, :expired))

      assert DeviceTrust.attest(connect_info, subject) == {:error, :outside_validity_window}
    end

    test "rejects a not-yet-valid leaf", %{pki: pki, subject: subject} do
      connect_info = connect_info(leaf(pki, :not_yet_valid))

      assert DeviceTrust.attest(connect_info, subject) == {:error, :outside_validity_window}
    end

    test "rejects a leaf that does not chain to an anchor", %{pki: pki, subject: subject} do
      connect_info = connect_info(leaf(pki, :untrusted))

      assert DeviceTrust.attest(connect_info, subject) == {:error, :untrusted_chain}
    end

    test "accepts a leaf that asserts only a hardware serial", %{pki: pki, subject: subject} do
      connect_info =
        connect_info(
          leaf(pki, sans: [{:uniformResourceIdentifier, ~c"firezone://serial/C02XK1ZGJGH5"}])
        )

      assert {:ok, verified} = DeviceTrust.attest(connect_info, subject)
      assert verified.identifiers == %{last_attested_device_serial: "C02XK1ZGJGH5"}
    end

    test "refuses a leaf whose serial appears on the anchor's cached CRL", %{
      account: account,
      pki: pki,
      subject: subject
    } do
      leaf = leaf(pki, :rsa)
      serial = leaf |> cert_serial_hex()

      Repo.insert!(%Portal.CrlRevocation{
        account_id: account.id,
        issuer: Portal.Crypto.X509.issuer(leaf),
        distribution_point: "http://crl.example.test/ca.crl",
        serial: serial,
        revoked_at: DateTime.utc_now() |> DateTime.truncate(:second),
        inserted_at: DateTime.utc_now()
      })

      assert ExUnit.CaptureLog.capture_log(fn ->
               assert DeviceTrust.attest(connect_info(leaf), subject) ==
                        {:error, :certificate_revoked}
             end) =~ "revoked by its CA"
    end

    test "the same serial revoked by a different issuer does not refuse", %{
      account: account,
      pki: pki,
      subject: subject
    } do
      leaf = leaf(pki, :rsa)

      Repo.insert!(%Portal.CrlRevocation{
        account_id: account.id,
        issuer: Portal.Crypto.X509.subject(pki.untrusted_ca_der),
        distribution_point: "http://crl.example.test/ca.crl",
        serial: cert_serial_hex(leaf),
        revoked_at: DateTime.utc_now() |> DateTime.truncate(:second),
        inserted_at: DateTime.utc_now()
      })

      assert {:ok, _verified} = DeviceTrust.attest(connect_info(leaf), subject)
    end

    test "a leaf's issuer matches the name its CA signs a CRL under", %{pki: pki} do
      leaf = leaf(pki, :rsa)

      # Self-signed root, so its own subject is the name it signs under.
      assert Portal.Crypto.X509.issuer(leaf) == Portal.Crypto.X509.subject(pki.ca_der)
    end

    test "refuses a leaf a responder reports as revoked", %{
      account: account,
      pki: pki,
      subject: subject
    } do
      leaf = leaf(pki, :rsa)
      ocsp_endpoint_fixture(account: account, issuer_der: pki.ca_der)

      Repo.insert!(%Portal.OcspStatus{
        account_id: account.id,
        issuer: Portal.Crypto.X509.issuer(leaf),
        serial: cert_serial_hex(leaf),
        status: "revoked",
        revoked_at: DateTime.utc_now() |> DateTime.truncate(:second),
        next_update: DateTime.utc_now() |> DateTime.add(1, :day) |> DateTime.truncate(:second),
        updated_at: DateTime.utc_now()
      })

      assert ExUnit.CaptureLog.capture_log(fn ->
               assert DeviceTrust.attest(connect_info(leaf), subject) ==
                        {:error, :certificate_revoked}
             end) =~ "revoked by its CA"
    end

    # A responder outage, or a job that has simply not run yet, must not become
    # an outage for the fleet.
    test "allows a leaf with no cached answer", %{
      account: account,
      pki: pki,
      subject: subject
    } do
      leaf = leaf(pki, :rsa)
      ocsp_endpoint_fixture(account: account, issuer_der: pki.ca_der)

      assert {:ok, _verified} = DeviceTrust.attest(connect_info(leaf), subject)
    end

    test "allows a leaf whose cached answer has expired and asks again", %{
      account: account,
      pki: pki,
      subject: subject
    } do
      leaf = leaf(pki, :rsa)
      ocsp_endpoint_fixture(account: account, issuer_der: pki.ca_der)

      Repo.insert!(%Portal.OcspStatus{
        account_id: account.id,
        issuer: Portal.Crypto.X509.issuer(leaf),
        serial: cert_serial_hex(leaf),
        status: "good",
        next_update: DateTime.utc_now() |> DateTime.add(-1, :day) |> DateTime.truncate(:second),
        updated_at: DateTime.utc_now()
      })

      assert {:ok, _verified} = DeviceTrust.attest(connect_info(leaf), subject)

      assert [job] = all_enqueued(worker: Portal.Ocsp.Sync)
      assert job.args["serial"] == cert_serial_hex(leaf)
    end

    test "falls through to the responder when the only list is unfetchable", %{
      account: account,
      pki: pki,
      subject: subject
    } do
      leaf = leaf(pki, :rsa)

      Repo.insert!(%Portal.RevocationEndpoint{
        account_id: account.id,
        issuer: Portal.Crypto.X509.issuer(leaf),
        distribution_point: "ldap://dc.corp.test/CN=CA",
        crl_urls: ["ldap://dc.corp.test/CN=CA"],
        ocsp_urls: ["http://ocsp.example.test"],
        inserted_at: DateTime.utc_now(),
        updated_at: DateTime.utc_now()
      })

      # Treating an ldap:// list as coverage would leave revocation unenforced
      # while the responder sat unused.
      assert {:ok, _verified} = DeviceTrust.attest(connect_info(leaf), subject)

      assert [_job] = all_enqueued(worker: Portal.Ocsp.Sync)
    end

    test "the issuer learns its revocation endpoints from the first leaf", %{
      pki: pki,
      subject: subject
    } do
      assert Repo.all(Portal.RevocationEndpoint) == []

      leaf = leaf(pki, :with_crl)
      assert {:ok, _verified} = DeviceTrust.attest(connect_info(leaf), subject)

      Portal.Queue.flush(:revocation_endpoint_queue)

      endpoint = Repo.one!(Portal.RevocationEndpoint)
      assert endpoint.issuer == Portal.Crypto.X509.issuer(leaf)
      assert endpoint.crl_urls == ["http://crl.example.test/ca.crl"]
      assert endpoint.ocsp_urls == ["http://ocsp.example.test"]
      assert endpoint.distribution_point == "http://crl.example.test/ca.crl"
    end

    test "a known endpoint is not enqueued again", %{pki: pki, subject: subject} do
      leaf = leaf(pki, :with_crl)

      assert {:ok, _verified} = DeviceTrust.attest(connect_info(leaf), subject)
      Portal.Queue.flush(:revocation_endpoint_queue)
      assert [endpoint] = Repo.all(Portal.RevocationEndpoint)

      # A later connect has nothing left to learn, so the queue stays empty and
      # the flush has no rows to write.
      assert {:ok, _verified} = DeviceTrust.attest(connect_info(leaf), subject)
      Repo.delete!(endpoint)
      Portal.Queue.flush(:revocation_endpoint_queue)

      assert Repo.all(Portal.RevocationEndpoint) == []
    end

    test "a partition the CA adds later is still learned", %{pki: pki, subject: subject} do
      assert {:ok, _verified} = DeviceTrust.attest(connect_info(leaf(pki, :with_crl)), subject)
      Portal.Queue.flush(:revocation_endpoint_queue)

      assert {:ok, _verified} =
               DeviceTrust.attest(connect_info(leaf(pki, :two_partitions)), subject)

      Portal.Queue.flush(:revocation_endpoint_queue)

      points =
        Portal.RevocationEndpoint
        |> Repo.all()
        |> Enum.map(& &1.distribution_point)
        |> Enum.sort()

      assert "http://crl.example.test/a.crl" in points
      assert "http://crl.example.test/b.crl" in points
    end

    test "the endpoint is learned once and not rewritten by later connects", %{
      pki: pki,
      subject: subject
    } do
      leaf = leaf(pki, :with_crl)
      assert {:ok, _verified} = DeviceTrust.attest(connect_info(leaf), subject)
      Portal.Queue.flush(:revocation_endpoint_queue)

      Repo.update_all(Portal.RevocationEndpoint,
        set: [crl_urls: ["http://mirror.example.test/a.crl"]]
      )

      assert {:ok, _verified} = DeviceTrust.attest(connect_info(leaf), subject)
      Portal.Queue.flush(:revocation_endpoint_queue)

      assert Repo.one!(Portal.RevocationEndpoint).crl_urls == ["http://mirror.example.test/a.crl"]
    end

    test "a connect asks the responder about its own certificate", %{
      pki: pki,
      subject: subject
    } do
      leaf = leaf(pki, :ocsp_only)
      assert {:ok, _verified} = DeviceTrust.attest(connect_info(leaf), subject)
      Portal.Queue.flush(:revocation_endpoint_queue)

      # The endpoint is only learned once the batch lands, so the first connect
      # has nowhere to send the question yet and the second is what asks.
      assert {:ok, _verified} = DeviceTrust.attest(connect_info(leaf), subject)

      assert [job] = all_enqueued(worker: Portal.Ocsp.Sync)
      assert job.args["serial"] == cert_serial_hex(leaf)
      assert job.args["issuer"] == Base.encode64(X509.issuer(leaf))
    end

    test "a CA whose list is current is not asked through its responder", %{
      pki: pki,
      subject: subject
    } do
      leaf = leaf(pki, :with_crl)
      assert {:ok, _verified} = DeviceTrust.attest(connect_info(leaf), subject)
      Portal.Queue.flush(:revocation_endpoint_queue)

      Repo.update_all(Portal.RevocationEndpoint,
        set: [crl_next_update: DateTime.utc_now() |> DateTime.add(1, :day)]
      )

      assert {:ok, _verified} = DeviceTrust.attest(connect_info(leaf), subject)

      assert all_enqueued(worker: Portal.Ocsp.Sync) == []
    end

    for {name, fields} <- [
          disabled: [
            crl_is_disabled: true,
            crl_next_update: {:days, 1}
          ],
          never_fetched: [crl_next_update: nil],
          expired: [crl_next_update: {:days, -1}]
        ] do
      test "refuses a leaf a responder reports as revoked when the list is #{name}", %{
        account: account,
        pki: pki,
        subject: subject
      } do
        leaf = leaf(pki, :with_crl)

        fields =
          Enum.map(unquote(fields), fn
            {key, {:days, days}} ->
              {key, DateTime.utc_now() |> DateTime.add(days, :day) |> DateTime.truncate(:second)}

            field ->
              field
          end)

        revocation_endpoint_fixture(
          [
            account: account,
            issuer: X509.issuer(leaf),
            ocsp_urls: ["http://ocsp.example.test"]
          ] ++ fields
        )

        Repo.insert!(%Portal.OcspStatus{
          account_id: account.id,
          issuer: X509.issuer(leaf),
          serial: cert_serial_hex(leaf),
          status: "revoked",
          revoked_at: DateTime.utc_now() |> DateTime.truncate(:second),
          next_update: DateTime.utc_now() |> DateTime.add(1, :day) |> DateTime.truncate(:second),
          updated_at: DateTime.utc_now()
        })

        assert ExUnit.CaptureLog.capture_log(fn ->
                 assert DeviceTrust.attest(connect_info(leaf), subject) ==
                          {:error, :certificate_revoked}
               end) =~ "revoked by its CA"
      end
    end

    test "asks the responder when the list was turned off", %{
      account: account,
      pki: pki,
      subject: subject
    } do
      leaf = leaf(pki, :with_crl)

      revocation_endpoint_fixture(
        account: account,
        issuer: X509.issuer(leaf),
        ocsp_urls: ["http://ocsp.example.test"],
        crl_is_disabled: true,
        crl_errored_at: DateTime.utc_now()
      )

      assert {:ok, _verified} = DeviceTrust.attest(connect_info(leaf), subject)

      assert [job] = all_enqueued(worker: Portal.Ocsp.Sync)
      assert job.args["serial"] == cert_serial_hex(leaf)
    end

    test "a stale list for another partition does not send this leaf to the responder", %{
      account: account,
      pki: pki,
      subject: subject
    } do
      leaf = leaf(pki, :with_crl)
      issuer = X509.issuer(leaf)

      revocation_endpoint_fixture(
        account: account,
        issuer: issuer,
        ocsp_urls: ["http://ocsp.example.test"],
        crl_next_update: in_days(1)
      )

      revocation_endpoint_fixture(
        account: account,
        issuer: issuer,
        crl_urls: ["http://crl.example.test/b.crl"],
        crl_next_update: in_days(-1)
      )

      assert {:ok, _verified} = DeviceTrust.attest(connect_info(leaf), subject)

      assert all_enqueued(worker: Portal.Ocsp.Sync) == []
    end

    test "refuses a responder revocation even when the leaf's own list is current", %{
      account: account,
      pki: pki,
      subject: subject
    } do
      leaf = leaf(pki, :with_crl)
      issuer = X509.issuer(leaf)

      revocation_endpoint_fixture(
        account: account,
        issuer: issuer,
        ocsp_urls: ["http://ocsp.example.test"],
        crl_next_update: in_days(1)
      )

      Repo.insert!(%Portal.OcspStatus{
        account_id: account.id,
        issuer: issuer,
        serial: cert_serial_hex(leaf),
        status: "revoked",
        revoked_at: DateTime.utc_now() |> DateTime.truncate(:second),
        next_update: in_days(1),
        updated_at: DateTime.utc_now()
      })

      assert ExUnit.CaptureLog.capture_log(fn ->
               assert DeviceTrust.attest(connect_info(leaf), subject) ==
                        {:error, :certificate_revoked}
             end) =~ "revoked by its CA"
    end

    test "asks the responder when the leaf's own partition has not been fetched yet", %{
      account: account,
      pki: pki,
      subject: subject
    } do
      leaf = leaf(pki, :two_partitions)

      revocation_endpoint_fixture(
        account: account,
        issuer: X509.issuer(leaf),
        crl_urls: ["http://crl.example.test/a.crl"],
        ocsp_urls: ["http://ocsp.example.test"],
        crl_next_update: in_days(1)
      )

      assert {:ok, _verified} = DeviceTrust.attest(connect_info(leaf), subject)

      assert [job] = all_enqueued(worker: Portal.Ocsp.Sync)
      assert job.args["serial"] == cert_serial_hex(leaf)
    end

    test "asks the responder when the list's delta has expired", %{
      account: account,
      pki: pki,
      subject: subject
    } do
      leaf = leaf(pki, :with_crl)

      revocation_endpoint_fixture(
        account: account,
        issuer: X509.issuer(leaf),
        ocsp_urls: ["http://ocsp.example.test"],
        crl_next_update: in_days(7),
        delta_fetched_at: DateTime.utc_now(),
        delta_next_update: in_days(-1),
        delta_error: "timeout"
      )

      assert {:ok, _verified} = DeviceTrust.attest(connect_info(leaf), subject)

      assert [_job] = all_enqueued(worker: Portal.Ocsp.Sync)
    end

    test "a list whose delta is current is not asked about through its responder", %{
      account: account,
      pki: pki,
      subject: subject
    } do
      leaf = leaf(pki, :with_crl)

      revocation_endpoint_fixture(
        account: account,
        issuer: X509.issuer(leaf),
        ocsp_urls: ["http://ocsp.example.test"],
        crl_next_update: in_days(7),
        delta_fetched_at: DateTime.utc_now(),
        delta_next_update: in_days(1)
      )

      assert {:ok, _verified} = DeviceTrust.attest(connect_info(leaf), subject)

      assert all_enqueued(worker: Portal.Ocsp.Sync) == []
    end

    test "a certificate with a current answer is not asked about again", %{
      pki: pki,
      subject: subject
    } do
      leaf = leaf(pki, :ocsp_only)
      assert {:ok, _verified} = DeviceTrust.attest(connect_info(leaf), subject)
      Portal.Queue.flush(:revocation_endpoint_queue)

      Repo.insert!(%Portal.OcspStatus{
        account_id: subject.account.id,
        issuer: X509.issuer(leaf),
        serial: cert_serial_hex(leaf),
        status: "good",
        next_update: DateTime.utc_now() |> DateTime.add(1, :day) |> DateTime.truncate(:second),
        updated_at: DateTime.utc_now()
      })

      assert {:ok, _verified} = DeviceTrust.attest(connect_info(leaf), subject)

      assert all_enqueued(worker: Portal.Ocsp.Sync) == []
    end

    test "rejects a leaf whose serial number cannot be recorded", %{pki: pki, subject: subject} do
      serial = String.to_integer(String.duplicate("f", 300), 16)
      sans = [{:uniformResourceIdentifier, ~c"firezone://serial/C02XK1ZGJGH5"}]
      connect_info = connect_info(leaf(pki, serial: serial, sans: sans))

      assert ExUnit.CaptureLog.capture_log(fn ->
               assert DeviceTrust.attest(connect_info, subject) ==
                        {:error, :malformed_cert_serial}
             end) =~ "serial number is not representable"
    end

    test "does not attest on any host other than the attestation host", %{
      pki: pki,
      subject: subject
    } do
      connect_info = connect_info(leaf(pki, :rsa), host: "api.firezone.test")

      assert DeviceTrust.attest(connect_info, subject) == {:error, :not_attestation_host}
    end

    test "does not attest on another port at the attestation host", %{
      pki: pki,
      subject: subject
    } do
      connect_info = connect_info(leaf(pki, :rsa), port: 443)

      assert DeviceTrust.attest(connect_info, subject) == {:error, :not_attestation_host}
    end

    test "does not attest a connect that carries no host", %{pki: pki, subject: subject} do
      connect_info = pki |> leaf(:rsa) |> connect_info() |> Map.delete(:uri)

      assert DeviceTrust.attest(connect_info, subject) == {:error, :not_attestation_host}
    end

    test "rejects a connect without a peer certificate", %{subject: subject} do
      assert DeviceTrust.attest(connect_info_with_cert(nil), subject) ==
               {:error, :no_certificate_presented}
    end

    test "rejects peer data that is not a certificate", %{subject: subject} do
      assert DeviceTrust.attest(connect_info_with_cert("not a certificate"), subject) ==
               {:error, :invalid_certificate}
    end

    test "rejects an oversized peer certificate", %{subject: subject} do
      assert DeviceTrust.attest(
               connect_info_with_cert(:crypto.strong_rand_bytes(64_000)),
               subject
             ) ==
               {:error, :invalid_certificate}
    end
  end

  describe "extract_identifiers/1" do
    test "accepts iru-id and kandji-id as MDM device identifiers" do
      for idtype <- ["iru-id", "kandji-id"] do
        uri = ~c"firezone://#{idtype}/5F2E7B7A-9D54-4BD2-9D4F-8F6C2A01F9D3"

        assert DeviceTrust.extract_identifiers(otp(sans: [{:uniformResourceIdentifier, uri}])) ==
                 %{
                   last_attested_mdm_device_id: "5f2e7b7a-9d54-4bd2-9d4f-8f6c2a01f9d3"
                 }
      end
    end

    test "reads every typed URI SAN into its column" do
      identifiers = DeviceTrust.extract_identifiers(otp(:rsa))
      assert identifiers.last_attested_device_serial == "C02XK1ZGJGH5"
      assert identifiers.last_attested_device_uuid == "7a461ff9-0be2-64a9-a418-539d9a21827b"
      assert identifiers.last_attested_mdm_device_id == "5f2e7b7a-9d54-4bd2-9d4f-8f6c2a01f9d3"
    end

    test "splits the comma-joined URI SAN Intune emits for multiple rows" do
      identifiers =
        DeviceTrust.extract_identifiers(
          otp(
            sans: [
              {:uniformResourceIdentifier,
               ~c"firezone://serial/MJLFG7WJ39,firezone://intune-id/fd9c47c1-3a0a-4217-be9b-1a74561844e0"}
            ]
          )
        )

      assert identifiers == %{
               last_attested_device_serial: "MJLFG7WJ39",
               last_attested_mdm_device_id: "fd9c47c1-3a0a-4217-be9b-1a74561844e0"
             }
    end

    test "tolerates whitespace after a join separator" do
      identifiers =
        DeviceTrust.extract_identifiers(
          otp(
            sans: [
              {:uniformResourceIdentifier,
               ~c"firezone://serial/MJLFG7WJ39, firezone://udid/7a461ff9-0be2-64a9-a418-539d9a21827b"}
            ]
          )
        )

      assert identifiers == %{
               last_attested_device_serial: "MJLFG7WJ39",
               last_attested_device_uuid: "7a461ff9-0be2-64a9-a418-539d9a21827b"
             }
    end

    test "keeps the comma inside a Microsoft SID URI joined with a device identifier" do
      identifiers =
        DeviceTrust.extract_identifiers(
          otp(
            sans: [
              {:uniformResourceIdentifier,
               ~c"tag:microsoft.com,2022-09-14:sid:S-1-5-21-1234567890-1234567890-1234567890-1234,firezone://intune-id/fd9c47c1-3a0a-4217-be9b-1a74561844e0"}
            ]
          )
        )

      assert identifiers == %{last_attested_mdm_device_id: "fd9c47c1-3a0a-4217-be9b-1a74561844e0"}
    end

    test "splits comma-joined DNS SANs" do
      identifiers =
        DeviceTrust.extract_identifiers(
          otp(
            sans: [{:dNSName, ~c"UDID=7a461ff9-0be2-64a9-a418-539d9a21827b,SERIAL=C02TEST12345"}]
          )
        )

      assert identifiers == %{
               last_attested_device_uuid: "7a461ff9-0be2-64a9-a418-539d9a21827b",
               last_attested_device_serial: "C02TEST12345"
             }
    end

    test "falls back past garbage typed values to usable SAN identifiers" do
      identifiers =
        DeviceTrust.extract_identifiers(
          otp(
            sans: [
              {:uniformResourceIdentifier, ~c"firezone://smbios-uuid/IDNotPresentButSettable"},
              {:dNSName, ~c"SERIAL=C02TEST12345"}
            ]
          )
        )

      assert identifiers == %{last_attested_device_serial: "C02TEST12345"}
    end

    test "never consults the subject" do
      assert DeviceTrust.extract_identifiers(
               otp(cn: "FVFHF246Q72X", ous: ["Engineering"], sans: [])
             ) == %{}
    end
  end

  describe "normalize_identifier/2" do
    test "uppercases serials and rejects OEM placeholders" do
      assert DeviceTrust.normalize_identifier(:last_attested_device_serial, "c02xk1zgjgh5") ==
               "C02XK1ZGJGH5"

      assert DeviceTrust.normalize_identifier(
               :last_attested_device_serial,
               "To be filled by O.E.M."
             ) ==
               nil

      assert DeviceTrust.normalize_identifier(
               :last_attested_device_serial,
               "System Serial Number"
             ) ==
               nil

      assert DeviceTrust.normalize_identifier(:last_attested_device_serial, "0000000000") == nil

      assert DeviceTrust.normalize_identifier(:last_attested_device_serial, "Not Applicable") ==
               nil

      assert DeviceTrust.normalize_identifier(:last_attested_device_serial, "FFFFFFFF") == nil

      assert DeviceTrust.normalize_identifier(:last_attested_device_serial, "ING" <> <<3>>) ==
               nil
    end

    test "lowercases GUID identifiers and rejects UUID sentinels" do
      assert DeviceTrust.normalize_identifier(
               :last_attested_mdm_device_id,
               "5F2E7B7A-9D54-4BD2-9D4F-8F6C2A01F9D3"
             ) == "5f2e7b7a-9d54-4bd2-9d4f-8f6c2a01f9d3"

      assert DeviceTrust.normalize_identifier(
               :last_attested_device_uuid,
               "00000000-0000-0000-0000-000000000000"
             ) == nil

      assert DeviceTrust.normalize_identifier(
               :last_attested_device_uuid,
               "IDNotPresentButSettable"
             ) == nil
    end

    test "keeps small numeric MDM device ids" do
      assert DeviceTrust.normalize_identifier(:last_attested_mdm_device_id, "1") == "1"
      assert DeviceTrust.normalize_identifier(:last_attested_mdm_device_id, "10") == "10"
      assert DeviceTrust.normalize_identifier(:last_attested_mdm_device_id, "22") == "22"
      assert DeviceTrust.normalize_identifier(:last_attested_mdm_device_id, "0") == nil
    end

    test "trims and rejects empty values" do
      assert DeviceTrust.normalize_identifier(:last_attested_device_serial, "   ") == nil
    end

    test "rejects identifiers longer than the 255-char column limit" do
      at_bound = "C" <> String.duplicate("AB", 127)
      over_bound = String.duplicate("AB", 128)

      assert DeviceTrust.normalize_identifier(:last_attested_device_serial, at_bound) == at_bound
      assert DeviceTrust.normalize_identifier(:last_attested_device_serial, over_bound) == nil
      assert DeviceTrust.normalize_identifier(:last_attested_device_uuid, over_bound) == nil
      assert DeviceTrust.normalize_identifier(:last_attested_mdm_device_id, over_bound) == nil
    end
  end

  defp configure_attestation_host do
    Portal.Config.put_env_override(:portal, :mtls_external_url, @attestation_url)
  end

  defp connect_info(der, opts \\ []) do
    connect_info_with_cert(der, opts)
  end

  defp connect_info_with_cert(value, opts \\ []) do
    host = Keyword.get(opts, :host, @attestation_host)
    port = Keyword.get(opts, :port, @attestation_port)

    %{
      uri: %URI{scheme: "https", host: host, port: port, path: "/"},
      peer_data: %{ssl_cert: value}
    }
  end

  defp otp(profile) do
    {:ok, otp} = pki() |> leaf(profile) |> X509.decode_der_certificate(:otp)
    otp
  end

  defp cert_serial_hex(der) do
    {:ok, leaf} = Portal.Crypto.X509.decode_der_certificate(der, :otp)
    leaf |> Portal.Crypto.X509.serial_number() |> Integer.to_string(16)
  end

  defp start_revocation_endpoint_queue do
    start_supervised!(
      {Portal.Queue,
       Keyword.merge(DeviceTrust.revocation_endpoint_queue_opts(),
         callers: [self()],
         flush_on_terminate: false
       )}
    )
  end

  defp in_days(days) do
    DateTime.utc_now() |> DateTime.add(days, :day) |> DateTime.truncate(:second)
  end
end
