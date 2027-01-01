defmodule Portal.Repo.PaginatorTest do
  use ExUnit.Case, async: true

  import Ecto.Query

  alias Portal.Repo.Paginator

  defmodule Query do
    def cursor_fields, do: [{:accounts, :desc, :inserted_at}, {:accounts, :desc, :id}]
  end

  @account %{inserted_at: ~U[2026-01-01 00:00:00.000000Z], id: Ecto.UUID.generate()}

  test "descending fields default to nulls last" do
    {sql, _params} = paginated_sql([])

    assert sql =~ ~s(ORDER BY a0."inserted_at" DESC NULLS LAST, a0."id" DESC NULLS LAST)
  end

  test "the natural null ordering can be requested explicitly" do
    {sql, _params} = paginated_sql(order_by_nulls: :natural)

    assert sql =~ ~s(ORDER BY a0."inserted_at" DESC, a0."id" DESC)
    refute sql =~ "NULLS"
  end

  test "a natural next page bounds the leading field and never matches nulls" do
    cursor = Paginator.encode_cursor(:after, Query.cursor_fields(), @account)
    {sql, params} = paginated_sql(order_by_nulls: :natural, cursor: cursor)

    assert sql =~ ~s{(a0."inserted_at" <= $}
    assert sql =~ ~s(ORDER BY a0."inserted_at" DESC, a0."id" DESC)
    refute sql =~ "IS NULL"
    assert @account.inserted_at in params
  end

  test "a natural previous page bounds the leading field and scans forward" do
    cursor = Paginator.encode_cursor(:before, Query.cursor_fields(), @account)
    {sql, _params} = paginated_sql(order_by_nulls: :natural, cursor: cursor)

    assert sql =~ ~s{(a0."inserted_at" >= $}
    assert sql =~ ~s(ORDER BY a0."inserted_at", a0."id")
    refute sql =~ "IS NULL"
  end

  test "a natural cursor with a nil value is rejected" do
    cursor = Paginator.encode_cursor(:after, Query.cursor_fields(), %{@account | id: nil})

    assert Paginator.init(Query, [], order_by_nulls: :natural, cursor: cursor) ==
             {:error, :invalid_cursor}
  end

  defp paginated_sql(init_opts) do
    {:ok, opts} = Paginator.init(Query, [], init_opts)

    query =
      from(account in Portal.Account, as: :accounts)
      |> Paginator.query(opts)

    Ecto.Adapters.SQL.to_sql(:all, Portal.Repo, query)
  end
end
