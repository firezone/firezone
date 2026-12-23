defmodule PortalAPI.GroupControllerTest do
  use PortalAPI.ConnCase, async: true
  alias Portal.Group
  alias Portal.GroupSyncState
  alias Portal.Policy
  alias Portal.Repo

  import Portal.AccountFixtures
  import Portal.ActorFixtures
  import Portal.GroupFixtures
  import Portal.PolicyFixtures

  setup do
    account = account_fixture()
    actor = api_client_fixture(account: account)

    %{
      account: account,
      actor: actor
    }
  end

  describe "index/2" do
    test "returns error when not authorized", %{conn: conn} do
      conn = get(conn, "/groups")

      assert %{"type" => "about:blank", "status" => 401, "title" => "Unauthorized"} =
               json_response(conn, 401)
    end

    test "lists all groups", %{conn: conn, account: account, actor: actor} do
      groups = for _ <- 1..3, do: group_fixture(account: account)

      conn =
        conn
        |> authorize_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> get("/groups")

      assert %{
               "data" => data,
               "metadata" => %{
                 "count" => count,
                 "limit" => limit,
                 "next_page" => next_page,
                 "prev_page" => prev_page
               }
             } = json_response(conn, 200)

      assert count == 3
      assert limit == 50
      assert is_nil(next_page)
      assert is_nil(prev_page)

      data_ids = Enum.map(data, & &1["id"])
      group_ids = Enum.map(groups, & &1.id)

      assert equal_ids?(data_ids, group_ids)
    end

    test "lists the built-in Everyone group", %{conn: conn, account: account, actor: actor} do
      everyone = managed_group_fixture(account: account, name: "Everyone")
      group = group_fixture(account: account)

      conn =
        conn
        |> authorize_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> get("/groups")

      assert %{"data" => data} = json_response(conn, 200)

      assert data |> Enum.map(&{&1["id"], &1["type"]}) |> Enum.sort() ==
               Enum.sort([{everyone.id, "managed"}, {group.id, "static"}])
    end

    test "lists groups with limit", %{conn: conn, account: account, actor: actor} do
      groups = for _ <- 1..3, do: group_fixture(account: account)

      conn =
        conn
        |> authorize_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> get("/groups", limit: "2")

      assert %{
               "data" => data,
               "metadata" => %{
                 "count" => count,
                 "limit" => limit,
                 "next_page" => next_page,
                 "prev_page" => prev_page
               }
             } = json_response(conn, 200)

      assert limit == 2
      assert count == 3
      refute is_nil(next_page)
      assert is_nil(prev_page)

      data_ids = Enum.map(data, & &1["id"]) |> MapSet.new()
      group_ids = Enum.map(groups, & &1.id) |> MapSet.new()

      assert MapSet.subset?(data_ids, group_ids)
    end

    test "filters by exact name match", %{conn: conn, account: account, actor: actor} do
      group = group_fixture(account: account, name: "Engineering")
      _other = group_fixture(account: account, name: "Sales")

      conn =
        conn
        |> authorize_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> get("/groups", name: "Engineering")

      assert %{"data" => [data]} = json_response(conn, 200)
      assert data["id"] == group.id
    end

    test "filters by directory_id, disambiguating a native Group from a synced Group with the same name",
         %{conn: conn, account: account, actor: actor} do
      native = group_fixture(account: account, name: "Engineering")
      synced = synced_group_fixture(account: account, name: "Engineering")

      native_conn =
        conn
        |> authorize_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> get("/groups", name: "Engineering", directory_id: "")

      assert %{"data" => [data]} = json_response(native_conn, 200)
      assert data["id"] == native.id

      synced_conn =
        conn
        |> authorize_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> get("/groups", name: "Engineering", directory_id: synced.directory_id)

      assert %{"data" => [data]} = json_response(synced_conn, 200)
      assert data["id"] == synced.id
    end

    test "filters by entity_type", %{conn: conn, account: account, actor: actor} do
      group = group_fixture(account: account, entity_type: :group)
      _org_unit = group_fixture(account: account, entity_type: :org_unit)

      conn =
        conn
        |> authorize_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> get("/groups", entity_type: "group")

      assert %{"data" => [data]} = json_response(conn, 200)
      assert data["id"] == group.id
    end

    test "rejects an invalid entity_type filter value", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> get("/groups", entity_type: "bogus")

      assert %{"status" => 400} = json_response(conn, 400)
    end

    test "rejects a malformed directory_id filter value", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> get("/groups", directory_id: "not-a-uuid")

      assert %{"status" => 400} = json_response(conn, 400)
    end

    test "returns unauthorized when actor cannot read groups", %{conn: conn, account: account} do
      service_account = actor_fixture(type: :service_account, account: account)

      conn =
        conn
        |> authorize_conn(service_account)
        |> put_req_header("content-type", "application/json")
        |> get("/groups")

      assert %{"type" => "about:blank", "status" => 401, "title" => "Unauthorized"} =
               json_response(conn, 401)
    end
  end

  describe "show/2" do
    test "returns error when not authorized", %{conn: conn, account: account} do
      group = group_fixture(account: account)
      conn = get(conn, "/groups/#{group.id}")

      assert %{"type" => "about:blank", "status" => 401, "title" => "Unauthorized"} =
               json_response(conn, 401)
    end

    test "returns a single actor group", %{conn: conn, account: account, actor: actor} do
      group = group_fixture(account: account)

      conn =
        conn
        |> authorize_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> get("/groups/#{group.id}")

      assert json_response(conn, 200) == %{
               "data" => %{
                 "id" => group.id,
                 "name" => group.name,
                 "email" => nil,
                 "entity_type" => "group",
                 "directory_id" => nil,
                 "idp_id" => nil,
                 "synced_at" => nil,
                 "type" => "static",
                 "inserted_at" => DateTime.to_iso8601(group.inserted_at),
                 "updated_at" => DateTime.to_iso8601(group.updated_at)
               }
             }
    end

    test "returns a synced group with directory_id and idp_id", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      group = synced_group_fixture(account: account)

      sync_state = Repo.get_by(GroupSyncState, group_id: group.id)

      conn =
        conn
        |> authorize_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> get("/groups/#{group.id}")

      assert json_response(conn, 200) == %{
               "data" => %{
                 "id" => group.id,
                 "name" => group.name,
                 "email" => nil,
                 "entity_type" => "group",
                 "directory_id" => group.directory_id,
                 "idp_id" => group.idp_id,
                 "synced_at" => DateTime.to_iso8601(sync_state.synced_at),
                 "type" => "static",
                 "inserted_at" => DateTime.to_iso8601(group.inserted_at),
                 "updated_at" => DateTime.to_iso8601(group.updated_at)
               }
             }
    end

    test "returns the built-in Everyone group", %{conn: conn, account: account, actor: actor} do
      group = managed_group_fixture(account: account, name: "Everyone")

      conn =
        conn
        |> authorize_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> get("/groups/#{group.id}")

      assert %{
               "data" => %{
                 "id" => id,
                 "name" => "Everyone",
                 "type" => "managed"
               }
             } = json_response(conn, 200)

      assert id == group.id
    end

    test "returns not found when group does not exist", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> get("/groups/#{Ecto.UUID.generate()}")

      assert %{"type" => "about:blank", "status" => 404, "title" => "Not Found"} =
               json_response(conn, 404)
    end

    test "returns unauthorized when actor cannot read the group", %{
      conn: conn,
      account: account
    } do
      service_account = actor_fixture(type: :service_account, account: account)
      group = group_fixture(account: account)

      conn =
        conn
        |> authorize_conn(service_account)
        |> put_req_header("content-type", "application/json")
        |> get("/groups/#{group.id}")

      assert %{"type" => "about:blank", "status" => 401, "title" => "Unauthorized"} =
               json_response(conn, 401)
    end
  end

  describe "create/2" do
    test "returns error when not authorized", %{conn: conn} do
      conn = post(conn, "/groups", %{})

      assert %{"type" => "about:blank", "status" => 401, "title" => "Unauthorized"} =
               json_response(conn, 401)
    end

    test "returns error on empty params/body", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> post("/groups")

      assert %{"type" => "about:blank", "status" => 400, "title" => "Bad Request"} =
               json_response(conn, 400)
    end

    test "returns error on invalid attrs", %{conn: conn, actor: actor} do
      attrs = %{}

      conn =
        conn
        |> authorize_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> post("/groups", group: attrs)

      assert %{"status" => 422, "validation_errors" => %{"name" => ["can't be blank"]}} =
               json_response(conn, 422)
    end

    test "creates an actor group with valid attrs", %{conn: conn, actor: actor} do
      attrs = %{
        "name" => "Test Group"
      }

      conn =
        conn
        |> authorize_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> post("/groups", group: attrs)

      assert resp = json_response(conn, 201)

      assert resp["data"]["name"] == attrs["name"]
    end

    test "ignores protected fields on create", %{conn: conn, actor: actor} do
      attrs = %{
        "name" => "Test Group",
        "idp_id" => "should-be-ignored",
        "directory_id" => "00000000-0000-0000-0000-000000000000",
        "entity_type" => "org_unit",
        "synced_at" => "2024-01-01T00:00:00Z"
      }

      conn =
        conn
        |> authorize_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> post("/groups", group: attrs)

      assert resp = json_response(conn, 201)

      assert resp["data"]["name"] == attrs["name"]
      assert resp["data"]["idp_id"] == nil
      assert resp["data"]["directory_id"] == nil
      assert resp["data"]["entity_type"] == "group"
      assert resp["data"]["synced_at"] == nil
    end
  end

  describe "update/2" do
    test "returns error when not authorized", %{conn: conn, account: account} do
      group = group_fixture(account: account)
      conn = put(conn, "/groups/#{group.id}", %{})

      assert %{"type" => "about:blank", "status" => 401, "title" => "Unauthorized"} =
               json_response(conn, 401)
    end

    test "returns error on empty params/body", %{conn: conn, account: account, actor: actor} do
      group = group_fixture(account: account)

      conn =
        conn
        |> authorize_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> put("/groups/#{group.id}")

      assert %{"type" => "about:blank", "status" => 400, "title" => "Bad Request"} =
               json_response(conn, 400)
    end

    test "returns error when attempting to edit a synced group", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      group = group_fixture(account: account, idp_id: "external-group-id")

      conn =
        conn
        |> authorize_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> put("/groups/#{group.id}", group: %{"name" => "New Name"})

      assert %{
               "type" => "about:blank",
               "status" => 403,
               "detail" => "Cannot update a synced Group"
             } =
               json_response(conn, 403)
    end

    test "returns error when attempting to edit the built-in Everyone group", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      group = managed_group_fixture(account: account, name: "Everyone")

      conn =
        conn
        |> authorize_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> put("/groups/#{group.id}", group: %{"name" => "New Name"})

      assert %{
               "status" => 403,
               "detail" => "Cannot update the built-in Everyone Group"
             } = json_response(conn, 403)

      assert Repo.get_by(Group, id: group.id, account_id: account.id).name == "Everyone"
    end

    test "updates an actor group", %{conn: conn, account: account, actor: actor} do
      group = group_fixture(account: account)

      attrs = %{"name" => "Updated Group"}

      conn =
        conn
        |> authorize_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> put("/groups/#{group.id}", group: attrs)

      assert resp = json_response(conn, 200)

      assert resp["data"]["id"] == group.id
      assert resp["data"]["name"] == attrs["name"]
    end

    test "keeps current name when name is omitted", %{conn: conn, account: account, actor: actor} do
      group = group_fixture(account: account)

      conn =
        conn
        |> authorize_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> put("/groups/#{group.id}", group: %{})

      assert resp = json_response(conn, 200)
      assert resp["data"]["name"] == group.name
    end

    test "returns not found when group does not exist", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> put("/groups/#{Ecto.UUID.generate()}", group: %{"name" => "New Name"})

      assert %{"type" => "about:blank", "status" => 404, "title" => "Not Found"} =
               json_response(conn, 404)
    end

    test "returns bad request for a body without group params", %{
      conn: conn,
      actor: actor
    } do
      conn =
        conn
        |> authorize_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> put("/groups/#{Ecto.UUID.generate()}")

      assert %{"type" => "about:blank", "status" => 400, "title" => "Bad Request"} =
               json_response(conn, 400)
    end

    test "returns unauthorized when actor cannot read the group", %{
      conn: conn,
      account: account
    } do
      service_account = actor_fixture(type: :service_account, account: account)
      group = group_fixture(account: account)

      conn =
        conn
        |> authorize_conn(service_account)
        |> put_req_header("content-type", "application/json")
        |> put("/groups/#{group.id}", group: %{"name" => "New Name"})

      assert %{"type" => "about:blank", "status" => 401, "title" => "Unauthorized"} =
               json_response(conn, 401)
    end
  end

  describe "delete/2" do
    test "returns error when not authorized", %{conn: conn, account: account} do
      group = group_fixture(account: account)
      conn = delete(conn, "/groups/#{group.id}")

      assert %{"type" => "about:blank", "status" => 401, "title" => "Unauthorized"} =
               json_response(conn, 401)
    end

    test "deletes an actor group", %{conn: conn, account: account, actor: actor} do
      group = group_fixture(account: account)

      conn =
        conn
        |> authorize_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> delete("/groups/#{group.id}")

      assert json_response(conn, 200) == %{
               "data" => %{
                 "id" => group.id,
                 "name" => group.name,
                 "email" => nil,
                 "entity_type" => "group",
                 "directory_id" => nil,
                 "idp_id" => nil,
                 "synced_at" => nil,
                 "type" => "static",
                 "inserted_at" => DateTime.to_iso8601(group.inserted_at),
                 "updated_at" => DateTime.to_iso8601(group.updated_at)
               }
             }

      refute Repo.get_by(Group, id: group.id, account_id: group.account_id)
    end

    test "keeps policies for the deleted group without a group", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      group = group_fixture(account: account)
      policy = policy_fixture(account: account, group: group)

      conn =
        conn
        |> authorize_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> delete("/groups/#{group.id}")

      assert json_response(conn, 200)
      assert Repo.get_by(Policy, id: policy.id, account_id: account.id).group_id == nil
    end

    test "returns error when attempting to delete the built-in Everyone group", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      group = managed_group_fixture(account: account, name: "Everyone")

      conn =
        conn
        |> authorize_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> delete("/groups/#{group.id}")

      assert %{
               "status" => 403,
               "detail" => "Cannot delete the built-in Everyone Group"
             } = json_response(conn, 403)

      assert Repo.get_by(Group, id: group.id, account_id: account.id)
    end

    test "returns not found when group does not exist", %{conn: conn, actor: actor} do
      conn =
        conn
        |> authorize_conn(actor)
        |> put_req_header("content-type", "application/json")
        |> delete("/groups/#{Ecto.UUID.generate()}")

      assert %{"type" => "about:blank", "status" => 404, "title" => "Not Found"} =
               json_response(conn, 404)
    end

    test "returns unauthorized when actor cannot read the group", %{
      conn: conn,
      account: account
    } do
      service_account = actor_fixture(type: :service_account, account: account)
      group = group_fixture(account: account)

      conn =
        conn
        |> authorize_conn(service_account)
        |> put_req_header("content-type", "application/json")
        |> delete("/groups/#{group.id}")

      assert %{"type" => "about:blank", "status" => 401, "title" => "Unauthorized"} =
               json_response(conn, 401)
    end
  end
end
