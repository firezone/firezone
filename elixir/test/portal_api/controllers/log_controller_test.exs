defmodule PortalAPI.LogControllerTest do
  use PortalAPI.ConnCase, async: true

  import Portal.AccountFixtures
  import Portal.ActorFixtures
  import Portal.APIRequestLogFixtures
  import Portal.ChangeLogFixtures
  import Portal.FlowLogFixtures
  import Portal.SessionLogFixtures
  import Portal.SubjectFixtures

  alias PortalAPI.LogController

  setup do
    account = account_fixture()
    actor = api_client_fixture(account: account)

    %{account: account, actor: actor}
  end

  describe "index/2 auth" do
    test "returns 401 when not authenticated", %{conn: conn} do
      conn = get(conn, ~p"/logs?type=change")
      assert json_response(conn, 401)
    end
  end

  describe "index/2 type validation" do
    test "returns 400 when type is missing", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs")

      assert %{"detail" => detail} = json_response(conn, 400)
      assert detail =~ "`type` is required"
    end

    test "returns 400 for an unknown type", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?type=bogus")

      assert %{"detail" => detail} = json_response(conn, 400)
      assert detail =~ "`type` must be one of"
    end
  end

  describe "index/2 type=change" do
    test "lists change logs most recent first", %{conn: conn, account: account, actor: actor} do
      logs = for _ <- 1..3, do: change_log_fixture(account: account)

      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?type=change")

      assert %{"data" => data} = json_response(conn, 200)
      assert length(data) == 3
      assert Enum.all?(data, &(&1["type"] == "change"))

      expected = logs |> Enum.map(& &1.log_id) |> Enum.sort(:desc)
      assert Enum.map(data, & &1["log_id"]) == expected
    end

    test "renders change log fields", %{conn: conn, account: account, actor: actor} do
      change_log =
        change_log_fixture(
          account: account,
          object: "actors",
          operation: :update,
          before: %{"name" => "Jane Doe"},
          after: %{"name" => "Jane Smith"},
          subject: %{"actor_id" => Ecto.UUID.generate(), "attested_device_serial" => "SERIAL"}
        )

      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?type=change")

      assert %{"data" => [data]} = json_response(conn, 200)
      assert data["log_id"] == change_log.log_id
      assert data["object"] == "actors"
      assert data["operation"] == "update"
      assert data["before"] == %{"name" => "Jane Doe"}
      assert data["after"] == %{"name" => "Jane Smith"}
      assert data["subject"] == change_log.subject
    end

    test "does not return another account's change logs", %{conn: conn, actor: actor} do
      change_log_fixture()

      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?type=change")

      assert %{"data" => []} = json_response(conn, 200)
    end

    test "filters by actor_id and actor_email on the subject", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      actor_id = Ecto.UUID.generate()

      matching =
        change_log_fixture(
          account: account,
          subject: %{"actor_id" => actor_id, "actor_email" => "admin@example.com"}
        )

      change_log_fixture(
        account: account,
        subject: %{"actor_id" => Ecto.UUID.generate(), "actor_email" => "other@example.com"}
      )

      conn1 =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?type=change&actor_id=#{String.upcase(actor_id)}")

      assert %{"data" => [%{"log_id" => log_id}]} = json_response(conn1, 200)
      assert log_id == matching.log_id

      conn2 =
        build_conn()
        |> authorize_conn(actor)
        |> get(~p"/logs?type=change&actor_email=admin@example.com")

      assert %{"data" => [%{"log_id" => log_id}]} = json_response(conn2, 200)
      assert log_id == matching.log_id
    end

    test "bounds the window with begin and end", %{conn: conn, account: account, actor: actor} do
      now = DateTime.utc_now()
      old = change_log_fixture(account: account, timestamp: DateTime.add(now, -2, :day))
      change_log_fixture(account: account, timestamp: DateTime.add(now, -1, :day))

      params = %{
        type: "change",
        begin: DateTime.to_iso8601(DateTime.add(now, -3, :day)),
        end: DateTime.to_iso8601(DateTime.add(now, -36, :hour))
      }

      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?#{params}")

      assert %{"data" => [%{"log_id" => log_id}]} = json_response(conn, 200)
      assert log_id == old.log_id
    end

    test "paginates with limit and page_cursor", %{conn: conn, account: account, actor: actor} do
      for _ <- 1..3, do: change_log_fixture(account: account)

      conn1 =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?type=change&limit=2")

      assert %{"data" => page1, "metadata" => %{"next_page" => cursor}} =
               json_response(conn1, 200)

      assert length(page1) == 2
      assert cursor

      conn2 =
        build_conn()
        |> authorize_conn(actor)
        |> get(~p"/logs?type=change&limit=2&page_cursor=#{cursor}")

      assert %{"data" => page2} = json_response(conn2, 200)
      assert length(page2) == 1

      assert MapSet.disjoint?(
               MapSet.new(page1, & &1["log_id"]),
               MapSet.new(page2, & &1["log_id"])
             )
    end

    test "returns 400 for an invalid page_cursor", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?type=change&page_cursor=bogus")

      assert json_response(conn, 400)
    end
  end

  describe "index/2 type=session" do
    test "lists session logs most recent first", %{conn: conn, account: account, actor: actor} do
      now = DateTime.utc_now()
      oldest = session_log_fixture(account: account, timestamp: DateTime.add(now, -3, :day))
      middle = session_log_fixture(account: account, timestamp: DateTime.add(now, -2, :day))
      newest = session_log_fixture(account: account, timestamp: DateTime.add(now, -1, :day))

      params = %{
        type: "session",
        begin: DateTime.to_iso8601(DateTime.add(now, -4, :day)),
        end: DateTime.to_iso8601(now)
      }

      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?#{params}")

      assert %{"data" => data} = json_response(conn, 200)

      assert Enum.map(data, & &1["log_id"]) ==
               [newest.log_id, middle.log_id, oldest.log_id]

      assert Enum.all?(data, &(&1["type"] == "session"))
    end

    test "renders session log fields", %{conn: conn, account: account, actor: actor} do
      session_log =
        session_log_fixture(
          account: account,
          context: :portal,
          actor_email: "admin@example.com"
        )

      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?type=session")

      assert %{"data" => [data]} = json_response(conn, 200)
      assert data["log_id"] == session_log.log_id
      assert data["context"] == "portal"

      assert data["subject"] == session_log.subject
      assert data["subject"]["actor_email"] == "admin@example.com"
      assert data["subject"]["device_id"] == session_log.subject["device_id"]
      assert data["subject"]["token_id"] == session_log.subject["token_id"]
      assert data["subject"]["user_agent"] == "testclient/1.0"
      assert data["subject"]["ip"] == "189.172.73.1"
      assert data["subject"]["ip_region"] == "US"
      assert data["subject"]["ip_city"] == "San Francisco"
      assert data["subject"]["ip_lat"] == 37.7749
      assert data["subject"]["ip_lon"] == -122.4194
    end

    test "filters by actor_id", %{conn: conn, account: account, actor: actor} do
      actor_id = Ecto.UUID.generate()
      matching = session_log_fixture(account: account, context: :portal, actor_id: actor_id)
      session_log_fixture(account: account)

      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?type=session&actor_id=#{actor_id}")

      assert %{"data" => [%{"log_id" => log_id}]} = json_response(conn, 200)
      assert log_id == matching.log_id
    end

    test "filters by actor_email recorded on the session", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      matching =
        session_log_fixture(
          account: account,
          context: :portal,
          actor_email: "target@example.com"
        )

      session_log_fixture(account: account, actor_email: "other@example.com")

      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?type=session&actor_email=target@example.com")

      assert %{"data" => [%{"log_id" => log_id}]} = json_response(conn, 200)
      assert log_id == matching.log_id
    end

    test "does not return another account's session logs", %{conn: conn, actor: actor} do
      session_log_fixture()

      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?type=session")

      assert %{"data" => []} = json_response(conn, 200)
    end
  end

  describe "index/2 type=flow" do
    test "lists flow logs most recently started first", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      older =
        flow_log_fixture(
          account: account,
          flow_start: ~U[2026-06-01 00:00:00.000000Z],
          flow_end: ~U[2026-06-01 00:01:00.000000Z]
        )

      newer =
        flow_log_fixture(
          account: account,
          flow_start: ~U[2026-06-02 00:00:00.000000Z],
          flow_end: ~U[2026-06-02 00:01:00.000000Z]
        )

      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?type=flow&begin=2026-05-31T00:00:00Z&end=2026-06-04T00:00:00Z")

      assert %{"data" => data} = json_response(conn, 200)
      assert Enum.map(data, & &1["log_id"]) == [newer.log_id, older.log_id]
      assert Enum.all?(data, &(&1["type"] == "flow"))
    end

    test "a flow whose reported end precedes its start is still listed", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      # Both timestamps come from the gateway's own clock, so skew can put the
      # end before the start. That used to make tstzrange raise and fail the
      # whole listing, not just drop the row.
      skewed =
        flow_log_fixture(
          account: account,
          flow_start: ~U[2026-06-02 00:01:00.000000Z],
          flow_end: ~U[2026-06-02 00:00:00.000000Z]
        )

      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?type=flow&begin=2026-06-01T00:00:00Z&end=2026-06-03T00:00:00Z")

      assert %{"data" => data} = json_response(conn, 200)
      assert Enum.map(data, & &1["log_id"]) == [skewed.log_id]

      # and the reported timestamps are returned as they were recorded
      assert [entry] = data
      assert entry["flow_start"] == "2026-06-02T00:01:00.000000Z"
      assert entry["flow_end"] == "2026-06-02T00:00:00.000000Z"
    end

    test "the window is when the flow started, not when it was ingested", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      # Started inside the window but ingested long after it.
      late_report =
        flow_log_fixture(
          account: account,
          flow_start: ~U[2026-06-03 11:00:00.000000Z],
          flow_end: ~U[2026-06-03 13:00:00.000000Z],
          inserted_at: ~U[2026-06-08 00:00:00.000000Z]
        )

      # Still running, and started inside the window.
      open_inside =
        flow_log_fixture(
          account: account,
          flow_start: ~U[2026-06-03 12:00:00.000000Z],
          flow_end: nil
        )

      # Running through the whole window, but started before it. The window
      # applies to flow_start only, so this is deliberately not returned.
      flow_log_fixture(
        account: account,
        flow_start: ~U[2026-06-01 00:00:00.000000Z],
        flow_end: ~U[2026-06-05 00:00:00.000000Z]
      )

      # Started after the window ended.
      flow_log_fixture(
        account: account,
        flow_start: ~U[2026-06-04 00:00:00.000000Z],
        flow_end: ~U[2026-06-04 01:00:00.000000Z]
      )

      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?type=flow&begin=2026-06-03T10:00:00Z&end=2026-06-03T14:00:00Z")

      assert %{"data" => data} = json_response(conn, 200)
      assert Enum.map(data, & &1["log_id"]) == [open_inside.log_id, late_report.log_id]
    end

    test "renders flow log fields", %{conn: conn, account: account, actor: actor} do
      flow_log =
        flow_log_fixture(
          account: account,
          initiator_client_version: "1.5.1",
          initiator_device_os_name: "macOS",
          initiator_device_os_version: "15.5",
          initiator_device_serial: "C02ABC123",
          initiator_device_uuid: "0C4A8D24-FA9F-4E56-9B57-40D0D46A245E",
          initiator_device_identifier_for_vendor: "C242BC21-AB4A-4F6D-B755-F50E2B5B51B7",
          initiator_device_firebase_installation_id: "firebase-installation-id",
          outers: [
            %{
              src_ip: "203.0.113.10",
              src_port: 51_820,
              dst_ip: "198.51.100.5",
              dst_port: 51_820,
              path_activated_at: ~U[2026-06-03 00:00:00.000000Z]
            }
          ]
        )

      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?type=flow")

      assert %{"data" => [data]} = json_response(conn, 200)

      expected_keys =
        Portal.FlowLog.__schema__(:fields)
        |> Enum.reject(&(&1 in [:account_id, :seq, :start_seq]))
        |> Enum.map(fn
          :inserted_at -> "timestamp"
          :domain -> "inner_domain"
          field -> Atom.to_string(field)
        end)
        |> MapSet.new()
        |> MapSet.put("type")

      assert MapSet.new(Map.keys(data)) == expected_keys
      assert data["log_id"] == flow_log.log_id
      assert data["initiator_device_id"] == flow_log.initiator_device_id
      assert data["responder_device_id"] == flow_log.responder_device_id
      assert data["role"] == "responder"
      assert data["policy_authorization_id"] == flow_log.policy_authorization_id
      assert data["policy_id"] == flow_log.policy_id
      assert data["protocol"] == "tcp"
      assert data["authorized_at"] == DateTime.to_iso8601(flow_log.authorized_at)

      assert data["authorization_expires_at"] ==
               DateTime.to_iso8601(flow_log.authorization_expires_at)

      assert data["initiator_actor_id"] == flow_log.initiator_actor_id
      assert data["initiator_actor_email"] == "user@example.com"
      assert data["initiator_client_version"] == "1.5.1"
      assert data["initiator_device_os_name"] == "macOS"
      assert data["initiator_device_os_version"] == "15.5"
      assert data["initiator_device_serial"] == "C02ABC123"
      assert data["initiator_device_uuid"] == "0C4A8D24-FA9F-4E56-9B57-40D0D46A245E"

      assert data["initiator_device_identifier_for_vendor"] ==
               "C242BC21-AB4A-4F6D-B755-F50E2B5B51B7"

      assert data["initiator_device_firebase_installation_id"] ==
               "firebase-installation-id"

      assert data["resource_id"] == flow_log.resource_id
      assert data["resource_name"] == "GitLab"
      assert data["resource_address"] == "gitlab.company.com"
      assert data["inner_src_ip"] == "100.64.0.1"
      assert data["inner_dst_ip"] == "10.0.0.5"
      assert data["inner_src_port"] == 54_321
      assert data["inner_dst_port"] == 443

      assert data["outers"] == [
               %{
                 "src_ip" => "203.0.113.10",
                 "src_port" => 51_820,
                 "dst_ip" => "198.51.100.5",
                 "dst_port" => 51_820,
                 "path_activated_at" => "2026-06-03T00:00:00.000000Z"
               }
             ]

      assert data["rx_packets"] == 100
      assert data["tx_packets"] == 80
      assert data["rx_bytes"] == 102_400
      assert data["tx_bytes"] == 20_480
      refute Map.has_key?(data, "account_id")
      refute Map.has_key?(data, "seq")
      refute Map.has_key?(data, "start_seq")
    end

    test "renders and documents incomplete flow fields as null", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      flow_log_fixture(
        account: account,
        flow_end: nil,
        last_packet: nil,
        rx_packets: nil,
        tx_packets: nil,
        rx_bytes: nil,
        tx_bytes: nil,
        resource_address: nil
      )

      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?type=flow")

      assert %{"data" => [data]} = json_response(conn, 200)

      for field <-
            ~w[flow_end last_packet outers rx_packets tx_packets rx_bytes tx_bytes resource_address] do
        assert Map.fetch!(data, field) == nil
      end

      schema = PortalAPI.Schemas.Log.Flow.schema()

      for field <-
            ~w[flow_end last_packet outers rx_packets tx_packets rx_bytes tx_bytes resource_address]a do
        assert schema.properties[field].nullable
        assert field in schema.required
      end
    end

    test "filters by actor_id", %{conn: conn, account: account, actor: actor} do
      actor_id = Ecto.UUID.generate()
      matching = flow_log_fixture(account: account, initiator_actor_id: actor_id)
      flow_log_fixture(account: account)

      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?type=flow&actor_id=#{actor_id}")

      assert %{"data" => [%{"log_id" => log_id}]} = json_response(conn, 200)
      assert log_id == matching.log_id
    end

    test "filters by actor_email via the email recorded on the flow", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      matching = flow_log_fixture(account: account, initiator_actor_email: "target@example.com")
      flow_log_fixture(account: account)

      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?type=flow&actor_email=target@example.com")

      assert %{"data" => [%{"log_id" => log_id}]} = json_response(conn, 200)
      assert log_id == matching.log_id
    end
  end

  describe "index/2 type=api_request" do
    test "lists api request logs including the listing request itself", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      log1 = api_request_log_fixture(account: account)
      log2 = api_request_log_fixture(account: account)

      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?type=api_request")

      assert %{"data" => data} = json_response(conn, 200)

      # The RequestLog plug records this request before the controller runs,
      # so the listing includes its own entry.
      assert length(data) == 3
      assert Enum.all?(data, &(&1["type"] == "api_request"))

      log_ids = MapSet.new(data, & &1["log_id"])
      assert MapSet.member?(log_ids, log1.log_id)
      assert MapSet.member?(log_ids, log2.log_id)
    end

    test "filters by actor_id", %{conn: conn, account: account, actor: actor} do
      actor_id = Ecto.UUID.generate()
      matching = api_request_log_fixture(account: account, actor_id: actor_id)
      api_request_log_fixture(account: account)

      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?type=api_request&actor_id=#{actor_id}")

      assert %{"data" => [%{"log_id" => log_id}]} = json_response(conn, 200)
      assert log_id == matching.log_id
    end

    test "returns 400 when actor_email is combined with type=api_request", %{
      conn: conn,
      actor: actor
    } do
      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?type=api_request&actor_email=admin@example.com")

      assert %{"detail" => detail} = json_response(conn, 400)
      assert detail =~ "`actor_email` is not supported for `type=api_request`"
    end

    test "renders api request log fields", %{conn: conn, account: account, actor: actor} do
      log =
        api_request_log_fixture(
          account: account,
          method: "POST",
          path: "/policies",
          content_length: 42,
          request_id: "GBKkV1jUWuW2sJoAACkB"
        )

      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?type=api_request&actor_id=#{log.actor_id}")

      assert %{"data" => [data]} = json_response(conn, 200)
      assert data["log_id"] == log.log_id
      assert data["actor_id"] == log.actor_id
      assert data["api_token_id"] == log.api_token_id
      assert data["method"] == "POST"
      assert data["path"] == "/policies"
      assert data["content_length"] == 42
      assert data["request_id"] == "GBKkV1jUWuW2sJoAACkB"
      assert data["user_agent"] == "testclient/1.0"
      assert data["ip"] == "189.172.73.1"
      assert data["timestamp"]
    end
  end

  describe "index/2 window validation" do
    test "returns 400 when begin is not a timestamp", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?type=change&begin=bogus")

      assert %{"detail" => detail} = json_response(conn, 400)
      assert detail =~ "`begin` must be an RFC 3339 timestamp"
    end

    test "returns 400 when begin is after end", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?type=change&begin=2026-05-01T00:00:00Z&end=2026-04-01T00:00:00Z")

      assert %{"detail" => detail} = json_response(conn, 400)
      assert detail =~ "`begin` must be less than or equal to `end`"
    end

    test "returns 400 when actor_id is not a UUID", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?type=change&actor_id=bogus")

      assert %{"detail" => detail} = json_response(conn, 400)
      assert detail =~ "`actor_id` must be a UUID"
    end

    test "rejects 16-byte actor IDs for every log type", %{conn: conn, actor: actor} do
      conn = authorize_conn(conn, actor)

      for type <- ["change", "session", "flow", "api_request"] do
        response = get(conn, "/logs", type: type, actor_id: "warehouse worker")

        assert %{"detail" => "`actor_id` must be a UUID"} = json_response(response, 400)
      end
    end

    test "treats empty filter params as absent", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?type=change&begin=&end=&actor_id=&actor_email=")

      assert %{"data" => []} = json_response(conn, 200)
    end

    test "returns 400 when begin is not a string", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?type=change&begin[]=bogus")

      assert %{"detail" => detail} = json_response(conn, 400)
      assert detail =~ "`begin` must be a string"
    end

    test "returns 400 when actor_id is not a string", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?type=change&actor_id[]=bogus")

      assert %{"detail" => detail} = json_response(conn, 400)
      assert detail =~ "`actor_id` must be a string"
    end

    test "returns 400 when actor_email is not a string", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs?type=change&actor_email[]=bogus")

      assert %{"detail" => detail} = json_response(conn, 400)
      assert detail =~ "`actor_email` must be a string"
    end
  end

  describe "show/2" do
    test "returns 401 when not authenticated", %{conn: conn} do
      conn = get(conn, ~p"/logs/c00060db0c2c8eb400000000")
      assert json_response(conn, 401)
    end

    test "fetches a change log by its c-prefixed log_id", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      change_log = change_log_fixture(account: account)
      assert String.starts_with?(change_log.log_id, "c")

      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs/#{change_log.log_id}")

      assert %{"data" => data} = json_response(conn, 200)
      assert data["type"] == "change"
      assert data["log_id"] == change_log.log_id
    end

    test "fetches a session log by its 5-prefixed log_id", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      session_log = session_log_fixture(account: account)
      assert String.starts_with?(session_log.log_id, "5")

      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs/#{session_log.log_id}")

      assert %{"data" => data} = json_response(conn, 200)
      assert data["type"] == "session"
      assert data["log_id"] == session_log.log_id
      assert data["context"] == "client"
    end

    test "fetches a flow log by its f-prefixed log_id", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      flow_log = flow_log_fixture(account: account)
      assert String.starts_with?(flow_log.log_id, "f")

      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs/#{flow_log.log_id}")

      assert %{"data" => data} = json_response(conn, 200)
      assert data["type"] == "flow"
      assert data["log_id"] == flow_log.log_id
    end

    test "fetches an api request log by its a-prefixed log_id", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      log = api_request_log_fixture(account: account)
      assert String.starts_with?(log.log_id, "a")

      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs/#{log.log_id}")

      assert %{"data" => data} = json_response(conn, 200)
      assert data["type"] == "api_request"
      assert data["log_id"] == log.log_id
    end

    test "normalizes uppercase log_ids", %{conn: conn, account: account, actor: actor} do
      change_log = change_log_fixture(account: account)

      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs/#{String.upcase(change_log.log_id)}")

      assert %{"data" => %{"log_id" => log_id}} = json_response(conn, 200)
      assert log_id == change_log.log_id
    end

    test "returns 404 for a log_id with an unknown log type nibble", %{
      conn: conn,
      actor: actor
    } do
      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs/100000000000000000000000")

      assert json_response(conn, 404)
    end

    test "returns 404 for a valid log_id that does not exist", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs/c00000000000000000000000")

      assert json_response(conn, 404)
    end

    test "returns 404 for another account's log", %{conn: conn, actor: actor} do
      other = session_log_fixture()

      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs/#{other.log_id}")

      assert json_response(conn, 404)
    end

    test "returns 400 for a malformed log_id", %{conn: conn, actor: actor} do
      # ValidateUUIDParams rejects malformed identifiers before the controller.
      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs/not-hex")

      assert %{"detail" => detail} = json_response(conn, 400)
      assert detail =~ "not valid identifiers"
    end

    test "returns 400 for a UUID-shaped log_id", %{conn: conn, actor: actor} do
      # A UUID passes ValidateUUIDParams but is not a valid log_id.
      conn =
        conn
        |> authorize_conn(actor)
        |> get(~p"/logs/#{Ecto.UUID.generate()}")

      assert %{"detail" => detail} = json_response(conn, 400)
      assert detail =~ "`log_id` must be a 24-char hex string"
    end
  end

  describe "Database.fetch_log/3" do
    test "passes through unauthorized from the data layer", %{account: account} do
      subject = subject_fixture(account: account, actor: [type: :account_user])

      assert {:error, :unauthorized} =
               LogController.Database.fetch_log(:change, "c00000000000000000000000", subject)
    end
  end
end
