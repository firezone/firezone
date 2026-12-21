defmodule PortalAPI.Sockets.LatestSessionTest do
  use Portal.DataCase, async: true

  import ExUnit.CaptureLog
  import Portal.AccountFixtures
  import Portal.ActorFixtures
  import Portal.DeviceFixtures
  import Portal.TokenFixtures

  alias PortalAPI.Sockets.LatestSession

  setup do
    account = account_fixture()
    actor = actor_fixture(account: account)
    token = client_token_fixture(account: account)

    client =
      client_fixture(account: account, actor: actor, firezone_id: "client-supplied")

    %{account: account, client: client, token: token}
  end

  describe "upsert_all/2" do
    test "clears the firezone_id of a device identified only by its certificate", %{
      client: client,
      token: token
    } do
      # A certificate asserting no MDM device id still attests, resolved by its
      # pinned fingerprint. Leaving the client-supplied id on the row would let
      # a later unattested connect adopt it.
      upsert(attested_entry(client, token, mdm_device_id: nil))

      device = Repo.get_by!(Portal.Device, account_id: client.account_id, id: client.id)
      assert is_nil(device.firezone_id)
    end

    test "persists the issuer of the certificate that was presented", %{
      client: client,
      token: token
    } do
      # Written through the flush rather than the changeset for a row that
      # already existed, so an issuer missing here never reaches the column and
      # revocation cannot match the device by issuer and serial.
      upsert(attested_entry(client, token))

      device = Repo.get_by!(Portal.Device, account_id: client.account_id, id: client.id)
      assert device.last_attested_cert_issuer == <<"issuer-der">>
      assert device.last_attested_cert_serial == "AABBCC"
    end

    test "leaves the firezone_id of an unattested device alone", %{client: client, token: token} do
      upsert(client |> attested_entry(token) |> Map.drop(attested_keys()))

      device = Repo.get_by!(Portal.Device, account_id: client.account_id, id: client.id)
      assert device.firezone_id == "client-supplied"
    end

    test "writes the token to token_id", %{client: client, token: token} do
      upsert(attested_entry(client, token))

      device = Repo.get_by!(Portal.Device, account_id: client.account_id, id: client.id)
      assert device.token_id == token.id
    end

    test "persists a tokenless X.509 session without treating it as revoked", %{
      client: client,
      token: token
    } do
      entry = client |> attested_entry(token) |> Map.put(:token_id, nil)

      assert {1, [], [], []} = upsert(entry)

      device = Repo.get_by!(Portal.Device, account_id: client.account_id, id: client.id)
      assert is_nil(device.token_id)
    end
  end

  describe "upsert_all/1 with entries the database cannot write" do
    test "leaves only the rejected device unconfirmed", %{
      account: account,
      client: client,
      token: token
    } do
      others = for _ <- 1..4, do: client_fixture(account: account)

      rejected = entry(client, token, %{version: <<0xFF>>})
      written = Enum.map(others, &entry(&1, token))
      revoked = entry(hd(others), %{id: Ecto.UUID.generate()})

      {result, log} =
        with_log(fn -> LatestSession.upsert_all([revoked, rejected | written]) end)

      assert {4, [^revoked], [], [^rejected]} = result
      assert log =~ "Failed to upsert latest sessions onto devices"

      for other <- others do
        device = Repo.get_by!(Portal.Device, account_id: account.id, id: other.id)
        assert device.token_id == token.id
      end
    end

    test "leaves every entry unconfirmed when the error is not a data error", %{
      account: account,
      client: client,
      token: token
    } do
      entries = [
        entry(client, token, %{version: 123}),
        entry(client_fixture(account: account), token)
      ]

      {result, log} = with_log(fn -> LatestSession.upsert_all(entries) end)

      assert {0, [], [], ^entries} = result
      assert log =~ "Failed to upsert latest sessions onto devices"
    end
  end

  describe "device actors" do
    setup %{client: client} do
      Portal.DeviceActor
      |> Repo.get_by!(account_id: client.account_id, device_id: client.id)
      |> Repo.delete!()

      :ok
    end

    test "records the actor that connected from the device", %{client: client, token: token} do
      upsert(attested_entry(client, token))

      assert %Portal.DeviceActor{first_seen_at: first_seen_at, last_seen_at: last_seen_at} =
               Repo.get_by!(Portal.DeviceActor,
                 account_id: client.account_id,
                 device_id: client.id,
                 actor_id: client.actor_id
               )

      assert first_seen_at == last_seen_at
    end

    test "moves last_seen_at forward and keeps first_seen_at", %{client: client, token: token} do
      earlier = DateTime.add(DateTime.utc_now(), -1, :hour)
      LatestSession.upsert_all([{attested_entry(client, token), %{timestamp: earlier}}])
      upsert(attested_entry(client, token))

      device_actor =
        Repo.get_by!(Portal.DeviceActor,
          account_id: client.account_id,
          device_id: client.id,
          actor_id: client.actor_id
        )

      assert device_actor.first_seen_at == earlier
      assert DateTime.after?(device_actor.last_seen_at, earlier)
    end

    test "records nothing for a session without an actor", %{client: client, token: token} do
      upsert(client |> attested_entry(token) |> Map.put(:actor_id, nil))

      refute Repo.get_by(Portal.DeviceActor, account_id: client.account_id, device_id: client.id)
    end
  end

  defp entry(client, token, overrides \\ %{}) do
    attrs = client |> attested_entry(token) |> Map.drop(attested_keys()) |> Map.merge(overrides)
    {attrs, %{timestamp: DateTime.utc_now()}}
  end

  defp upsert(attrs) do
    LatestSession.upsert_all([{attrs, %{timestamp: DateTime.utc_now()}}])
  end

  defp attested_keys do
    ~w[last_attested_device_serial last_attested_device_uuid last_attested_mdm_device_id
       last_attested_cert_serial last_attested_cert_fingerprint last_attested_cert_issuer
       last_attested_at]a
  end

  defp attested_entry(client, token, opts \\ []) do
    %{
      session_ref: make_ref(),
      account_id: client.account_id,
      device_id: client.id,
      actor_id: client.actor_id,
      firezone_id: nil,
      last_attested_mdm_device_id: Keyword.get(opts, :mdm_device_id, "mdm-1"),
      last_attested_cert_serial: "AABBCC",
      last_attested_cert_fingerprint: "fp-1",
      last_attested_cert_issuer: <<"issuer-der">>,
      last_attested_at: DateTime.utc_now(),
      token_id: token.id,
      public_key: generate_public_key(),
      user_agent: "iOS/12.5 (iPhone) connlib/1.4.0",
      remote_ip: %Postgrex.INET{address: {100, 64, 0, 2}},
      version: "1.4.0"
    }
  end
end
