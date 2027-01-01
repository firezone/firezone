defmodule PortalAPI.MCPControllerTest do
  use PortalAPI.ConnCase, async: true

  import Portal.AccountFixtures
  import Portal.ActorFixtures
  import Portal.ResourceFixtures
  import Portal.SiteFixtures

  alias PortalAPI.MCP

  import Portal.AuthProviderFixtures

  setup do
    account = account_fixture()
    actor = actor_fixture(type: :account_admin_user, account: account)

    %{account: account, actor: actor}
  end

  test "log tools preserve attestation in subjects", %{conn: conn, actor: actor, account: account} do
    log =
      Portal.SessionLogFixtures.session_log_fixture(
        account: account,
        subject: %{"attested_device_serial" => "SERIAL", "attested_at" => "2026-09-01T00:00:00Z"}
      )

    response =
      conn
      |> authorize_mcp_conn(actor, ["logs:read"])
      |> legacy_rpc("tools/call", %{"name" => "list_logs", "arguments" => %{"type" => "session"}})
      |> json_response(200)

    assert %{"result" => %{"isError" => false, "structuredContent" => %{"data" => [data]}}} =
             response

    assert data["subject"] == log.subject
  end

  describe "Streamable HTTP compatibility" do
    test "initializes, lists tools, and calls a tool without modern metadata", %{
      conn: conn,
      actor: actor
    } do
      conn = authorize_mcp_conn(conn, actor, ["actors:read"])

      for version <- ["2025-03-26", "2025-06-18", "2025-11-25"] do
        initialized =
          legacy_rpc(conn, "initialize", %{
            "protocolVersion" => version,
            "capabilities" => %{},
            "clientInfo" => %{"name" => "test-client", "version" => "1.0"}
          })

        assert %{
                 "result" => %{
                   "protocolVersion" => ^version,
                   "capabilities" => %{"tools" => %{}},
                   "serverInfo" => %{"name" => "firezone"}
                 }
               } = json_response(initialized, 200)

        assert get_resp_header(initialized, "mcp-session-id") == []

        notification =
          conn
          |> put_req_header("content-type", "application/json")
          |> put_req_header("mcp-protocol-version", version)
          |> post(
            "/mcp",
            Jason.encode!(%{"jsonrpc" => "2.0", "method" => "notifications/initialized"})
          )

        assert response(notification, 202) == ""

        versioned = put_req_header(conn, "mcp-protocol-version", version)

        assert %{"result" => %{"tools" => [_ | _]}} =
                 versioned |> legacy_rpc("tools/list") |> json_response(200)

        assert %{"result" => %{"isError" => false}} =
                 versioned
                 |> legacy_rpc("tools/call", %{"name" => "list_actors", "arguments" => %{}})
                 |> json_response(200)

        assert %{"result" => %{}} = versioned |> legacy_rpc("ping") |> json_response(200)
      end
    end

    test "negotiates a supported revision for an unknown client revision", %{
      conn: conn,
      actor: actor
    } do
      response =
        conn
        |> authorize_mcp_conn(actor)
        |> legacy_rpc("initialize", %{
          "protocolVersion" => "unknown",
          "capabilities" => %{},
          "clientInfo" => %{"name" => "test-client", "version" => "1.0"}
        })
        |> json_response(200)

      assert response["result"]["protocolVersion"] == MCP.legacy_protocol_version()
    end

    test "rejects malformed params and initialization fields", %{conn: conn, actor: actor} do
      for params <- [nil, [], %{}, %{"_meta" => nil}, %{"protocolVersion" => 123}] do
        response =
          conn
          |> authorize_mcp_conn(actor)
          |> legacy_rpc("initialize", params)
          |> json_response(400)

        assert response["error"]["code"] == MCP.invalid_params()
      end
    end

    test "allows omitted version and params for older clients", %{conn: conn, actor: actor} do
      assert %{"result" => %{"tools" => _}} =
               conn |> authorize_mcp_conn(actor) |> legacy_rpc("tools/list") |> json_response(200)
    end
  end

  defp legacy_rpc(conn, method, params \\ :omitted) do
    body = %{"jsonrpc" => "2.0", "id" => 1, "method" => method}
    body = if params == :omitted, do: body, else: Map.put(body, "params", params)

    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header("accept", "application/json, text/event-stream")
    |> post("/mcp", Jason.encode!(body))
  end

  describe "transport" do
    test "rejects an unauthenticated request with a discovery challenge", %{conn: conn} do
      conn = rpc(conn, "server/discover")

      assert %{"status" => 401} = json_response(conn, 401)

      assert [challenge] = get_resp_header(conn, "www-authenticate")
      assert challenge =~ ~s(resource_metadata=")
      assert challenge =~ "/.well-known/oauth-protected-resource/mcp"

      # No scope is advertised, so a client with none configured asks for none
      # and the person picks on the consent screen.
      refute challenge =~ "scope="
    end

    test "rejects unauthenticated malformed JSON before parsing it", %{conn: conn} do
      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> post("/mcp", "{")

      assert %{"status" => 401} = json_response(conn, 401)
    end

    test "audits an authenticated malformed JSON body", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      conn =
        conn
        |> authorize_mcp_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> post("/mcp", "{")

      assert %{"jsonrpc" => "2.0", "id" => nil, "error" => %{"code" => code}} =
               json_response(conn, 400)

      assert code == MCP.parse_error()
      assert [content_type] = get_resp_header(conn, "content-type")
      assert content_type =~ "application/json"

      assert [log] =
               Portal.APIRequestLog
               |> Portal.Repo.all()
               |> Enum.filter(&(&1.account_id == account.id))

      assert {log.method, log.path} == {"POST", "/mcp"}
    end

    test "rejects an API token, which is not a credential for this endpoint", %{
      conn: conn,
      account: account
    } do
      api_actor = actor_fixture(type: :api_client, account: account)
      conn = conn |> authorize_conn(api_actor) |> rpc("server/discover")

      assert json_response(conn, 401)
    end

    test "rejects a token minted for another audience", %{conn: conn, actor: actor} do
      {_token, encoded, _refresh} =
        Portal.OAuthFixtures.oauth_token_fixture(
          account: actor.account,
          actor: actor,
          resource: "https://mcp.evil.example.com/mcp"
        )

      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> encoded)
        |> rpc("server/discover")

      assert json_response(conn, 401)
    end

    test "rejects an expired token", %{conn: conn, actor: actor} do
      {_token, encoded, _refresh} =
        Portal.OAuthFixtures.oauth_token_fixture(
          account: actor.account,
          actor: actor,
          expires_at: DateTime.add(DateTime.utc_now(), -60, :second)
        )

      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> encoded)
        |> rpc("server/discover")

      assert json_response(conn, 401)
    end

    test "rejects a token once its admin is demoted", %{conn: conn, actor: actor} do
      {_token, encoded, _refresh} =
        Portal.OAuthFixtures.oauth_token_fixture(account: actor.account, actor: actor)

      actor |> Ecto.Changeset.change(type: :account_user) |> Portal.Repo.update!()

      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> encoded)
        |> rpc("server/discover")

      assert json_response(conn, 401)
    end

    test "rejects a token while its auth provider is disabled", %{conn: conn, actor: actor} do
      {token, encoded, _refresh} =
        Portal.OAuthFixtures.oauth_token_fixture(account: actor.account, actor: actor)

      Portal.EmailOTP.AuthProvider
      |> Portal.Repo.get_by!(account_id: actor.account_id, id: token.auth_provider_id)
      |> Ecto.Changeset.change(is_disabled: true)
      |> Portal.Repo.update!()

      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> encoded)
        |> rpc("server/discover")

      assert json_response(conn, 401)
    end

    test "rejects a token with no auth provider", %{conn: conn, actor: actor} do
      {token, encoded, _refresh} =
        Portal.OAuthFixtures.oauth_token_fixture(account: actor.account, actor: actor)

      token |> Ecto.Changeset.change(auth_provider_id: nil) |> Portal.Repo.update!()

      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> encoded)
        |> rpc("server/discover")

      assert json_response(conn, 401)
    end

    test "answers GET with 405", %{conn: conn, actor: actor} do
      conn = conn |> authorize_mcp_conn(actor) |> get("/mcp")

      assert %{"error" => %{"code" => code}} = json_response(conn, 405)
      assert code == MCP.invalid_request()
    end

    test "answers DELETE with 405", %{conn: conn, actor: actor} do
      conn = conn |> authorize_mcp_conn(actor) |> delete("/mcp")

      assert json_response(conn, 405)
    end

    test "rejects a cross-origin request", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_mcp_conn(actor)
        |> put_req_header("origin", "https://evil.example.com")
        |> rpc("server/discover")

      assert %{"error" => %{"message" => message}} = json_response(conn, 403)
      assert message =~ "not allowed"
    end

    test "allows a same-origin request", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_mcp_conn(actor)
        |> put_req_header("origin", "http://www.example.com")
        |> rpc("server/discover")

      assert json_response(conn, 200)
    end

    test "rejects an Origin with a different scheme or port", %{conn: conn, actor: actor} do
      for origin <- ["https://www.example.com", "http://www.example.com:444"] do
        conn =
          conn
          |> authorize_mcp_conn(actor)
          |> put_req_header("origin", origin)
          |> rpc("server/discover")

        assert json_response(conn, 403)
      end
    end

    test "rejects duplicate Origin headers", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_mcp_conn(actor)
        |> put_req_header("origin", "http://www.example.com")
        |> prepend_req_header("origin", "http://www.example.com")
        |> rpc("server/discover")

      assert %{"error" => %{"code" => code}} = json_response(conn, 400)
      assert code == MCP.header_mismatch()
    end

    test "returns 202 with no body for a notification", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_mcp_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> post(
          "/mcp",
          Jason.encode!(%{"jsonrpc" => "2.0", "method" => "notifications/anything"})
        )

      assert response(conn, 202) == ""
    end

    test "rejects an invalid JSON-RPC id instead of treating it as a notification", %{
      conn: conn,
      actor: actor
    } do
      for id <- [nil, false, 1.5, %{}, []] do
        body = %{"jsonrpc" => "2.0", "method" => "server/discover", "id" => id}

        conn =
          conn
          |> authorize_mcp_conn(actor)
          |> put_req_header("content-type", "application/json")
          |> post("/mcp", Jason.encode!(body))

        assert %{"error" => %{"code" => code}} = json_response(conn, 400)
        assert code == MCP.invalid_request()
      end
    end

    test "audits notifications and rejected protocol requests", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      conn
      |> authorize_mcp_conn(actor)
      |> put_req_header("content-type", "application/json")
      |> post("/mcp", Jason.encode!(%{"jsonrpc" => "2.0", "method" => "notifications/test"}))

      conn
      |> authorize_mcp_conn(actor)
      |> put_req_header("content-type", "application/json")
      |> post("/mcp", Jason.encode!(%{"invalid" => true}))

      logs =
        Portal.APIRequestLog
        |> Portal.Repo.all()
        |> Enum.filter(&(&1.account_id == account.id))

      assert length(logs) == 2
      assert Enum.all?(logs, &(&1.method == "POST" and &1.path == "/mcp"))
    end

    test "charges rejected requests to the account rate limit", %{conn: conn} do
      account =
        account_fixture(
          limits: %{
            monthly_active_users_count: 100,
            api_capacity: PortalAPI.RateLimit.default_cost(),
            api_refill_rate: 1
          }
        )

      actor = actor_fixture(type: :account_admin_user, account: account)

      assert conn |> authorize_mcp_conn(actor) |> rpc("resources/list") |> json_response(404)

      limited = conn |> authorize_mcp_conn(actor) |> rpc("resources/list")
      assert json_response(limited, 429)
      assert [retry_after] = get_resp_header(limited, "retry-after")
      assert {seconds, ""} = Integer.parse(retry_after)
      assert seconds > 0
      body = json_response(limited, 429)
      assert body["retry_after_seconds"] == seconds
      assert body["detail"] == "Rate limit exceeded. Retry after #{seconds} seconds."
    end

    test "rejects a body that is not JSON-RPC", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_mcp_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> post("/mcp", Jason.encode!(%{"hello" => "world"}))

      assert %{"error" => %{"code" => code}} = json_response(conn, 400)
      assert code == MCP.invalid_request()
    end

    test "returns 404 and -32601 for an unknown method", %{conn: conn, actor: actor} do
      conn = conn |> authorize_mcp_conn(actor) |> rpc("resources/list")

      assert %{"error" => %{"code" => code, "message" => message}} = json_response(conn, 404)
      assert code == MCP.method_not_found()
      assert message =~ "resources/list"
    end
  end

  describe "header validation" do
    test "rejects duplicate MCP routing headers", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_mcp_conn(actor)
        |> headers("server/discover")
        |> prepend_req_header("mcp-method", "server/discover")
        |> post("/mcp", Jason.encode!(request("server/discover")))

      assert %{"error" => %{"code" => code, "message" => message}} = json_response(conn, 400)
      assert code == MCP.header_mismatch()
      assert message =~ "exactly once"
    end

    test "rejects duplicate protocol version headers", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_mcp_conn(actor)
        |> headers("server/discover")
        |> prepend_req_header("mcp-protocol-version", MCP.protocol_version())
        |> post("/mcp", Jason.encode!(request("server/discover")))

      assert %{"error" => %{"code" => code}} = json_response(conn, 400)
      assert code == MCP.header_mismatch()
    end

    test "rejects Mcp-Name on a method that does not call a tool", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_mcp_conn(actor)
        |> headers("server/discover")
        |> put_req_header("mcp-name", "delete_actor")
        |> post("/mcp", Jason.encode!(request("server/discover")))

      assert %{"error" => %{"code" => code}} = json_response(conn, 400)
      assert code == MCP.header_mismatch()
    end

    test "rejects a missing MCP-Protocol-Version header", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_mcp_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> put_req_header("mcp-method", "server/discover")
        |> post("/mcp", Jason.encode!(request("server/discover")))

      assert %{"error" => %{"code" => code}} = json_response(conn, 400)
      assert code == MCP.header_mismatch()
    end

    test "rejects a header that disagrees with the body", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_mcp_conn(actor)
        |> headers("server/discover")
        |> put_req_header("mcp-method", "tools/list")
        |> post("/mcp", Jason.encode!(request("server/discover")))

      assert %{"error" => %{"code" => code, "message" => message}} = json_response(conn, 400)
      assert code == MCP.header_mismatch()
      assert message =~ "Mcp-Method"
    end

    test "rejects an unsupported protocol version", %{conn: conn, actor: actor} do
      body =
        request("server/discover")
        |> put_in(["params", "_meta", MCP.protocol_version_key()], "2024-11-05")

      conn =
        conn
        |> authorize_mcp_conn(actor)
        |> headers("server/discover")
        |> put_req_header("mcp-protocol-version", "2024-11-05")
        |> post("/mcp", Jason.encode!(body))

      assert %{"error" => %{"code" => code, "data" => data}} = json_response(conn, 400)
      assert code == MCP.unsupported_protocol_version()
      assert data == %{"supported" => MCP.supported_versions()}
    end

    test "rejects a request missing clientCapabilities", %{conn: conn, actor: actor} do
      body =
        request("server/discover")
        |> pop_in(["params", "_meta", MCP.client_capabilities_key()])
        |> elem(1)

      conn =
        conn
        |> authorize_mcp_conn(actor)
        |> headers("server/discover")
        |> post("/mcp", Jason.encode!(body))

      assert %{"error" => %{"code" => code}} = json_response(conn, 400)
      assert code == MCP.invalid_params()
    end

    test "decodes a base64 encoded Mcp-Name header", %{conn: conn, actor: actor} do
      encoded = "=?base64?" <> Base.encode64("list_resources") <> "?="

      conn =
        conn
        |> authorize_mcp_conn(actor)
        |> headers("tools/call")
        |> put_req_header("mcp-name", encoded)
        |> post("/mcp", Jason.encode!(request("tools/call", %{"name" => "list_resources"})))

      assert %{"result" => %{"isError" => false}} = json_response(conn, 200)
    end

    test "rejects an Mcp-Name that disagrees with the body", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_mcp_conn(actor)
        |> headers("tools/call")
        |> put_req_header("mcp-name", "get_account")
        |> post("/mcp", Jason.encode!(request("tools/call", %{"name" => "list_resources"})))

      assert %{"error" => %{"code" => code}} = json_response(conn, 400)
      assert code == MCP.header_mismatch()
    end
  end

  describe "server/discover" do
    test "reports versions, capabilities, and caching hints", %{conn: conn, actor: actor} do
      conn = conn |> authorize_mcp_conn(actor) |> rpc("server/discover")

      assert %{"result" => result} = json_response(conn, 200)

      assert result["resultType"] == "complete"
      assert result["supportedVersions"] == MCP.supported_versions()
      assert result["capabilities"] == %{"tools" => %{}}
      assert result["cacheScope"] == "public"
      assert result["ttlMs"] > 0
      assert result["instructions"] =~ "Firezone"
      assert result["instructions"] =~ "metadata.next_page"
      assert result["instructions"] =~ "page_cursor"
      assert result["instructions"] =~ "`fields`"
      assert result["instructions"] =~ "list_posture_fields"
      assert %{"name" => "firezone"} = result["_meta"][MCP.server_info_key()]
    end
  end

  describe "tools/list" do
    test "lists only read tools when writes are disabled", %{conn: conn, actor: actor} do
      conn = conn |> authorize_mcp_conn(actor) |> rpc("tools/list")

      assert %{"result" => %{"tools" => tools}} = json_response(conn, 200)

      names = Enum.map(tools, & &1["name"])
      assert "list_resources" in names
      refute "create_resource" in names
      refute "delete_actor" in names

      assert Enum.all?(tools, & &1["annotations"]["readOnlyHint"])
    end

    test "lists a write tool only for the entities the scope covers", %{
      conn: conn,
      actor: actor
    } do
      conn =
        conn
        |> authorize_mcp_conn(actor, ~w[resources:write])
        |> rpc("tools/list")

      assert %{"result" => %{"tools" => tools}} = json_response(conn, 200)

      names = Enum.map(tools, & &1["name"])
      assert "create_resource" in names
      assert "list_resources" in names, "write implies read"
      refute "delete_actor" in names, "actors were never granted"
      refute "list_policies" in names, "policies were never granted"
    end

    test "returns tools in a stable order with cache hints", %{conn: conn, actor: actor} do
      conn = conn |> authorize_mcp_conn(actor) |> rpc("tools/list")

      assert %{"result" => result} = json_response(conn, 200)

      names = Enum.map(result["tools"], & &1["name"])
      assert names == Enum.sort(names)
      assert result["cacheScope"] == "private"
      assert result["ttlMs"] > 0
      refute Map.has_key?(result, "nextCursor")
    end

    test "every tool carries a name, description, and object input schema", %{
      conn: conn,
      actor: actor
    } do
      conn = conn |> authorize_mcp_conn(actor) |> rpc("tools/list")

      assert %{"result" => %{"tools" => tools}} = json_response(conn, 200)

      for tool <- tools do
        assert is_binary(tool["name"])
        assert String.match?(tool["name"], ~r/^[a-z0-9_]+$/)
        assert is_binary(tool["description"]) and tool["description"] != ""
        assert %{"type" => "object", "properties" => _} = tool["inputSchema"]
      end
    end

    test "rejects a cursor it never issued", %{conn: conn, actor: actor} do
      conn = conn |> authorize_mcp_conn(actor) |> rpc("tools/list", %{"cursor" => "made-up"})

      assert %{"error" => %{"code" => code}} = json_response(conn, 400)
      assert code == MCP.invalid_params()
    end
  end

  describe "tools/call" do
    test "runs a read tool and returns structured content", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      site = site_fixture(account: account)
      resource = resource_fixture(account: account, site: site)

      conn =
        conn
        |> authorize_mcp_conn(actor)
        |> call_tool("list_resources", %{})

      assert %{"result" => result} = json_response(conn, 200)
      assert result["isError"] == false
      assert %{"data" => [%{"id" => id}]} = result["structuredContent"]
      assert id == resource.id

      assert [%{"type" => "text", "text" => text}] = result["content"]
      assert Jason.decode!(text) == result["structuredContent"]
    end

    test "passes path parameters through to the REST route", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      site = site_fixture(account: account)
      resource = resource_fixture(account: account, site: site)

      conn =
        conn
        |> authorize_mcp_conn(actor)
        |> call_tool("get_resource", %{"id" => resource.id})

      assert %{"result" => %{"structuredContent" => %{"data" => data}}} = json_response(conn, 200)
      assert data["id"] == resource.id
    end

    test "passes query parameters through as filters", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      site = site_fixture(account: account)
      resource = resource_fixture(account: account, site: site, name: "findable")
      _other = resource_fixture(account: account, site: site, name: "hidden")

      conn =
        conn
        |> authorize_mcp_conn(actor)
        |> call_tool("list_resources", %{"name" => "findable"})

      assert %{"result" => %{"structuredContent" => %{"data" => [found]}}} =
               json_response(conn, 200)

      assert found["id"] == resource.id
    end

    test "returns only the requested fields", %{conn: conn, account: account, actor: actor} do
      site = site_fixture(account: account)
      resource = resource_fixture(account: account, site: site, name: "trimmed")

      conn =
        conn
        |> authorize_mcp_conn(actor)
        |> call_tool("list_resources", %{"fields" => ["name"]})

      assert %{"result" => result} = json_response(conn, 200)
      assert result["isError"] == false
      assert %{"data" => [data], "metadata" => %{"count" => 1}} = result["structuredContent"]
      assert data == %{"id" => resource.id, "name" => "trimmed"}

      assert [%{"type" => "text", "text" => text}] = result["content"]
      assert Jason.decode!(text) == result["structuredContent"]
    end

    test "returns only the requested fields of a single record", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      site = site_fixture(account: account)
      resource = resource_fixture(account: account, site: site, name: "trimmed")

      conn =
        conn
        |> authorize_mcp_conn(actor)
        |> call_tool("get_resource", %{"id" => resource.id, "fields" => ["name", "type"]})

      assert %{"result" => %{"structuredContent" => %{"data" => data}}} = json_response(conn, 200)
      assert Map.keys(data) |> Enum.sort() == ["id", "name", "type"]
    end

    test "returns a tool error for an unknown field", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_mcp_conn(actor)
        |> call_tool("list_resources", %{"fields" => ["name", "secret"]})

      assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
               json_response(conn, 200)

      assert text =~ ~s|unknown field(s): "secret"|
      assert text =~ "Accepted fields are:"
    end

    test "returns a tool error for fields that are not a list", %{conn: conn, actor: actor} do
      for fields <- ["name", []] do
        response =
          conn
          |> authorize_mcp_conn(actor)
          |> call_tool("list_resources", %{"fields" => fields})
          |> json_response(200)

        assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} = response
        assert text =~ "non-empty list"
      end
    end

    test "create_site_gateway returns a token only with the gateway_tokens:write scope", %{
      conn: conn,
      actor: actor,
      account: account
    } do
      site = site_fixture(account: account)

      response =
        conn
        |> authorize_mcp_conn(actor, ["gateways:write"])
        |> call_tool("create_site_gateway", %{"site_id" => site.id})
        |> json_response(200)

      assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} = response
      assert text =~ "gateway_tokens:write"

      response =
        conn
        |> recycle()
        |> authorize_mcp_conn(actor, ["gateways:write"])
        |> call_tool("create_site_gateway", %{"site_id" => site.id, "issue_token" => false})
        |> json_response(200)

      assert %{"result" => %{"isError" => false, "structuredContent" => %{"data" => data}}} =
               response

      refute Map.has_key?(data, "token")
    end

    test "treats fields as unknown on a tool that does not offer it", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_mcp_conn(actor)
        |> call_tool("list_logs", %{"type" => "session", "fields" => ["subject"]})

      assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
               json_response(conn, 200)

      assert text =~ "unknown argument(s): fields"
    end

    test "lists posture fields for one provider", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_mcp_conn(actor)
        |> call_tool("list_posture_fields", %{"provider" => "santa", "fields" => ["type"]})

      assert %{"result" => %{"structuredContent" => %{"data" => [_ | _] = data}}} =
               json_response(conn, 200)

      assert Enum.all?(data, &(Map.keys(&1) == ["type"]))
    end

    test "creates a record through a write tool", %{conn: conn, account: account, actor: actor} do
      site = site_fixture(account: account)

      conn =
        conn
        |> authorize_mcp_conn(
          actor,
          ~w[policies:read policies:write resources:read resources:write]
        )
        |> call_tool("create_resource", %{
          "resource" => %{
            "name" => "From MCP",
            "type" => "dns",
            "address" => "example.com",
            "site_id" => site.id
          }
        })

      assert %{"result" => result} = json_response(conn, 200)
      assert result["isError"] == false
      assert result["structuredContent"]["data"]["name"] == "From MCP"
    end

    test "challenges for the write scope when the token lacks it", %{conn: conn, actor: actor} do
      conn = conn |> authorize_mcp_conn(actor) |> call_tool("delete_actor", %{"id" => actor.id})

      assert json_response(conn, 403)
      assert [challenge] = get_resp_header(conn, "www-authenticate")
      assert challenge =~ ~s(error="insufficient_scope")
      assert challenge =~ ~s(scope="actors:write")
      assert challenge =~ "oauth-protected-resource"
    end

    test "charges read tools to the account read rate limit", %{conn: conn} do
      account =
        account_fixture(
          limits: %{
            monthly_active_users_count: 100,
            api_capacity: PortalAPI.RateLimit.default_cost(),
            api_refill_rate: 1,
            api_read_capacity: PortalAPI.RateLimit.default_cost() * 2,
            api_read_refill_rate: 1
          }
        )

      actor = actor_fixture(type: :account_admin_user, account: account)

      for _ <- 1..2 do
        conn = conn |> authorize_mcp_conn(actor) |> call_tool("list_resources", %{})
        assert %{"result" => %{"isError" => false}} = json_response(conn, 200)
      end

      limited = conn |> authorize_mcp_conn(actor) |> call_tool("list_resources", %{})
      assert json_response(limited, 429)
    end

    test "charges write tools to the account write rate limit", %{conn: conn} do
      account =
        account_fixture(
          limits: %{
            monthly_active_users_count: 100,
            api_capacity: PortalAPI.RateLimit.default_cost(),
            api_refill_rate: 1,
            api_read_capacity: PortalAPI.RateLimit.default_cost() * 10,
            api_read_refill_rate: 1
          }
        )

      actor = actor_fixture(type: :account_admin_user, account: account)
      [first, second] = for _ <- 1..2, do: resource_fixture(account: account)
      scopes = ~w[resources:read resources:write]

      deleted =
        conn
        |> authorize_mcp_conn(actor, scopes)
        |> call_tool("delete_resource", %{"id" => first.id})

      assert %{"result" => %{"isError" => false}} = json_response(deleted, 200)

      limited =
        conn
        |> authorize_mcp_conn(actor, scopes)
        |> call_tool("delete_resource", %{"id" => second.id})

      assert [retry_after] = get_resp_header(limited, "retry-after")
      assert {seconds, ""} = Integer.parse(retry_after)
      assert seconds > 0
      assert json_response(limited, 429)["retry_after_seconds"] == seconds
      assert Portal.Repo.get_by(Portal.Resource, id: second.id, account_id: account.id)

      conn = conn |> authorize_mcp_conn(actor, scopes) |> call_tool("list_resources", %{})
      assert %{"result" => %{"isError" => false}} = json_response(conn, 200)
    end

    test "returns a protocol error for an unknown tool", %{conn: conn, actor: actor} do
      conn = conn |> authorize_mcp_conn(actor) |> call_tool("drop_database", %{})

      assert %{"error" => %{"code" => code, "message" => message}} = json_response(conn, 400)
      assert code == MCP.invalid_params()
      assert message =~ "Unknown tool"
    end

    test "returns a tool error for an unknown argument", %{conn: conn, actor: actor} do
      conn = conn |> authorize_mcp_conn(actor) |> call_tool("list_resources", %{"nope" => "1"})

      assert %{"result" => result} = json_response(conn, 200)
      assert result["isError"] == true
      assert [%{"text" => text}] = result["content"]
      assert text =~ "unknown argument"
    end

    test "returns a tool error when arguments is not an object", %{conn: conn, actor: actor} do
      conn = conn |> authorize_mcp_conn(actor) |> call_tool("list_resources", [])

      assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
               json_response(conn, 200)

      assert text =~ "must be a JSON object"
    end

    test "returns a tool error for a path parameter that is not a scalar", %{
      conn: conn,
      actor: actor
    } do
      conn =
        conn
        |> authorize_mcp_conn(actor)
        |> call_tool("get_resource", %{"id" => %{"$ne" => nil}})

      assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
               json_response(conn, 200)

      assert text =~ "must be a string, number, or boolean: id"
    end

    test "returns a tool error for a null path parameter", %{conn: conn, actor: actor} do
      conn = conn |> authorize_mcp_conn(actor) |> call_tool("get_resource", %{"id" => nil})

      assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
               json_response(conn, 200)

      assert text =~ "must be a string, number, or boolean: id"
    end

    test "returns a tool error for a missing path parameter", %{conn: conn, actor: actor} do
      conn = conn |> authorize_mcp_conn(actor) |> call_tool("get_resource", %{})

      assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
               json_response(conn, 200)

      assert text =~ "missing required argument"
    end

    test "surfaces an API error as a tool error, not a protocol error", %{
      conn: conn,
      actor: actor
    } do
      conn =
        conn
        |> authorize_mcp_conn(actor)
        |> call_tool("get_resource", %{"id" => Ecto.UUID.generate()})

      assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
               json_response(conn, 200)

      assert text =~ "could not be found"
    end

    test "scopes results to the caller's account", %{conn: conn, actor: actor} do
      other_account = account_fixture()
      other_site = site_fixture(account: other_account)
      other_resource = resource_fixture(account: other_account, site: other_site)

      conn =
        conn
        |> authorize_mcp_conn(actor)
        |> call_tool("get_resource", %{"id" => other_resource.id})

      assert %{"result" => %{"isError" => true}} = json_response(conn, 200)
    end

    test "writes one request log with separate REST execution metadata", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      conn |> authorize_mcp_conn(actor) |> call_tool("list_resources", %{})

      logs = Portal.Repo.all(Portal.APIRequestLog)

      assert [log] = Enum.filter(logs, &(&1.account_id == account.id))
      assert log.method == "POST"
      assert log.path == "/mcp"

      assert log.mcp == %{
               "tool_name" => "list_resources",
               "method" => "GET",
               "path" => "/resources",
               "outcome" => "succeeded",
               "rest_status" => 200,
               "http_status" => 200
             }
    end
  end

  describe "posture provider tools" do
    import Portal.DevicePostureFixtures
    import Portal.IruFixtures
    import Portal.SentinelOneFixtures

    setup do
      account = device_posture_account_fixture()
      actor = actor_fixture(type: :account_admin_user, account: account)
      %{account: account, actor: actor}
    end

    test "lists the providers of the requested type", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      provider = iru_posture_provider_fixture(account: account)
      _other_type = sentinelone_posture_provider_fixture(account: account)

      conn =
        conn
        |> authorize_mcp_conn(actor)
        |> call_tool("list_posture_providers", %{"type" => "iru", "fields" => ["name"]})

      assert %{"result" => %{"isError" => false, "structuredContent" => %{"data" => [data]}}} =
               json_response(conn, 200)

      assert data == %{"id" => provider.id, "name" => provider.posture_provider.name}
    end

    test "updates a provider through the type's own REST operation", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      provider = iru_posture_provider_fixture(account: account)

      conn =
        conn
        |> authorize_mcp_conn(actor, ~w[posture_providers:read posture_providers:write])
        |> call_tool("update_posture_provider", %{
          "type" => "iru",
          "id" => provider.id,
          "posture_provider" => %{"name" => "Renamed"}
        })

      assert %{"result" => %{"isError" => false, "structuredContent" => %{"data" => data}}} =
               json_response(conn, 200)

      assert data["name"] == "Renamed"
      assert Portal.Repo.get_by!(Portal.PostureProvider, id: provider.id).name == "Renamed"
    end

    test "requires the posture providers write scope to update", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      provider = iru_posture_provider_fixture(account: account)

      conn =
        conn
        |> authorize_mcp_conn(actor)
        |> call_tool("update_posture_provider", %{
          "type" => "iru",
          "id" => provider.id,
          "posture_provider" => %{"name" => "Renamed"}
        })

      assert %{"error" => %{"message" => message}} = json_response(conn, 403)
      assert message =~ "posture_providers:write"
    end

    test "maps id to the SentinelOne agent UUID", %{conn: conn, account: account, actor: actor} do
      device = sentinelone_device_fixture(account: account)

      conn =
        conn
        |> authorize_mcp_conn(actor)
        |> call_tool("get_posture_device", %{"type" => "sentinelone", "id" => device.uuid})

      assert %{"result" => %{"isError" => false, "structuredContent" => %{"data" => data}}} =
               json_response(conn, 200)

      assert data["uuid"] == device.uuid
    end

    test "returns a tool error for a missing or unknown type", %{conn: conn, actor: actor} do
      for {arguments, expected} <- [
            {%{}, "missing required argument(s): type"},
            {%{"type" => "kolide"},
             "`type` must be one of: defender, intune, iru, santa, sentinelone, sophos"}
          ] do
        response =
          conn
          |> authorize_mcp_conn(actor)
          |> call_tool("list_posture_providers", arguments)
          |> json_response(200)

        assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} = response
        assert text == expected
      end
    end

    test "rejects a type's own argument names", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_mcp_conn(actor, ~w[posture_providers:read posture_providers:write])
        |> call_tool("update_posture_provider", %{
          "type" => "iru",
          "id" => Ecto.UUID.generate(),
          "iru_posture_provider" => %{"name" => "Renamed"}
        })

      assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
               json_response(conn, 200)

      assert text =~ "unknown argument(s): iru_posture_provider"
      assert text =~ "posture_provider"
    end
  end

  describe "policy postures" do
    import Portal.DevicePostureFixtures
    import Portal.GroupFixtures
    import Portal.PolicyFixtures

    @postures %{
      "and" => [
        %{"field" => "intune.enrolled", "op" => "is", "value" => true},
        %{
          "or" => [
            %{
              "field" => "intune.compliance_state",
              "op" => "is",
              "value" => "compliant",
              "rows" => "all"
            },
            %{
              "not" => %{
                "field" => "firezone.hostname",
                "op" => "starts_with",
                "value" => "test-"
              }
            }
          ]
        }
      ]
    }

    setup %{conn: conn} do
      account = device_posture_account_fixture()
      actor = actor_fixture(type: :account_admin_user, account: account)
      conn = authorize_mcp_conn(conn, actor, ~w[policies:read policies:write])
      %{conn: conn, account: account, actor: actor}
    end

    test "creates, reads, replaces, preserves, and clears recursive postures", %{
      conn: conn,
      account: account
    } do
      attrs = %{
        "group_id" => group_fixture(account: account).id,
        "resource_id" => resource_fixture(account: account).id,
        "postures" => @postures
      }

      assert %{
               "result" => %{
                 "isError" => false,
                 "structuredContent" => %{"data" => %{"id" => id, "postures" => @postures}}
               }
             } =
               conn |> call_tool("create_policy", %{"policy" => attrs}) |> json_response(200)

      for name <- ~w[get_policy list_policies] do
        args = if name == "get_policy", do: %{"id" => id}, else: %{}
        result = conn |> call_tool(name, args) |> json_response(200)
        assert result["result"]["isError"] == false
        data = result["result"]["structuredContent"]["data"]
        policy = if is_list(data), do: hd(data), else: data
        assert policy["postures"] == @postures
      end

      # Full supported nesting must survive MCP dispatch, not just shallow leaves.
      replacement =
        Enum.reduce(1..10, %{"field" => "firezone.hostname", "op" => "exists"}, fn _, node ->
          %{"not" => node}
        end)

      for attrs <- [%{"postures" => replacement}, %{"description" => "Keep postures"}] do
        assert %{
                 "result" => %{
                   "isError" => false,
                   "structuredContent" => %{"data" => %{"postures" => ^replacement}}
                 }
               } =
                 conn
                 |> call_tool("update_policy", %{"id" => id, "policy" => attrs})
                 |> json_response(200)
      end

      assert %{
               "result" => %{
                 "isError" => false,
                 "structuredContent" => %{"data" => %{"postures" => nil}}
               }
             } =
               conn
               |> call_tool("update_policy", %{"id" => id, "policy" => %{"postures" => nil}})
               |> json_response(200)

      assert Portal.Repo.get_by!(Portal.Policy, id: id, account_id: account.id).postures == nil
    end

    test "rejects invalid postures without updating the policy", %{conn: conn, account: account} do
      policy = policy_fixture(account: account, postures: @postures)
      invalid = %{"field" => "intune.enrolled", "op" => "is", "value" => "not a boolean"}

      result =
        conn
        |> call_tool("update_policy", %{"id" => policy.id, "policy" => %{"postures" => invalid}})
        |> json_response(200)

      assert result["result"]["isError"] == true
      assert [%{"text" => message}] = result["result"]["content"]
      assert message =~ "postures"
      saved = Portal.Repo.get_by!(Portal.Policy, id: policy.id, account_id: account.id)
      assert Portal.Policies.Postures.to_map(saved.postures) == @postures
    end

    test "rechecks entitlement after downgrade and permits preserving or clearing postures", %{
      conn: conn,
      account: account
    } do
      policy = policy_fixture(account: account, postures: @postures)
      disable_device_posture(account)

      attrs = %{
        "group_id" => group_fixture(account: account).id,
        "resource_id" => resource_fixture(account: account).id,
        "postures" => @postures
      }

      for {name, args} <- [
            {"create_policy", %{"policy" => attrs}},
            {"update_policy", %{"id" => policy.id, "policy" => %{"postures" => @postures}}}
          ] do
        result = conn |> call_tool(name, args) |> json_response(200)
        assert result["result"]["isError"] == true
        assert [%{"text" => message}] = result["result"]["content"]
        assert message =~ "Device posture is not enabled for this account"
      end

      for attrs <- [%{"description" => "Keep postures"}, %{"postures" => nil}] do
        result =
          conn
          |> call_tool("update_policy", %{"id" => policy.id, "policy" => attrs})
          |> json_response(200)

        assert result["result"]["isError"] == false
      end
    end

    test "requires policies write scope", %{conn: conn, account: account, actor: actor} do
      policy = policy_fixture(account: account)

      result =
        conn
        |> authorize_mcp_conn(actor, ["policies:read"])
        |> call_tool("update_policy", %{"id" => policy.id, "policy" => %{"postures" => @postures}})
        |> json_response(403)

      assert result["error"]["message"] =~ "policies:write"

      assert Portal.Repo.get_by!(Portal.Policy, id: policy.id, account_id: account.id).postures ==
               nil
    end
  end

  defp request(method, params \\ %{}) do
    %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => method,
      "params" =>
        Map.put(params, "_meta", %{
          MCP.protocol_version_key() => MCP.protocol_version(),
          MCP.client_capabilities_key() => %{}
        })
    }
  end

  test "auth provider tools return verified tenant and domain arrays", %{
    conn: conn,
    account: account,
    actor: actor
  } do
    tenant_ids = ["12345678-1234-1234-1234-123456789012", "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"]
    domains = ["primary.example", "secondary.example"]

    entra =
      entra_provider_fixture(
        account: account,
        tenant_ids: tenant_ids,
        sign_in_tenant_id: hd(tenant_ids)
      )

    google = google_provider_fixture(account: account, workspace_domains: domains)

    for {tool, provider, field, expected} <- [
          {"get_entra_auth_provider", entra, "tenant_ids", tenant_ids},
          {"get_google_auth_provider", google, "workspace_domains", domains}
        ] do
      result =
        conn
        |> authorize_mcp_conn(actor)
        |> call_tool(tool, %{"id" => provider.id})
        |> json_response(200)

      assert %{"result" => %{"isError" => false, "structuredContent" => %{"data" => data}}} =
               result

      assert data[field] == expected

      if field == "tenant_ids" do
        refute Map.has_key?(data, "issuer")
        assert data["sign_in_tenant_id"] == hd(tenant_ids)
      end
    end
  end

  test "Google MCP tools distinguish multiple providers in one account", %{
    conn: conn,
    account: account,
    actor: actor
  } do
    personal = google_provider_fixture(account: account, is_legacy_unrestricted: true)
    first = google_provider_fixture(account: account, workspace_domains: ["first.example"])
    second = google_provider_fixture(account: account, workspace_domains: ["second.example"])

    for {provider, domains} <- [
          {personal, []},
          {first, ["first.example"]},
          {second, ["second.example"]}
        ] do
      result =
        conn
        |> authorize_mcp_conn(actor)
        |> call_tool("get_google_auth_provider", %{"id" => provider.id})
        |> json_response(200)

      assert %{"result" => %{"isError" => false, "structuredContent" => %{"data" => data}}} =
               result

      assert data["id"] == provider.id
      assert data["workspace_domains"] == domains
      refute Map.has_key?(data, "is_legacy_unrestricted")
    end
  end

  defp headers(conn, method) do
    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header("mcp-protocol-version", MCP.protocol_version())
    |> put_req_header("mcp-method", method)
  end

  defp rpc(conn, method, params \\ %{}) do
    conn
    |> headers(method)
    |> post("/mcp", Jason.encode!(request(method, params)))
  end

  defp call_tool(conn, name, arguments) do
    conn
    |> headers("tools/call")
    |> put_req_header("mcp-name", name)
    |> post(
      "/mcp",
      Jason.encode!(request("tools/call", %{"name" => name, "arguments" => arguments}))
    )
  end

  defp prepend_req_header(conn, name, value) do
    %{conn | req_headers: [{String.downcase(name), value} | conn.req_headers]}
  end
end
