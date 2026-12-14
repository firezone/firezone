defmodule Portal.Repo.BatchTest do
  use Portal.DataCase, async: true

  import Ecto.Query
  import Portal.PortalSessionFixtures

  alias Portal.PortalSession
  alias Portal.Repo.Batch

  describe "delete_all/2" do
    test "deletes every matching row across several batches" do
      expired = DateTime.add(DateTime.utc_now(), -1, :minute)

      expired_ids =
        for _ <- 1..5 do
          session = portal_session_fixture()
          session |> Ecto.Changeset.change(expires_at: expired) |> Repo.update!()
          session.id
        end

      kept = portal_session_fixture()

      query = from(s in PortalSession, where: s.id in ^expired_ids)

      assert Batch.delete_all(query, 2) == {5, nil}
      refute Repo.exists?(query)
      assert Repo.get_by(PortalSession, id: kept.id)
    end

    test "returns zero when nothing matches" do
      assert Batch.delete_all(from(s in PortalSession, where: false), 2) == {0, nil}
    end
  end
end
