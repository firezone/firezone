defmodule PortalAPI.RateLimitTest do
  use PortalAPI.ConnCase, async: true

  import Portal.AccountFixtures
  import Portal.ActorFixtures
  import Portal.ResourceFixtures

  # Use a capacity equal to exactly one request cost and a very slow refill rate
  # so the second request is deterministically denied without any timing sensitivity.
  @rate_limit_capacity PortalAPI.RateLimit.default_cost()
  @rate_limit_refill_rate 1

  setup do
    account =
      account_fixture(
        limits: %{
          monthly_active_users_count: 100,
          api_capacity: @rate_limit_capacity,
          api_refill_rate: @rate_limit_refill_rate
        }
      )

    actor = actor_fixture(type: :api_client, account: account)
    resources = for _ <- 1..3, do: resource_fixture(account: account)

    %{account: account, actor: actor, resources: resources}
  end

  describe "REST API rate limit" do
    test "rejects an unauthenticated malformed JSON request before decoding it", %{conn: conn} do
      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> post("/resources", "{")

      assert %{"status" => 401, "detail" => "Authentication credentials were missing or invalid."} =
               json_response(conn, 401)
    end

    test "allows a request when bucket has tokens", %{conn: conn, actor: actor} do
      resp_conn = call_api(conn, actor)
      assert %{"data" => _data, "metadata" => _metadata} = json_response(resp_conn, 200)
    end

    test "returns 429 with retry-after header once bucket is exhausted", %{
      conn: conn,
      actor: actor
    } do
      # First request exhausts the single-request-capacity bucket
      resp_conn = call_api(conn, actor)
      assert json_response(resp_conn, 200)

      # Second request immediately after finds no tokens available
      resp_conn = call_api(conn, actor)

      assert %{"type" => "about:blank", "status" => 429, "title" => "Too Many Requests"} =
               json_response(resp_conn, 429)

      [retry_after] = get_resp_header(resp_conn, "retry-after")
      assert String.to_integer(retry_after) >= 1
      body = json_response(resp_conn, 429)

      assert body == %{
               "type" => "about:blank",
               "status" => 429,
               "title" => "Too Many Requests",
               "detail" =>
                 "Rate limit exceeded. Retry after the time indicated in the Retry-After header."
             }
    end

    test "rejects a rate-limited malformed JSON request before decoding it", %{
      conn: conn,
      actor: actor,
      resources: [resource | _]
    } do
      assert json_response(delete_resource(conn, actor, resource), 200)

      conn =
        conn
        |> authorize_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> post("/resources", "{")

      assert %{"status" => 429} = json_response(conn, 429)
    end

    test "charges reads and writes to separate buckets", %{
      conn: conn,
      actor: actor,
      resources: [first, second | _]
    } do
      assert json_response(call_api(conn, actor), 200)
      assert json_response(call_api(conn, actor), 429)

      assert json_response(delete_resource(conn, actor, first), 200)
      assert json_response(delete_resource(conn, actor, second), 429)
    end

    test "uses the account read limits for reads only", %{conn: conn} do
      account =
        account_fixture(
          limits: %{
            monthly_active_users_count: 100,
            api_capacity: @rate_limit_capacity,
            api_refill_rate: @rate_limit_refill_rate,
            api_read_capacity: @rate_limit_capacity * 2,
            api_read_refill_rate: @rate_limit_refill_rate
          }
        )

      actor = actor_fixture(type: :api_client, account: account)
      [first, second] = for _ <- 1..2, do: resource_fixture(account: account)

      assert json_response(call_api(conn, actor), 200)
      assert json_response(call_api(conn, actor), 200)
      assert json_response(call_api(conn, actor), 429)

      assert json_response(delete_resource(conn, actor, first), 200)
      assert json_response(delete_resource(conn, actor, second), 429)
    end
  end

  defp call_api(conn, actor) do
    conn
    |> authorize_conn(actor)
    |> put_req_header("content-type", "application/json")
    |> get("/resources")
  end

  defp delete_resource(conn, actor, resource) do
    conn
    |> authorize_conn(actor)
    |> put_req_header("content-type", "application/json")
    |> delete("/resources/#{resource.id}")
  end
end
