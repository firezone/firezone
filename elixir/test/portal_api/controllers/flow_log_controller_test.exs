defmodule PortalAPI.FlowLogControllerTest do
  use PortalAPI.ConnCase, async: true

  import Portal.AccountFixtures
  import Portal.FlowLogFixtures

  alias Portal.FlowLog
  alias Portal.FlowLogToken

  setup do
    %{account: account_fixture()}
  end

  defp expires_at, do: DateTime.add(DateTime.utc_now(), 3600, :second)

  defp timestamp(time), do: Date.to_iso8601(Date.utc_today()) <> "T" <> time <> "Z"

  defp datetime(time) do
    {:ok, datetime, 0} = DateTime.from_iso8601(timestamp(time))
    datetime
  end

  # Sign the request: mint the per-authorization ingest token from `claims` (the
  # attribution snapshot) and attach it as the Bearer credential. Every record in
  # the request is attributed to this single token.
  defp authorize(conn, account, claims \\ %{}) do
    token = FlowLogToken.mint(account, flow_log_token_claims(claims), expires_at())
    put_req_header(conn, "authorization", "Bearer " <> token)
  end

  # A record body: the network 6-tuple, the flow window, and the counters.
  # Attribution comes from the request token, never the body. `overrides` change
  # the body fields.
  defp build_record(overrides \\ %{}) do
    Map.merge(
      %{
        "protocol" => "tcp",
        "inner_src_ip" => "100.64.0.1",
        "inner_src_port" => 12_345,
        "inner_dst_ip" => "10.0.0.5",
        "inner_dst_port" => 443,
        "outers" => [
          %{
            "src_ip" => "198.51.100.1",
            "src_port" => 51_820,
            "dst_ip" => "203.0.113.7",
            "dst_port" => 51_820
          }
        ],
        "flow_start" => timestamp("10:00:00.000000"),
        "flow_end" => timestamp("10:05:00.000000"),
        "last_packet" => timestamp("10:04:59.000000"),
        "rx_packets" => 10,
        "tx_packets" => 12,
        "rx_bytes" => 1024,
        "tx_bytes" => 2048
      },
      overrides
    )
  end

  # One device per actor and no add-ons: a device allowance of seats + 10 +
  # div(seats, 10).
  defp device_limits(seats) do
    %{
      monthly_active_users_count: seats,
      connected_devices_per_actor: 1,
      adhoc_service_accounts_count: 0
    }
  end

  defp records(ports), do: Enum.map(ports, &build_record(%{"inner_src_port" => &1}))

  defp post_logs(conn, records) do
    post(conn, "/ingestion/flow_logs", %{"flow_logs" => records})
  end

  # Runs `post` and returns the log, asserting a 202 that drops `dropped`
  # records and stores `stored`.
  defp assert_dropped(post, dropped, stored \\ 0) do
    logged =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{"data" => %{"status" => "accepted", "dropped" => ^dropped}} =
                 post.() |> json_response(202)
      end)

    assert logged =~ "Dropped invalid flow log records"
    assert length(Repo.all(FlowLog)) == stored
    logged
  end

  defp unique_ip do
    counter = System.unique_integer([:positive, :monotonic])

    {10, rem(div(counter, 65_536), 256), rem(div(counter, 256), 256), rem(counter, 254) + 1}
  end

  describe "create/2 request shape" do
    test "returns 413 when batch exceeds 10k records", %{conn: conn, account: account} do
      records = for _ <- 1..10_001, do: build_record()

      conn = conn |> authorize(account) |> post_logs(records)

      assert %{"status" => 413, "detail" => "Batch size exceeds maximum of 10000"} =
               json_response(conn, 413)

      assert Repo.all(FlowLog) == []
    end

    test "returns 400 when flow_logs key is missing", %{conn: conn, account: account} do
      conn = conn |> authorize(account) |> post("/ingestion/flow_logs", %{"something" => "else"})

      assert %{"status" => 400, "detail" => "Expected a \"flow_logs\" array"} =
               json_response(conn, 400)
    end

    test "returns 400 when flow_logs is not a list", %{conn: conn, account: account} do
      conn =
        conn |> authorize(account) |> post("/ingestion/flow_logs", %{"flow_logs" => "not a list"})

      assert %{"status" => 400} = json_response(conn, 400)
    end

    test "drops records that are not JSON objects", %{conn: conn, account: account} do
      ExUnit.CaptureLog.capture_log(fn ->
        conn = conn |> authorize(account) |> post_logs(["not a map", 42, nil])

        assert %{"data" => %{"dropped" => 3, "validation_errors" => errors}} =
                 json_response(conn, 202)

        assert errors["0"]["record"] == ["must be a JSON object"]
        assert errors["1"]["record"] == ["must be a JSON object"]
        assert errors["2"]["record"] == ["must be a JSON object"]
      end)
    end
  end

  describe "create/2 request authentication" do
    test "rejects an unauthenticated malformed JSON request before decoding it", %{conn: conn} do
      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> post("/ingestion/flow_logs", "{")

      assert %{"status" => 401, "detail" => "Authentication credentials were missing or invalid."} =
               json_response(conn, 401)
    end

    test "returns 401 when the Authorization header is missing", %{conn: conn} do
      conn = post_logs(conn, [build_record()])

      assert %{"status" => 401, "detail" => "Authentication credentials were missing or invalid."} =
               json_response(conn, 401)
    end

    test "drops a batch whose token signature is tampered", %{conn: conn, account: account} do
      token = FlowLogToken.mint(account, flow_log_token_claims(), expires_at())

      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> token <> "x")
        |> post_logs([build_record()])

      assert json_response(conn, 200) == %{"data" => %{"status" => "ok"}}
      assert Repo.all(FlowLog) == []
    end

    test "drops a batch signed with the wrong account key", %{conn: conn} do
      account = account_fixture()
      impostor = %{account | ingest_signing_key: :crypto.strong_rand_bytes(32)}
      token = FlowLogToken.mint(impostor, flow_log_token_claims(), expires_at())

      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> token)
        |> post_logs([build_record()])

      assert json_response(conn, 200) == %{"data" => %{"status" => "ok"}}
      assert Repo.all(FlowLog) == []
    end

    test "returns 401 when the token is expired", %{conn: conn, account: account} do
      expired =
        FlowLogToken.mint(
          account,
          flow_log_token_claims(),
          DateTime.add(DateTime.utc_now(), -40 * 86_400, :second)
        )

      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> expired)
        |> post_logs([build_record()])

      assert %{"status" => 401} = json_response(conn, 401)
    end

    test "returns 401 when the token says uploads are disabled", %{conn: conn, account: account} do
      conn =
        conn
        |> authorize(account, %{"uploads_enabled" => false})
        |> post_logs([build_record()])

      assert %{
               "status" => 401,
               "detail" => "Flow log uploads are not enabled for this authorization"
             } = json_response(conn, 401)

      assert Repo.all(FlowLog) == []
    end

    test "counts each rejected token by reason", %{conn: conn, account: account} do
      test_pid = self()
      handler_id = "test-flow-log-unauthorized-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:portal, :flow_logs, :upload_unauthorized],
        fn event, measurements, metadata, _config ->
          if self() == test_pid, do: send(test_pid, {event, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      unknown = %Portal.Account{
        id: Ecto.UUID.generate(),
        ingest_signing_key: :crypto.strong_rand_bytes(32)
      }

      impostor = %{account | ingest_signing_key: :crypto.strong_rand_bytes(32)}
      past = DateTime.add(DateTime.utc_now(), -40 * 86_400, :second)

      cases = [
        {:missing, nil},
        {:malformed, "not-a-jwt"},
        {:unknown_account, FlowLogToken.mint(unknown, flow_log_token_claims(), expires_at())},
        {:invalid, FlowLogToken.mint(impostor, flow_log_token_claims(), expires_at())},
        {:expired, FlowLogToken.mint(account, flow_log_token_claims(), past)},
        {:uploads_disabled,
         FlowLogToken.mint(
           account,
           flow_log_token_claims(%{"uploads_enabled" => false}),
           expires_at()
         )}
      ]

      for {reason, token} <- cases do
        request =
          if token, do: put_req_header(conn, "authorization", "Bearer " <> token), else: conn

        response = post_logs(request, [build_record()])

        if reason in [:unknown_account, :invalid] do
          assert json_response(response, 200) == %{"data" => %{"status" => "ok"}}
        else
          assert %{"status" => 401} = json_response(response, 401)
        end

        assert_received {[:portal, :flow_logs, :upload_unauthorized], %{count: 1},
                         %{reason: ^reason}}
      end
    end

    test "answers an unknown account and a bad signature like a stored batch, storing nothing", %{
      conn: conn,
      account: account
    } do
      unknown = %Portal.Account{
        id: Ecto.UUID.generate(),
        ingest_signing_key: :crypto.strong_rand_bytes(32)
      }

      impostor = %{account | ingest_signing_key: :crypto.strong_rand_bytes(32)}

      [unknown_response, invalid_response, stored_response] =
        for signer <- [unknown, impostor, account] do
          token = FlowLogToken.mint(signer, flow_log_token_claims(), expires_at())

          conn
          |> put_req_header("authorization", "Bearer " <> token)
          |> post_logs([build_record()])
          |> json_response(200)
        end

      assert unknown_response == invalid_response
      assert unknown_response == stored_response
      assert [%FlowLog{account_id: account_id}] = Repo.all(FlowLog)
      assert account_id == account.id
    end

    test "rejects a rate-limited malformed JSON request before decoding it", %{
      conn: conn,
      account: account
    } do
      Portal.Config.put_env_override(:portal, PortalAPI.Plugs.IngestionRateLimit,
        refill_rate: 1,
        capacity: 1
      )

      remote_ip = unique_ip()

      first_conn =
        conn
        |> Map.put(:remote_ip, remote_ip)
        |> authorize(account)
        |> post_logs([build_record()])

      assert %{"data" => %{"status" => "ok"}} = json_response(first_conn, 200)

      second_conn =
        conn
        |> Map.put(:remote_ip, remote_ip)
        |> authorize(account)
        |> put_req_header("content-type", "application/json")
        |> post("/ingestion/flow_logs", "{")

      assert %{"status" => 429} = json_response(second_conn, 429)
    end

    test "returns 401 when the token has no uploads_enabled claim", %{
      conn: conn,
      account: account
    } do
      claims = Map.delete(flow_log_token_claims(), "uploads_enabled")
      token = FlowLogToken.mint(account, claims, expires_at())

      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> token)
        |> post_logs([build_record()])

      assert %{"status" => 401} = json_response(conn, 401)
    end
  end

  describe "row limit config" do
    test "several devices are needed to block the smallest account" do
      config = Application.fetch_env!(:portal, PortalAPI.FlowLogController)

      devices =
        Portal.Accounts.Limits.device_allowance(%Portal.Accounts.Limits{
          monthly_active_users_count: 0,
          connected_devices_per_actor: 0,
          adhoc_service_accounts_count: 0
        })

      assert devices * config[:account_refill_rate_per_device] >=
               5 * config[:initiator_refill_rate]

      assert devices * config[:account_capacity_per_device] >= 5 * config[:initiator_capacity]
    end
  end

  describe "create/2 row limits" do
    # An initiator holds 10 rows and a responder 20; both refill 1 row/s. Each
    # account holds 1 row and refills 1 row/s per device in its device allowance.
    setup do
      Portal.Config.put_env_override(:portal, PortalAPI.FlowLogController,
        initiator_refill_rate: 1,
        initiator_capacity: 10,
        responder_refill_rate: 1,
        responder_capacity: 20,
        account_refill_rate_per_device: 1,
        account_capacity_per_device: 1
      )

      test_pid = self()
      handler_id = "test-flow-log-denied-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:portal, :flow_logs, :upload_denied],
        fn
          _event, _measurements, %{bucket: :ip}, _config ->
            :ok

          event, measurements, metadata, _config ->
            send(test_pid, {event, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      :ok
    end

    test "returns 429 when the reporting device runs out of rows", %{
      conn: conn,
      account: account
    } do
      device_id = Ecto.UUID.generate()

      first_conn =
        conn
        |> Map.put(:remote_ip, unique_ip())
        |> authorize(account, %{"initiator_device_id" => device_id})
        |> post_logs(records(1..10))

      assert json_response(first_conn, 200)

      # A new token and a new IP do not reset the device's allowance.
      second_conn =
        conn
        |> Map.put(:remote_ip, unique_ip())
        |> authorize(account, %{"initiator_device_id" => device_id})
        |> post_logs(records(11..20))

      assert %{"status" => 429} = json_response(second_conn, 429)
      assert [retry_after] = get_resp_header(second_conn, "retry-after")
      assert String.to_integer(retry_after) >= 1
      assert Repo.aggregate(FlowLog, :count) == 10
    end

    test "counts a device that runs out of rows", %{conn: conn, account: account} do
      claims = %{"initiator_device_id" => Ecto.UUID.generate()}

      assert conn |> authorize(account, claims) |> post_logs(records(1..10)) |> json_response(200)
      refute_received {[:portal, :flow_logs, :upload_denied], _, _}

      conn = conn |> authorize(account, claims) |> post_logs(records(11..20))
      assert %{"status" => 429} = json_response(conn, 429)

      assert_received {[:portal, :flow_logs, :upload_denied], %{count: 1},
                       %{bucket: :device, role: :initiator}}
    end

    test "an account's limits override the device bucket", %{conn: conn} do
      account =
        account_fixture(%{
          limits: %{flow_log_initiator_refill_rate: 1, flow_log_initiator_capacity: 30}
        })

      claims = %{"initiator_device_id" => Ecto.UUID.generate()}

      for range <- [1..10, 11..20, 21..30] do
        assert conn
               |> authorize(account, claims)
               |> post_logs(records(range))
               |> json_response(200)
      end

      conn = conn |> authorize(account, claims) |> post_logs(records(31..40))
      assert %{"status" => 429} = json_response(conn, 429)
    end

    test "a responder has its own, larger bucket", %{conn: conn, account: account} do
      device_id = Ecto.UUID.generate()
      claims = %{"role" => "responder", "responder_device_id" => device_id}

      first_conn =
        conn
        |> authorize(account, claims)
        |> post_logs(records(1..20))

      assert json_response(first_conn, 200)

      second_conn =
        conn
        |> authorize(account, claims)
        |> post_logs(records(21..30))

      assert %{"status" => 429} = json_response(second_conn, 429)

      assert_received {[:portal, :flow_logs, :upload_denied], %{count: 1},
                       %{bucket: :device, role: :responder}}

      # The responder's rows did not touch the same device's initiator bucket.
      initiator_conn =
        conn
        |> authorize(account, %{"initiator_device_id" => device_id})
        |> post_logs(records(31..40))

      assert json_response(initiator_conn, 200)
    end

    test "returns 429 when the account runs out of rows", %{conn: conn} do
      account = account_fixture(%{limits: device_limits(0)})

      first_conn =
        conn
        |> authorize(account)
        |> post_logs(records(1..10))

      assert json_response(first_conn, 200)

      second_conn =
        conn
        |> authorize(account)
        |> post_logs(records(11..20))

      assert %{"status" => 429} = json_response(second_conn, 429)
      assert Repo.aggregate(FlowLog, :count) == 10

      assert_received {[:portal, :flow_logs, :upload_denied], %{count: 1},
                       %{bucket: :account, role: :initiator}}
    end

    test "an account's limits override the account bucket", %{conn: conn} do
      account =
        account_fixture(%{
          limits:
            Map.merge(device_limits(0), %{
              flow_log_account_refill_rate: 1,
              flow_log_account_capacity: 20
            })
        })

      for range <- [1..10, 11..20] do
        assert conn |> authorize(account) |> post_logs(records(range)) |> json_response(200)
      end

      conn = conn |> authorize(account) |> post_logs(records(21..30))
      assert %{"status" => 429} = json_response(conn, 429)
    end

    test "the account allowance grows with the device allowance", %{conn: conn} do
      account = account_fixture(%{limits: device_limits(10)})

      for range <- [1..10, 11..20] do
        conn =
          conn
          |> authorize(account)
          |> post_logs(records(range))

        assert json_response(conn, 200)
      end
    end

    test "an unlimited device allowance has no account limit", %{conn: conn, account: account} do
      for range <- [1..10, 11..20, 21..30] do
        conn =
          conn
          |> authorize(account)
          |> post_logs(records(range))

        assert json_response(conn, 200)
      end
    end

    test "a device over its allowance does not spend the account's", %{conn: conn} do
      account = account_fixture(%{limits: device_limits(10)})
      device_id = Ecto.UUID.generate()

      for {range, status} <- [{1..10, 200}, {11..20, 429}] do
        conn =
          conn
          |> authorize(account, %{"initiator_device_id" => device_id})
          |> post_logs(records(range))

        assert json_response(conn, status)
      end

      other_conn =
        conn
        |> authorize(account)
        |> post_logs(records(21..30))

      assert json_response(other_conn, 200)
    end

    test "a batch larger than the burst is rejected", %{conn: conn, account: account} do
      conn =
        conn
        |> authorize(account)
        |> post_logs(records(1..11))

      assert %{"status" => 429} = json_response(conn, 429)
      assert Repo.all(FlowLog) == []
    end
  end

  describe "create/2 single policy authorization" do
    test "drops a record that names another authz id", %{conn: conn, account: account} do
      authz_id = Ecto.UUID.generate()

      records = [
        build_record(),
        build_record(%{
          "inner_src_port" => 2222,
          "policy_authorization_id" => Ecto.UUID.generate()
        })
      ]

      assert_dropped(
        fn ->
          conn
          |> authorize(account, %{"policy_authorization_id" => authz_id})
          |> post_logs(records)
        end,
        1,
        1
      )

      [log] = Repo.all(FlowLog)
      assert log.policy_authorization_id == authz_id
      assert log.inner_src_port == 12_345
    end

    test "accepts records that match the token's authz id and persists it", %{
      conn: conn,
      account: account
    } do
      authz_id = Ecto.UUID.generate()

      conn =
        conn
        |> authorize(account, %{"policy_authorization_id" => authz_id})
        |> post_logs([build_record(%{"policy_authorization_id" => authz_id})])

      assert %{"data" => %{"status" => "ok"}} = json_response(conn, 200)

      [log] = Repo.all(FlowLog)
      assert log.policy_authorization_id == authz_id
    end

    test "a record omitting the authz id is attributed to the token", %{
      conn: conn,
      account: account
    } do
      authz_id = Ecto.UUID.generate()

      conn =
        conn
        |> authorize(account, %{"policy_authorization_id" => authz_id})
        |> post_logs([build_record()])

      assert %{"data" => %{"status" => "ok"}} = json_response(conn, 200)

      [log] = Repo.all(FlowLog)
      assert log.policy_authorization_id == authz_id
    end
  end

  describe "create/2 persistence" do
    test "returns 200 and persists attribution from the token", %{conn: conn, account: account} do
      initiator_device_id = Ecto.UUID.generate()
      resource_id = Ecto.UUID.generate()
      policy_id = Ecto.UUID.generate()
      initiator_actor_id = Ecto.UUID.generate()
      initiator_auth_provider_id = Ecto.UUID.generate()

      conn =
        authorize(conn, account, %{
          "initiator_device_id" => initiator_device_id,
          "resource_id" => resource_id,
          "policy_id" => policy_id,
          "initiator_actor_id" => initiator_actor_id,
          "initiator_auth_provider_id" => initiator_auth_provider_id,
          "resource_name" => "prod-db",
          "resource_address" => "10.0.0.5",
          "initiator_actor_email" => "user@example.com",
          "initiator_actor_name" => "Some User"
        })

      conn = post_logs(conn, [build_record()])

      assert %{"data" => %{"status" => "ok"}} = json_response(conn, 200)

      [log] = Repo.all(FlowLog)
      assert log.account_id == account.id
      assert log.initiator_device_id == initiator_device_id
      assert log.role == :initiator
      assert log.resource_id == resource_id
      assert log.policy_id == policy_id
      assert log.initiator_auth_provider_id == initiator_auth_provider_id
      assert log.resource_name == "prod-db"
      assert log.resource_address == "10.0.0.5"
      assert log.initiator_actor_id == initiator_actor_id
      assert log.initiator_actor_email == "user@example.com"
      assert log.initiator_actor_name == "Some User"
      assert log.protocol == :tcp
      assert log.inner_dst_port == 443
    end

    test "preserves microsecond precision on authorized_at from the token", %{
      conn: conn,
      account: account
    } do
      conn = authorize(conn, account, %{"authorized_at" => timestamp("09:59:00.123456")})

      assert %{"data" => %{"status" => "ok"}} =
               post_logs(conn, [build_record()]) |> json_response(200)

      [log] = Repo.all(FlowLog)
      assert log.authorized_at == datetime("09:59:00.123456")
    end

    test "persists the connecting client's device telemetry from the token", %{
      conn: conn,
      account: account
    } do
      initiator_device_uuid = Ecto.UUID.generate()
      identifier_for_vendor = Ecto.UUID.generate()

      conn =
        authorize(conn, account, %{
          "initiator_client_version" => "1.5.1",
          "initiator_device_os_name" => "Android",
          "initiator_device_os_version" => "14",
          "initiator_device_serial" => "SN-9000",
          "initiator_device_uuid" => initiator_device_uuid,
          "initiator_device_identifier_for_vendor" => identifier_for_vendor,
          "initiator_device_firebase_installation_id" => "fId-xyz789"
        })

      post_logs(conn, [build_record()])

      [log] = Repo.all(FlowLog)
      assert log.initiator_client_version == "1.5.1"
      assert log.initiator_device_os_name == "Android"
      assert log.initiator_device_os_version == "14"
      assert log.initiator_device_serial == "SN-9000"
      assert log.initiator_device_uuid == initiator_device_uuid
      assert log.initiator_device_identifier_for_vendor == identifier_for_vendor
      assert log.initiator_device_firebase_installation_id == "fId-xyz789"
    end

    test "the body cannot override the token's attribution", %{conn: conn, account: account} do
      initiator_device_id = Ecto.UUID.generate()

      conn = authorize(conn, account, %{"initiator_device_id" => initiator_device_id})

      record =
        build_record(%{
          # These body keys must be ignored; attribution comes from the token.
          "initiator_device_id" => Ecto.UUID.generate(),
          "role" => "responder",
          "account_id" => Ecto.UUID.generate()
        })

      post_logs(conn, [record])

      [log] = Repo.all(FlowLog)
      assert log.initiator_device_id == initiator_device_id
      assert log.role == :initiator
      assert log.account_id == account.id
    end

    test "network fields and counters land in typed columns", %{conn: conn, account: account} do
      record =
        build_record(%{
          "rx_bytes" => 2048,
          "tx_bytes" => 512,
          "rx_packets" => 7,
          "tx_packets" => 9,
          "domain" => "db.example.com",
          "outers" => [
            %{
              "dst_ip" => "203.0.113.7",
              "dst_port" => 51_820
            },
            %{
              "src_ip" => "198.51.100.9",
              "src_port" => 42_000,
              "dst_ip" => "203.0.113.8",
              "dst_port" => 443,
              "path_activated_at" => timestamp("10:03:15.000000")
            }
          ],
          "last_packet" => timestamp("10:04:30.000000")
        })

      conn |> authorize(account) |> post_logs([record])

      [log] = Repo.all(FlowLog)
      assert log.rx_bytes == 2048
      assert log.tx_bytes == 512
      assert log.rx_packets == 7
      assert log.tx_packets == 9
      assert log.domain == "db.example.com"

      assert Enum.map(
               log.outers,
               &Map.take(&1, [:src_ip, :src_port, :dst_ip, :dst_port, :path_activated_at])
             ) == [
               %{
                 src_ip: nil,
                 src_port: nil,
                 dst_ip: "203.0.113.7",
                 dst_port: 51_820,
                 path_activated_at: nil
               },
               %{
                 src_ip: "198.51.100.9",
                 src_port: 42_000,
                 dst_ip: "203.0.113.8",
                 dst_port: 443,
                 path_activated_at: datetime("10:03:15.000000")
               }
             ]

      assert log.last_packet == datetime("10:04:30.000000")
    end

    test "a batch of distinct flows under one authorization is persisted", %{
      conn: conn,
      account: account
    } do
      records = for i <- 1..3, do: build_record(%{"inner_src_port" => 1000 + i})

      conn |> authorize(account) |> post_logs(records)

      logs = Repo.all(FlowLog)
      assert length(logs) == 3
      assert Enum.all?(logs, &(&1.account_id == account.id))
    end

    test "initiator and responder for the same device create two rows", %{
      conn: _conn,
      account: account
    } do
      initiator_device_id = Ecto.UUID.generate()

      build_conn()
      |> authorize(account, %{"initiator_device_id" => initiator_device_id, "role" => "initiator"})
      |> post_logs([build_record()])

      build_conn()
      |> authorize(account, %{"initiator_device_id" => initiator_device_id, "role" => "responder"})
      |> post_logs([build_record()])

      logs = Repo.all(FlowLog)
      assert length(logs) == 2
      assert Enum.sort(Enum.map(logs, & &1.role)) == [:initiator, :responder]
    end

    test "two devices reporting the same flow create two rows", %{conn: _conn, account: account} do
      build_conn()
      |> authorize(account, %{
        "initiator_device_id" => Ecto.UUID.generate(),
        "role" => "initiator"
      })
      |> post_logs([build_record()])

      build_conn()
      |> authorize(account, %{
        "initiator_device_id" => Ecto.UUID.generate(),
        "role" => "responder"
      })
      |> post_logs([build_record()])

      assert length(Repo.all(FlowLog)) == 2
    end
  end

  describe "create/2 incremental reporting" do
    test "an open record (no flow_end) is accepted and later completed", %{
      conn: _conn,
      account: account
    } do
      claims = flow_log_token_claims()

      open = build_record(%{"flow_end" => nil, "outers" => nil, "tx_bytes" => 100})

      assert %{"data" => %{"status" => "ok"}} =
               build_conn()
               |> authorize(account, claims)
               |> post_logs([open])
               |> json_response(200)

      [log] = Repo.all(FlowLog)
      assert is_nil(log.flow_end)
      assert log.outers == []
      assert [[true]] = Repo.query!("SELECT outers IS NULL FROM flow_logs").rows
      assert log.tx_bytes == 100
      open_seq = log.seq

      close =
        build_record(%{
          "flow_end" => timestamp("10:05:00.000000"),
          "tx_bytes" => 999,
          "outers" => [
            %{
              "src_ip" => "198.51.100.1",
              "src_port" => 51_820,
              "dst_ip" => "203.0.113.7",
              "dst_port" => 51_820
            },
            %{
              "src_ip" => nil,
              "src_port" => nil,
              "dst_ip" => "203.0.113.8",
              "dst_port" => 443
            }
          ]
        })

      assert %{"data" => %{"status" => "ok"}} =
               build_conn()
               |> authorize(account, claims)
               |> post_logs([close])
               |> json_response(200)

      [log] = Repo.all(FlowLog)
      assert log.flow_end == datetime("10:05:00.000000")
      assert log.tx_bytes == 999
      assert Enum.map(log.outers, & &1.dst_ip) == ["203.0.113.7", "203.0.113.8"]
      assert [[false]] = Repo.query!("SELECT outers IS NULL FROM flow_logs").rows
      assert log.seq > open_seq
      assert log.start_seq == open_seq
    end

    test "a close under another authorization leaves the open row untouched", %{
      conn: _conn,
      account: account
    } do
      claims = flow_log_token_claims()
      open = build_record(%{"flow_end" => nil, "outers" => nil, "tx_bytes" => 100})

      assert build_conn()
             |> authorize(account, claims)
             |> post_logs([open])
             |> json_response(200)

      [%{seq: seq, log_id: log_id}] = Repo.all(FlowLog)
      close = build_record(%{"tx_bytes" => 999})

      for other <- [
            %{"policy_authorization_id" => Ecto.UUID.generate()},
            %{"responder_device_id" => Ecto.UUID.generate()}
          ] do
        assert build_conn()
               |> authorize(account, Map.merge(claims, other))
               |> post_logs([close])
               |> json_response(200)
      end

      assert [log] = Repo.all(FlowLog)
      assert %{seq: ^seq, log_id: ^log_id, flow_end: nil, tx_bytes: 100, outers: []} = log
      assert log.policy_authorization_id == claims["policy_authorization_id"]
      assert log.responder_device_id == claims["responder_device_id"]
    end

    test "replaying a closed record is idempotent", %{conn: _conn, account: account} do
      initiator_device_id = Ecto.UUID.generate()
      resource_id = Ecto.UUID.generate()
      claims = %{"initiator_device_id" => initiator_device_id, "resource_id" => resource_id}
      record = build_record()

      assert build_conn()
             |> authorize(account, claims)
             |> post_logs([record])
             |> json_response(200)

      [%{seq: seq}] = Repo.all(FlowLog)

      assert build_conn()
             |> authorize(account, claims)
             |> post_logs([record])
             |> json_response(200)

      assert [%{seq: ^seq}] = Repo.all(FlowLog)
    end

    test "a late open does not wipe an existing close", %{conn: _conn, account: account} do
      initiator_device_id = Ecto.UUID.generate()
      resource_id = Ecto.UUID.generate()
      claims = %{"initiator_device_id" => initiator_device_id, "resource_id" => resource_id}

      close = build_record(%{"flow_end" => timestamp("10:05:00.000000")})
      build_conn() |> authorize(account, claims) |> post_logs([close])

      open = build_record(%{"flow_end" => nil, "outers" => nil})
      build_conn() |> authorize(account, claims) |> post_logs([open])

      [log] = Repo.all(FlowLog)
      assert log.flow_end == datetime("10:05:00.000000")
    end
  end

  describe "create/2 distinct flows" do
    test "two flows sharing a slot with different 6-tuples both persist", %{
      conn: _conn,
      account: account
    } do
      initiator_device_id = Ecto.UUID.generate()
      resource_id = Ecto.UUID.generate()
      claims = %{"initiator_device_id" => initiator_device_id, "resource_id" => resource_id}

      first = build_record(%{"inner_dst_port" => 443})
      build_conn() |> authorize(account, claims) |> post_logs([first])

      # Same (device, role, flow_start) but a different 6-tuple: a distinct
      # parallel flow, not a conflict.
      second = build_record(%{"inner_dst_port" => 8443})

      assert build_conn()
             |> authorize(account, claims)
             |> post_logs([second])
             |> json_response(200)

      ports = Repo.all(FlowLog) |> Enum.map(& &1.inner_dst_port) |> Enum.sort()
      assert ports == [443, 8443]
    end

    test "within-batch flows sharing a slot with different 6-tuples both persist", %{
      conn: conn,
      account: account
    } do
      records = [
        build_record(%{"inner_dst_port" => 443}),
        build_record(%{"inner_dst_port" => 8443})
      ]

      assert conn |> authorize(account) |> post_logs(records) |> json_response(200)

      ports = Repo.all(FlowLog) |> Enum.map(& &1.inner_dst_port) |> Enum.sort()
      assert ports == [443, 8443]
    end

    # Postgres locks rows in VALUES order, and seq is assigned in that order.
    # Concurrent batches that overlap deadlock unless they all lock in the same
    # order, regardless of batch size.
    test "rows are written in a deterministic order regardless of batch size", %{
      conn: conn,
      account: account
    } do
      ports = Enum.to_list(1000..1039)

      records = Enum.map(Enum.shuffle(ports), &build_record(%{"inner_dst_port" => &1}))

      assert conn |> authorize(account) |> post_logs(records) |> json_response(200)

      written = Repo.all(FlowLog) |> Enum.sort_by(& &1.seq) |> Enum.map(& &1.inner_dst_port)
      assert written == ports
    end
  end

  describe "create/2 validation" do
    test "drops a record with an invalid role", %{conn: conn, account: account} do
      assert_dropped(
        fn ->
          conn |> authorize(account, %{"role" => "sideways"}) |> post_logs([build_record()])
        end,
        1
      )
    end

    test "drops a record with an invalid protocol", %{conn: conn, account: account} do
      assert_dropped(
        fn ->
          conn |> authorize(account) |> post_logs([build_record(%{"protocol" => "sctp"})])
        end,
        1
      )
    end

    test "drops a record with an invalid inner_src_ip", %{conn: conn, account: account} do
      assert_dropped(
        fn ->
          conn
          |> authorize(account)
          |> post_logs([build_record(%{"inner_src_ip" => "not-an-ip"})])
        end,
        1
      )
    end

    test "drops a record with an invalid outer path", %{conn: conn, account: account} do
      record =
        build_record(%{
          "outers" => [
            %{
              "src_ip" => "not-an-ip",
              "src_port" => 70_000,
              "dst_ip" => nil,
              "dst_port" => nil
            }
          ]
        })

      assert_dropped(fn -> conn |> authorize(account) |> post_logs([record]) end, 1)
    end

    test "drops a record with more than 16 outer paths", %{conn: conn, account: account} do
      outers = for port <- 1..17, do: %{"dst_ip" => "203.0.113.7", "dst_port" => port}
      record = build_record(%{"outers" => outers})

      ExUnit.CaptureLog.capture_log(fn ->
        conn = conn |> authorize(account) |> post_logs([record])

        assert %{"data" => %{"dropped" => 1, "validation_errors" => errors}} =
                 json_response(conn, 202)

        assert "should have at most 16 item(s)" in errors["0"]["outers"]
      end)

      assert Repo.all(FlowLog) == []
    end

    test "drops a record with a partially specified outer source endpoint", %{
      conn: conn,
      account: account
    } do
      record =
        build_record(%{
          "outers" => [
            %{
              "src_ip" => "198.51.100.2",
              "dst_ip" => "203.0.113.8",
              "dst_port" => 443
            }
          ]
        })

      assert_dropped(fn -> conn |> authorize(account) |> post_logs([record]) end, 1)
    end

    test "drops a close that omits its outer paths", %{conn: conn, account: account} do
      record = build_record() |> Map.delete("outers")

      assert_dropped(fn -> conn |> authorize(account) |> post_logs([record]) end, 1)
    end

    test "accepts an open with outer paths known so far", %{conn: conn, account: account} do
      record = build_record(%{"flow_end" => nil})

      assert %{"data" => %{"status" => "ok"}} =
               conn |> authorize(account) |> post_logs([record]) |> json_response(200)

      [log] = Repo.all(FlowLog)
      assert Enum.map(log.outers, & &1.dst_ip) == ["203.0.113.7"]
    end

    test "drops out-of-window timestamps while persisting valid records", %{
      conn: conn,
      account: account
    } do
      today = Date.utc_today()

      start_at = fn days ->
        Date.to_iso8601(Date.add(today, days)) <>
          if(days == 14, do: "T23:59:59.999999Z", else: "T00:00:00.000000Z")
      end

      records =
        Enum.map([-122, 15, 61, -121, -120, -30, -2, -1, 0, 14], fn days ->
          build_record(%{"flow_start" => start_at.(days)})
        end)

      assert_dropped(fn -> conn |> authorize(account) |> post_logs(records) end, 3, 7)

      assert Enum.sort(Enum.map(Repo.all(FlowLog), &DateTime.to_date(&1.flow_start)), Date) ==
               Enum.map([-121, -120, -30, -2, -1, 0, 14], &Date.add(today, &1))
    end

    test "accepts a skewed flow_end before flow_start", %{conn: conn, account: account} do
      record =
        build_record(%{
          "flow_start" => timestamp("10:05:00.000000"),
          "flow_end" => timestamp("10:00:00.000000")
        })

      assert %{"data" => %{"status" => "ok"}} =
               conn |> authorize(account) |> post_logs([record]) |> json_response(200)

      [log] = Repo.all(FlowLog)
      assert log.flow_start == datetime("10:05:00.000000")
      assert log.flow_end == datetime("10:00:00.000000")
    end

    test "accepts a skewed flow_start before authorized_at", %{conn: conn, account: account} do
      conn = authorize(conn, account, %{"authorized_at" => timestamp("10:01:00.000000")})
      record = build_record(%{"flow_start" => timestamp("10:00:00.000000")})

      assert %{"data" => %{"status" => "ok"}} =
               post_logs(conn, [record]) |> json_response(200)

      [log] = Repo.all(FlowLog)
      assert log.flow_start == datetime("10:00:00.000000")
      assert log.authorized_at == datetime("10:01:00.000000")
    end

    test "drops and logs an over-large counter", %{conn: conn, account: account} do
      bigint_max = 9_223_372_036_854_775_807
      record = build_record(%{"rx_bytes" => bigint_max + 1})

      logged = assert_dropped(fn -> conn |> authorize(account) |> post_logs([record]) end, 1)

      assert logged =~ "exceeds the bigint maximum"
    end

    test "accepts a nil resource_address for address-less resources", %{
      conn: conn,
      account: account
    } do
      conn = authorize(conn, account, %{"resource_type" => "internet", "resource_address" => nil})

      assert %{"data" => %{"status" => "ok"}} =
               post_logs(conn, [build_record()]) |> json_response(200)

      [log] = Repo.all(FlowLog)
      assert is_nil(log.resource_address)
    end

    test "drops a close that is missing its counters", %{conn: conn, account: account} do
      record =
        build_record(%{
          "flow_end" => timestamp("10:05:00.000000"),
          "rx_bytes" => nil
        })

      assert_dropped(fn -> conn |> authorize(account) |> post_logs([record]) end, 1)
    end

    test "a partial batch inserts the valid records", %{conn: conn, account: account} do
      good = build_record(%{"inner_src_port" => 1111})
      bad = build_record(%{"inner_src_port" => 2222, "protocol" => "sctp"})

      assert_dropped(fn -> conn |> authorize(account) |> post_logs([good, bad]) end, 1, 1)
    end
  end

  describe "create/2 token checks" do
    test "drops a record that starts after the authorization expired", %{
      conn: conn,
      account: account
    } do
      conn =
        authorize(conn, account, %{"authorization_expires_at" => timestamp("09:00:00.000000")})

      records = [
        build_record(%{"inner_src_port" => 1111, "flow_start" => timestamp("09:05:00.000000")}),
        build_record(%{"inner_src_port" => 2222, "flow_start" => timestamp("09:05:00.000001")})
      ]

      assert_dropped(fn -> post_logs(conn, records) end, 1, 1)
      assert [%FlowLog{inner_src_port: 1111}] = Repo.all(FlowLog)
    end

    test "drops a record whose source is not the initiator", %{conn: conn, account: account} do
      records = [
        build_record(%{"inner_src_port" => 1111}),
        build_record(%{"inner_src_port" => 2222, "inner_src_ip" => "fd00:2021:1111::1"}),
        build_record(%{"inner_src_port" => 3333, "inner_src_ip" => "100.64.0.2"})
      ]

      assert_dropped(fn -> conn |> authorize(account) |> post_logs(records) end, 1, 2)
    end

    test "drops a record outside an IP resource", %{conn: conn, account: account} do
      records = [
        build_record(%{"inner_src_port" => 1111}),
        build_record(%{"inner_src_port" => 2222, "inner_dst_ip" => "10.0.0.6"})
      ]

      assert_dropped(fn -> conn |> authorize(account) |> post_logs(records) end, 1, 1)
    end

    test "drops a record outside a CIDR resource", %{conn: conn, account: account} do
      conn =
        authorize(conn, account, %{"resource_type" => "cidr", "resource_address" => "10.0.0.0/24"})

      records = [
        build_record(%{"inner_src_port" => 1111, "inner_dst_ip" => "10.0.0.255"}),
        build_record(%{"inner_src_port" => 2222, "inner_dst_ip" => "10.0.1.1"}),
        build_record(%{"inner_src_port" => 3333, "inner_dst_ip" => "fd00::1"})
      ]

      assert_dropped(fn -> post_logs(conn, records) end, 2, 1)
    end

    test "does not check the destination of a DNS resource", %{conn: conn, account: account} do
      conn =
        authorize(conn, account, %{
          "resource_type" => "dns",
          "resource_address" => "*.example.com"
        })

      assert %{"data" => %{"status" => "ok"}} =
               conn |> post_logs([build_record()]) |> json_response(200)

      assert [%FlowLog{}] = Repo.all(FlowLog)
    end

    test "a token without the new claims skips the source and destination checks", %{
      conn: conn,
      account: account
    } do
      token =
        FlowLogToken.mint(
          account,
          Map.drop(flow_log_token_claims(), ["resource_type", "initiator_ips"]),
          expires_at()
        )

      record = build_record(%{"inner_src_ip" => "100.64.0.9", "inner_dst_ip" => "192.0.2.1"})

      assert %{"data" => %{"status" => "ok"}} =
               conn
               |> put_req_header("authorization", "Bearer " <> token)
               |> post_logs([record])
               |> json_response(200)

      assert [%FlowLog{}] = Repo.all(FlowLog)
    end
  end
end
