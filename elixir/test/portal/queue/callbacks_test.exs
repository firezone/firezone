defmodule Portal.Queue.CallbacksTest do
  use Portal.DataCase, async: true

  import Ecto.Query
  import Portal.AccountFixtures
  import Portal.ActorFixtures
  import Portal.DeviceFixtures
  import Portal.GroupFixtures
  import Portal.MembershipFixtures
  import Portal.PolicyFixtures
  import Portal.RepoQueryHelpers
  import Portal.ResourceFixtures
  import Portal.SiteFixtures
  import Portal.TokenFixtures

  alias Portal.{Device, PG, PolicyAuthorization, SessionLog}
  alias Portal.Resource.DeviceMembershipCriteria

  describe "client session queue callback" do
    test "inserts client sessions and confirms durability" do
      account = account_fixture()
      actor = actor_fixture(account: account)
      client = client_fixture(account: account, actor: actor)
      token = client_token_fixture(account: account, actor: actor)
      session_ref = make_ref()

      :ok = PG.register(client.id)

      attrs = %{
        session_ref: session_ref,
        account_id: account.id,
        device_id: client.id,
        token_id: token.id,
        public_key: generate_public_key(),
        user_agent: "test-client/1.0",
        remote_ip: {100, 64, 0, 1},
        remote_ip_location_region: "US",
        version: "1.3.0",
        inserted_at: DateTime.utc_now()
      }

      on_flush = Keyword.fetch!(PortalAPI.Client.Socket.client_session_queue_opts(), :on_flush)

      timestamp = DateTime.utc_now()

      subject = %{
        "actor_id" => actor.id,
        "actor_email" => actor.email,
        "attested_device_serial" => "SERIAL",
        "attested_at" => "2026-09-01T00:00:00Z"
      }

      metadata = %{subject: subject, timestamp: timestamp}

      assert 1 = on_flush.([{attrs, metadata}])

      device = Repo.get_by!(Device, id: client.id, account_id: account.id)
      assert device.token_id == token.id
      assert device.public_key == attrs.public_key
      assert device.last_seen_at == timestamp
      assert_receive {:confirm_session_durability, ^session_ref}

      assert [session_log] = Repo.all(from(sl in SessionLog, where: sl.account_id == ^account.id))
      assert session_log.context == :client
      assert session_log.timestamp == timestamp
      assert session_log.subject["actor_id"] == actor.id
      assert session_log.subject["actor_email"] == actor.email
      assert session_log.subject["device_id"] == client.id
      assert session_log.subject["token_id"] == token.id
      assert session_log.subject["attested_device_serial"] == "SERIAL"
      assert session_log.subject["attested_at"] == "2026-09-01T00:00:00Z"
      refute Map.has_key?(session_log.subject, "attested_mdm_device_id")
    end

    test "persists a merged firezone_id carried by the session entry" do
      account = account_fixture()
      actor = actor_fixture(account: account)
      client = client_fixture(account: account, actor: actor, firezone_id: "fz-old")
      token = client_token_fixture(account: account, actor: actor)
      session_ref = make_ref()

      :ok = PG.register(client.id)

      attrs = %{
        session_ref: session_ref,
        account_id: account.id,
        device_id: client.id,
        actor_id: actor.id,
        firezone_id: "fz-new",
        token_id: token.id,
        public_key: generate_public_key(),
        user_agent: "test-client/1.0",
        remote_ip: {100, 64, 0, 1},
        version: "1.3.0",
        inserted_at: DateTime.utc_now()
      }

      on_flush = Keyword.fetch!(PortalAPI.Client.Socket.client_session_queue_opts(), :on_flush)
      metadata = %{subject: %{"actor_id" => actor.id}, timestamp: DateTime.utc_now()}

      assert 1 = on_flush.([{attrs, metadata}])

      device = Repo.get_by!(Device, id: client.id, account_id: account.id)
      assert device.firezone_id == "fz-new"
      assert_receive {:confirm_session_durability, ^session_ref}
    end

    test "a same-batch firezone_id collision fails only the losing merge" do
      account = account_fixture()
      actor = actor_fixture(account: account)
      client_a = client_fixture(account: account, actor: actor, firezone_id: "fz-a")
      client_b = client_fixture(account: account, actor: actor, firezone_id: "fz-b")
      token_a = client_token_fixture(account: account, actor: actor)
      token_b = client_token_fixture(account: account, actor: actor)
      ref_a = make_ref()
      ref_b = make_ref()

      :ok = PG.register(client_a.id)
      :ok = PG.register(client_b.id)

      older = DateTime.add(DateTime.utc_now(), -60, :second)
      newer = DateTime.utc_now()

      base = %{
        account_id: account.id,
        actor_id: actor.id,
        # Both entries propose the same previously unused firezone_id.
        firezone_id: "fz-shared",
        public_key: generate_public_key(),
        user_agent: "test-client/1.0",
        remote_ip: {100, 64, 0, 1},
        version: "1.3.0"
      }

      entry_a =
        {Map.merge(base, %{
           session_ref: ref_a,
           device_id: client_a.id,
           token_id: token_a.id,
           inserted_at: older
         }), %{subject: %{"actor_id" => actor.id}, timestamp: older}}

      entry_b =
        {Map.merge(base, %{
           session_ref: ref_b,
           device_id: client_b.id,
           token_id: token_b.id,
           inserted_at: newer
         }), %{subject: %{"actor_id" => actor.id}, timestamp: newer}}

      on_flush = Keyword.fetch!(PortalAPI.Client.Socket.client_session_queue_opts(), :on_flush)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          # Both sessions land; only the losing identity merge is skipped.
          assert 2 = on_flush.([entry_a, entry_b])
        end)

      assert log =~ "another device in the same batch claims this firezone_id"

      device_a = Repo.get_by!(Device, id: client_a.id, account_id: account.id)
      device_b = Repo.get_by!(Device, id: client_b.id, account_id: account.id)

      # The newest session wins the identifier; the loser keeps its old one.
      assert device_b.firezone_id == "fz-shared"
      assert device_a.firezone_id == "fz-a"

      # Both sessions persisted and confirmed durability.
      assert device_a.token_id == token_a.id
      assert device_b.token_id == token_b.id
      assert_receive {:confirm_session_durability, ^ref_a}
      assert_receive {:confirm_session_durability, ^ref_b}
    end

    test "an unattested session preserves last_attested_at history" do
      account = account_fixture()
      actor = actor_fixture(account: account)
      attested_at = DateTime.utc_now() |> DateTime.truncate(:microsecond)

      client =
        client_fixture(account: account, actor: actor)
        |> Ecto.Changeset.change(last_attested_at: attested_at)
        |> Repo.update!()

      token = client_token_fixture(account: account, actor: actor)
      session_ref = make_ref()

      :ok = PG.register(client.id)

      attrs = %{
        session_ref: session_ref,
        account_id: account.id,
        device_id: client.id,
        actor_id: actor.id,
        token_id: token.id,
        public_key: generate_public_key(),
        user_agent: "test-client/1.0",
        remote_ip: {100, 64, 0, 1},
        version: "1.3.0",
        inserted_at: DateTime.utc_now()
      }

      on_flush = Keyword.fetch!(PortalAPI.Client.Socket.client_session_queue_opts(), :on_flush)
      metadata = %{subject: %{"actor_id" => actor.id}, timestamp: DateTime.utc_now()}

      # The entry carries no last_attested_at: this session did not prove
      # possession, but the record of the last successful proof is history
      # and is kept. Whether the CURRENT session is attested lives in
      # presence metadata, not on the row.
      assert 1 = on_flush.([{attrs, metadata}])

      device = Repo.get_by!(Device, id: client.id, account_id: account.id)
      assert DateTime.compare(device.last_attested_at, attested_at) == :eq
    end

    test "a batch keeps the attested snapshot when an unattested reconnect follows" do
      account = account_fixture()
      actor = actor_fixture(account: account)
      client = client_fixture(account: account, actor: actor)
      token = client_token_fixture(account: account, actor: actor)
      ref_attested = make_ref()
      ref_reconnect = make_ref()

      :ok = PG.register(client.id)

      older = DateTime.add(DateTime.utc_now(), -60, :second)
      newer = DateTime.utc_now()

      base = %{
        account_id: account.id,
        device_id: client.id,
        actor_id: actor.id,
        token_id: token.id,
        public_key: generate_public_key(),
        user_agent: "test-client/1.0",
        remote_ip: {100, 64, 0, 1},
        version: "1.3.0"
      }

      attested_entry =
        {Map.merge(base, %{
           session_ref: ref_attested,
           last_attested_device_serial: "C02XK1ZGJGH5",
           last_attested_device_uuid: "7a461ff9-0be2-64a9-a418-539d9a21827b",
           last_attested_cert_fingerprint:
             "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
           last_attested_at: older,
           version: "1.2.9",
           inserted_at: older
         }), %{subject: %{"actor_id" => actor.id}, timestamp: older}}

      reconnect_entry =
        {Map.merge(base, %{session_ref: ref_reconnect, inserted_at: newer}),
         %{subject: %{"actor_id" => actor.id}, timestamp: newer}}

      on_flush = Keyword.fetch!(PortalAPI.Client.Socket.client_session_queue_opts(), :on_flush)

      assert 2 = on_flush.([attested_entry, reconnect_entry])

      device = Repo.get_by!(Device, id: client.id, account_id: account.id)

      # The newest entry wins the session fields, but the attested snapshot
      # from the earlier entry is not dropped: it never reached the database,
      # so the in-database coalesce alone could not have preserved it.
      assert device.last_attested_device_serial == "C02XK1ZGJGH5"
      assert device.last_attested_device_uuid == "7a461ff9-0be2-64a9-a418-539d9a21827b"
      assert device.last_attested_cert_fingerprint
      assert DateTime.compare(device.last_attested_at, older) == :eq
      assert device.last_seen_version == "1.3.0"
      assert device.last_seen_at == newer
      assert_receive {:confirm_session_durability, ^ref_attested}
      assert_receive {:confirm_session_durability, ^ref_reconnect}
    end

    test "a stale attested snapshot does not regress a fresher proof" do
      account = account_fixture()
      actor = actor_fixture(account: account)
      fresh_at = DateTime.utc_now() |> DateTime.truncate(:microsecond)
      stale_at = DateTime.add(fresh_at, -3600, :second)

      client =
        client_fixture(account: account, actor: actor)
        |> Ecto.Changeset.change(
          last_attested_device_serial: "SN-FRESH",
          last_attested_at: fresh_at
        )
        |> Repo.update!()

      token = client_token_fixture(account: account, actor: actor)
      session_ref = make_ref()

      :ok = PG.register(client.id)

      attrs = %{
        session_ref: session_ref,
        account_id: account.id,
        device_id: client.id,
        actor_id: actor.id,
        last_attested_device_serial: "SN-STALE",
        last_attested_at: stale_at,
        token_id: token.id,
        public_key: generate_public_key(),
        user_agent: "test-client/1.0",
        remote_ip: {100, 64, 0, 1},
        version: "1.3.0",
        inserted_at: DateTime.utc_now()
      }

      on_flush = Keyword.fetch!(PortalAPI.Client.Socket.client_session_queue_opts(), :on_flush)
      metadata = %{subject: %{"actor_id" => actor.id}, timestamp: DateTime.utc_now()}

      # Batches can flush out of proof order across nodes; an older proof
      # never replaces a newer one already on the row.
      assert 1 = on_flush.([{attrs, metadata}])

      device = Repo.get_by!(Device, id: client.id, account_id: account.id)
      assert device.last_attested_device_serial == "SN-FRESH"
      assert DateTime.compare(device.last_attested_at, fresh_at) == :eq
    end

    test "a same-batch attested identity collision skips only the losing snapshot" do
      account = account_fixture()
      actor = actor_fixture(account: account)
      client_a = client_fixture(account: account, actor: actor)
      client_b = client_fixture(account: account, actor: actor)
      token_a = client_token_fixture(account: account, actor: actor)
      token_b = client_token_fixture(account: account, actor: actor)
      ref_a = make_ref()
      ref_b = make_ref()

      :ok = PG.register(client_a.id)
      :ok = PG.register(client_b.id)

      older = DateTime.add(DateTime.utc_now(), -60, :second)
      newer = DateTime.utc_now()

      base = %{
        account_id: account.id,
        actor_id: actor.id,
        # A reused MDM record: both entries prove the same MDM device id.
        last_attested_mdm_device_id: "mdm-cloned",
        public_key: generate_public_key(),
        user_agent: "test-client/1.0",
        remote_ip: {100, 64, 0, 1},
        version: "1.3.0"
      }

      entry_a =
        {Map.merge(base, %{
           session_ref: ref_a,
           device_id: client_a.id,
           token_id: token_a.id,
           last_attested_at: older,
           inserted_at: older
         }), %{subject: %{"actor_id" => actor.id}, timestamp: older}}

      entry_b =
        {Map.merge(base, %{
           session_ref: ref_b,
           device_id: client_b.id,
           token_id: token_b.id,
           last_attested_at: newer,
           inserted_at: newer
         }), %{subject: %{"actor_id" => actor.id}, timestamp: newer}}

      on_flush = Keyword.fetch!(PortalAPI.Client.Socket.client_session_queue_opts(), :on_flush)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert 2 = on_flush.([entry_a, entry_b])
        end)

      assert log =~ "another device in the same batch claims this identifier"

      device_a = Repo.get_by!(Device, id: client_a.id, account_id: account.id)
      device_b = Repo.get_by!(Device, id: client_b.id, account_id: account.id)

      # The freshest proof wins the identifier; the loser keeps its session
      # but skips the attested update.
      assert device_b.last_attested_mdm_device_id == "mdm-cloned"
      assert is_nil(device_a.last_attested_mdm_device_id)
      assert is_nil(device_a.last_attested_at)
      assert device_a.token_id == token_a.id
      assert_receive {:confirm_session_durability, ^ref_a}
      assert_receive {:confirm_session_durability, ^ref_b}
    end

    test "a same-batch certificate collision needs both the issuer and the serial" do
      account = account_fixture()
      actor = actor_fixture(account: account)
      client_a = client_fixture(account: account, actor: actor)
      client_b = client_fixture(account: account, actor: actor)
      client_c = client_fixture(account: account, actor: actor)

      :ok = PG.register(client_a.id)
      :ok = PG.register(client_b.id)
      :ok = PG.register(client_c.id)

      older = DateTime.add(DateTime.utc_now(), -60, :second)
      newer = DateTime.utc_now()

      entry = fn client, serial, fingerprint, attested_at ->
        token = client_token_fixture(account: account, actor: actor)

        {%{
           session_ref: make_ref(),
           account_id: account.id,
           device_id: client.id,
           actor_id: actor.id,
           last_attested_cert_issuer: <<"issuer-der">>,
           last_attested_cert_serial: serial,
           last_attested_cert_fingerprint: fingerprint,
           last_attested_at: attested_at,
           token_id: token.id,
           public_key: generate_public_key(),
           user_agent: "test-client/1.0",
           remote_ip: {100, 64, 0, 1},
           version: "1.3.0",
           inserted_at: attested_at
         }, %{subject: %{"actor_id" => actor.id}, timestamp: attested_at}}
      end

      on_flush = Keyword.fetch!(PortalAPI.Client.Socket.client_session_queue_opts(), :on_flush)

      # A and B name the same certificate under one issuer, so only the
      # freshest keeps its snapshot. C shares the issuer but not the serial,
      # which names a different certificate and collides with neither.
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert 3 =
                   on_flush.([
                     entry.(client_a, "S1", "fp-a", older),
                     entry.(client_b, "S1", "fp-b", newer),
                     entry.(client_c, "S2", "fp-c", newer)
                   ])
        end)

      assert log =~ "another device in the same batch claims this identifier"

      assert is_nil(
               Repo.get_by!(Device, id: client_a.id, account_id: account.id).last_attested_at
             )

      assert Repo.get_by!(Device, id: client_b.id, account_id: account.id).last_attested_cert_serial ==
               "S1"

      assert Repo.get_by!(Device, id: client_c.id, account_id: account.id).last_attested_cert_serial ==
               "S2"
    end

    test "skips an attested identity another device row already holds" do
      account = account_fixture()
      actor = actor_fixture(account: account)
      client = client_fixture(account: account, actor: actor)

      _other =
        client_fixture(account: account, actor: actor)
        |> Ecto.Changeset.change(last_attested_mdm_device_id: "mdm-taken")
        |> Repo.update!()

      token = client_token_fixture(account: account, actor: actor)
      session_ref = make_ref()

      :ok = PG.register(client.id)

      attrs = %{
        session_ref: session_ref,
        account_id: account.id,
        device_id: client.id,
        actor_id: actor.id,
        last_attested_mdm_device_id: "mdm-taken",
        last_attested_at: DateTime.utc_now(),
        token_id: token.id,
        public_key: generate_public_key(),
        user_agent: "test-client/1.0",
        remote_ip: {100, 64, 0, 1},
        version: "1.3.0",
        inserted_at: DateTime.utc_now()
      }

      on_flush = Keyword.fetch!(PortalAPI.Client.Socket.client_session_queue_opts(), :on_flush)
      metadata = %{subject: %{"actor_id" => actor.id}, timestamp: DateTime.utc_now()}

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert 1 = on_flush.([{attrs, metadata}])
        end)

      assert log =~ "another device row already holds this identifier"

      device = Repo.get_by!(Device, id: client.id, account_id: account.id)
      assert is_nil(device.last_attested_mdm_device_id)
      assert is_nil(device.last_attested_at)
      assert device.token_id == token.id
      assert_receive {:confirm_session_durability, ^session_ref}
    end

    test "skips a conflicting firezone_id merge but keeps the session" do
      account = account_fixture()
      actor = actor_fixture(account: account)
      client = client_fixture(account: account, actor: actor, firezone_id: "fz-one")
      _other = client_fixture(account: account, actor: actor, firezone_id: "fz-two")
      token = client_token_fixture(account: account, actor: actor)
      session_ref = make_ref()

      :ok = PG.register(client.id)

      attrs = %{
        session_ref: session_ref,
        account_id: account.id,
        device_id: client.id,
        actor_id: actor.id,
        firezone_id: "fz-two",
        token_id: token.id,
        public_key: generate_public_key(),
        user_agent: "test-client/1.0",
        remote_ip: {100, 64, 0, 1},
        version: "1.3.0",
        inserted_at: DateTime.utc_now()
      }

      on_flush = Keyword.fetch!(PortalAPI.Client.Socket.client_session_queue_opts(), :on_flush)
      metadata = %{subject: %{"actor_id" => actor.id}, timestamp: DateTime.utc_now()}

      # The identity merge is skipped (another device row owns fz-two), but the
      # session itself persists and confirms durability.
      assert 1 = on_flush.([{attrs, metadata}])

      device = Repo.get_by!(Device, id: client.id, account_id: account.id)
      assert device.firezone_id == "fz-one"
      assert device.token_id == token.id
      assert_receive {:confirm_session_durability, ^session_ref}
    end

    test "skips a firezone_id merge that another actor's device holds" do
      account = account_fixture()
      actor = actor_fixture(account: account)
      client = client_fixture(account: account, actor: actor, firezone_id: "fz-one")
      _other = client_fixture(account: account, firezone_id: "fz-two")
      token = client_token_fixture(account: account, actor: actor)
      session_ref = make_ref()

      :ok = PG.register(client.id)

      attrs = %{
        session_ref: session_ref,
        account_id: account.id,
        device_id: client.id,
        actor_id: actor.id,
        firezone_id: "fz-two",
        token_id: token.id,
        public_key: generate_public_key(),
        user_agent: "test-client/1.0",
        remote_ip: {100, 64, 0, 1},
        version: "1.3.0",
        inserted_at: DateTime.utc_now()
      }

      on_flush = Keyword.fetch!(PortalAPI.Client.Socket.client_session_queue_opts(), :on_flush)
      metadata = %{subject: %{"actor_id" => actor.id}, timestamp: DateTime.utc_now()}

      assert 1 = on_flush.([{attrs, metadata}])
      assert Repo.get_by!(Device, id: client.id, account_id: account.id).firezone_id == "fz-one"
      assert_receive {:confirm_session_durability, ^session_ref}
    end

    test "does not confirm durability when the session log write fails" do
      account = account_fixture()
      actor = actor_fixture(account: account)
      client = client_fixture(account: account, actor: actor)
      token = client_token_fixture(account: account, actor: actor)
      session_ref = make_ref()

      :ok = PG.register(client.id)

      attrs = %{
        session_ref: session_ref,
        account_id: account.id,
        device_id: client.id,
        token_id: token.id,
        public_key: generate_public_key(),
        user_agent: "test-client/1.0",
        remote_ip: {100, 64, 0, 1},
        remote_ip_location_region: "US",
        version: "1.3.0",
        inserted_at: DateTime.utc_now()
      }

      on_flush = Keyword.fetch!(PortalAPI.Client.Socket.client_session_queue_opts(), :on_flush)

      # A NUL byte in the subject fails only the session_log insert (jsonb
      # rejects it), not the device upsert. The session lands but, because its
      # log did not, its durability is left unconfirmed so the timer can retry.
      metadata = %{subject: %{"actor_name" => "bad\0name"}, timestamp: DateTime.utc_now()}

      assert 1 = on_flush.([{attrs, metadata}])
      assert Repo.get_by!(Device, id: client.id, account_id: account.id).last_seen_at
      assert Repo.all(from(sl in SessionLog, where: sl.account_id == ^account.id)) == []
      refute_receive {:confirm_session_durability, ^session_ref}
    end

    test "disconnects entries whose token was deleted without confirming durability" do
      account = account_fixture()
      actor = actor_fixture(account: account)
      client = client_fixture(account: account, actor: actor)
      token = client_token_fixture(account: account, actor: actor)
      session_ref = make_ref()

      :ok = PG.register(client.id)
      Repo.delete!(token)

      attrs = %{
        session_ref: session_ref,
        account_id: account.id,
        device_id: client.id,
        token_id: token.id,
        public_key: generate_public_key(),
        user_agent: "test-client/1.0",
        remote_ip: {100, 64, 0, 1},
        remote_ip_location_region: "US",
        version: "1.3.0",
        inserted_at: DateTime.utc_now()
      }

      on_flush = Keyword.fetch!(PortalAPI.Client.Socket.client_session_queue_opts(), :on_flush)

      metadata = %{subject: %{"actor_id" => actor.id}, timestamp: DateTime.utc_now()}

      assert 0 = on_flush.([{attrs, metadata}])

      device = Repo.get_by!(Device, id: client.id, account_id: account.id)
      assert is_nil(device.token_id)
      assert is_nil(device.last_seen_at)
      assert Repo.all(from(sl in SessionLog, where: sl.account_id == ^account.id)) == []
      assert_receive {:disconnect, ^session_ref}
      refute_receive :disconnect
      refute_receive {:confirm_session_durability, ^session_ref}
    end

    test "disconnects the whole device when it was deleted" do
      account = account_fixture()
      actor = actor_fixture(account: account)
      client = client_fixture(account: account, actor: actor)
      token = client_token_fixture(account: account, actor: actor)
      session_ref = make_ref()

      :ok = PG.register(client.id)
      Repo.delete!(Repo.get_by!(Device, id: client.id, account_id: account.id))

      attrs = %{
        session_ref: session_ref,
        account_id: account.id,
        device_id: client.id,
        token_id: token.id,
        public_key: generate_public_key(),
        user_agent: "test-client/1.0",
        remote_ip: {100, 64, 0, 1},
        remote_ip_location_region: "US",
        version: "1.3.0",
        inserted_at: DateTime.utc_now()
      }

      on_flush = Keyword.fetch!(PortalAPI.Client.Socket.client_session_queue_opts(), :on_flush)

      metadata = %{subject: %{"actor_id" => actor.id}, timestamp: DateTime.utc_now()}

      assert 0 = on_flush.([{attrs, metadata}])

      assert_receive :disconnect
      refute_receive {:confirm_session_durability, ^session_ref}
    end
  end

  describe "gateway session queue callback" do
    test "inserts gateway sessions and confirms durability" do
      account = account_fixture()
      site = site_fixture(account: account)
      gateway = gateway_fixture(account: account, site: site)
      token = gateway_token_fixture(account: account, site: site)
      session_ref = make_ref()

      :ok = PG.register(gateway.id)

      attrs = %{
        session_ref: session_ref,
        account_id: account.id,
        device_id: gateway.id,
        token_id: token.id,
        public_key: gateway.public_key,
        user_agent: "test-gateway/1.0",
        remote_ip: {100, 64, 0, 2},
        remote_ip_location_region: "US",
        version: "1.3.0",
        inserted_at: DateTime.utc_now()
      }

      on_flush = Keyword.fetch!(PortalAPI.Gateway.Socket.gateway_session_queue_opts(), :on_flush)

      timestamp = DateTime.utc_now()

      assert 1 = on_flush.([{attrs, %{timestamp: timestamp}}])

      device = Repo.get_by!(Device, id: gateway.id, account_id: account.id)
      assert device.token_id == token.id
      assert device.last_seen_at == timestamp
      assert_receive {:confirm_session_durability, ^session_ref}

      assert [session_log] = Repo.all(from(sl in SessionLog, where: sl.account_id == ^account.id))
      assert session_log.context == :gateway
      assert session_log.timestamp == timestamp
      assert session_log.subject["gateway_id"] == gateway.id
      assert session_log.subject["token_id"] == token.id
    end
  end

  describe "policy authorization queue callback" do
    setup do
      account = account_fixture()
      actor = actor_fixture(account: account)
      client = client_fixture(account: account, actor: actor)
      site = site_fixture(account: account)
      gateway = gateway_fixture(account: account, site: site)
      resource = resource_fixture(account: account, site: site)
      group = group_fixture(account: account)
      policy = policy_fixture(account: account, group: group, resource: resource)
      membership = membership_fixture(account: account, actor: actor, group: group)
      token = client_token_fixture(account: account, actor: actor)

      %{
        account: account,
        client: client,
        gateway: gateway,
        resource: resource,
        policy: policy,
        membership: membership,
        token: token
      }
    end

    test "inserts policy authorizations and confirms authz durability", ctx do
      authorization_id = Ecto.UUID.generate()
      :ok = PG.register(ctx.gateway.id)

      attrs = policy_authorization_attrs(ctx, %{id: authorization_id})

      on_flush =
        Keyword.fetch!(PortalAPI.Client.Protocol.policy_authorization_queue_opts(), :on_flush)

      assert 1 = on_flush.([{attrs, grant_snapshot(ctx)}])
      assert Repo.get_by(PolicyAuthorization, id: authorization_id, account_id: ctx.account.id)
      assert_receive {:confirm_authz_durability, ^authorization_id}
    end

    test "rejects a policy authorization decided on a policy that has since changed", ctx do
      authorization_id = Ecto.UUID.generate()
      :ok = PG.register(ctx.gateway.id)

      attrs = policy_authorization_attrs(ctx, %{id: authorization_id})

      snapshot = %{
        grant_snapshot(ctx)
        | policy_updated_at: DateTime.add(ctx.policy.updated_at, -1, :second)
      }

      on_flush =
        Keyword.fetch!(PortalAPI.Client.Protocol.policy_authorization_queue_opts(), :on_flush)

      assert 0 = on_flush.([{attrs, snapshot}])
      refute Repo.get_by(PolicyAuthorization, id: authorization_id, account_id: ctx.account.id)
      assert_receive {:reject_access, %PolicyAuthorization{id: ^authorization_id}}
      refute_received {:confirm_authz_durability, ^authorization_id}
    end

    test "rejects policy authorizations that fail FK partitioning", ctx do
      authorization_id = Ecto.UUID.generate()
      :ok = PG.register(ctx.gateway.id)

      attrs =
        policy_authorization_attrs(ctx, %{
          id: authorization_id,
          policy_id: Ecto.UUID.generate()
        })

      on_flush =
        Keyword.fetch!(PortalAPI.Client.Protocol.policy_authorization_queue_opts(), :on_flush)

      assert 0 = on_flush.([{attrs, nil}])
      refute Repo.get_by(PolicyAuthorization, id: authorization_id, account_id: ctx.account.id)
      assert_receive {:reject_access, %PolicyAuthorization{id: ^authorization_id}}
    end

    test "writes a pool grant whose receiver is still in the pool's group", ctx do
      {attrs, snapshot, _target_membership} = group_pool_grant(ctx)
      authorization_id = attrs.id

      on_flush =
        Keyword.fetch!(PortalAPI.Client.Protocol.policy_authorization_queue_opts(), :on_flush)

      assert 1 = on_flush.([{attrs, snapshot}])
      assert Repo.get_by(PolicyAuthorization, id: authorization_id, account_id: ctx.account.id)
      assert_receive {:confirm_authz_durability, ^authorization_id}
    end

    test "rejects a pool grant whose receiver left the pool's group before its flush", ctx do
      {attrs, snapshot, target_membership} = group_pool_grant(ctx)
      authorization_id = attrs.id
      Repo.delete!(target_membership)

      on_flush =
        Keyword.fetch!(PortalAPI.Client.Protocol.policy_authorization_queue_opts(), :on_flush)

      assert 0 = on_flush.([{attrs, snapshot}])
      refute Repo.get_by(PolicyAuthorization, id: authorization_id, account_id: ctx.account.id)
      assert_receive {:reject_access, %PolicyAuthorization{id: ^authorization_id}}
      refute_received {:confirm_authz_durability, ^authorization_id}
    end

    test "checks the receivers of every group pool in one query", ctx do
      {kept, kept_snapshot, _membership} = group_pool_grant(ctx)
      {left, left_snapshot, left_membership} = group_pool_grant(ctx)
      {other, other_snapshot, _membership} = group_pool_grant(ctx)
      Repo.delete!(left_membership)

      on_flush =
        Keyword.fetch!(PortalAPI.Client.Protocol.policy_authorization_queue_opts(), :on_flush)

      queries =
        capture_queries(fn ->
          assert 2 =
                   on_flush.([
                     {kept, kept_snapshot},
                     {left, left_snapshot},
                     {other, other_snapshot}
                   ])
        end)

      assert Enum.count(queries, &(&1 =~ ~s("device_actors"))) == 1

      assert Repo.get_by(PolicyAuthorization, id: kept.id, account_id: ctx.account.id)
      assert Repo.get_by(PolicyAuthorization, id: other.id, account_id: ctx.account.id)
      refute Repo.get_by(PolicyAuthorization, id: left.id, account_id: ctx.account.id)
    end

    test "rejects a pool grant whose receiver is no longer listed", ctx do
      {kept, kept_snapshot} = listed_pool_grant(ctx, & &1.id)
      {removed, removed_snapshot} = listed_pool_grant(ctx, fn _target -> ctx.client.id end)

      on_flush =
        Keyword.fetch!(PortalAPI.Client.Protocol.policy_authorization_queue_opts(), :on_flush)

      assert 1 = on_flush.([{kept, kept_snapshot}, {removed, removed_snapshot}])
      assert Repo.get_by(PolicyAuthorization, id: kept.id, account_id: ctx.account.id)
      refute Repo.get_by(PolicyAuthorization, id: removed.id, account_id: ctx.account.id)
    end
  end

  defp listed_pool_grant(ctx, listed_device_id) do
    {attrs, snapshot, _membership} = group_pool_grant(ctx)

    criteria =
      DeviceMembershipCriteria.devices([listed_device_id.(%{id: attrs.receiving_device_id})])

    Portal.Resource
    |> Repo.get_by!(id: attrs.resource_id)
    |> Ecto.Changeset.change(device_membership_criteria: criteria)
    |> Repo.update!()

    resource = Repo.get_by!(Portal.Resource, id: attrs.resource_id)
    {attrs, %{snapshot | resource_updated_at: resource.updated_at}}
  end

  defp group_pool_grant(ctx) do
    group = group_fixture(account: ctx.account)
    pool = actor_group_pool_resource_fixture(account: ctx.account, group: group)
    policy = policy_fixture(account: ctx.account, group: group, resource: pool)
    target_actor = actor_fixture(account: ctx.account)

    target_membership =
      membership_fixture(account: ctx.account, actor: target_actor, group: group)

    target = client_fixture(account: ctx.account, actor: target_actor)
    :ok = PG.register(target.id)

    attrs =
      policy_authorization_attrs(ctx, %{
        policy_id: policy.id,
        resource_id: pool.id,
        receiving_device_id: target.id,
        membership_id: nil
      })

    snapshot = %{
      policy_updated_at: policy.updated_at,
      resource_updated_at: pool.updated_at,
      device_verified?: false
    }

    {attrs, snapshot, target_membership}
  end

  defp grant_snapshot(ctx) do
    %{
      policy_updated_at: ctx.policy.updated_at,
      resource_updated_at: ctx.resource.updated_at,
      device_verified?: false
    }
  end

  defp policy_authorization_attrs(ctx, overrides) do
    defaults = %{
      id: Ecto.UUID.generate(),
      account_id: ctx.account.id,
      token_id: ctx.token.id,
      policy_id: ctx.policy.id,
      initiating_device_id: ctx.client.id,
      receiving_device_id: ctx.gateway.id,
      resource_id: ctx.resource.id,
      membership_id: ctx.membership.id,
      initiator_remote_ip: {100, 64, 0, 1},
      initiator_user_agent: "test-client/1.0",
      receiver_remote_ip: %Postgrex.INET{address: {100, 64, 0, 2}},
      expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
      inserted_at: DateTime.utc_now()
    }

    Map.merge(defaults, overrides)
  end
end
