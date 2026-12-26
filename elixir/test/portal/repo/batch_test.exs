defmodule Portal.Repo.BatchTest do
  use Portal.DataCase, async: true

  import Ecto.Query
  import ExUnit.CaptureLog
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

  describe "insert_all/3" do
    test "fails only the entries the database rejects" do
      session = portal_session_fixture()

      entries =
        for user_agent <- ["one", <<0xFF>>, "three", "four", <<0xFE>>] do
          attrs = %{
            id: Ecto.UUID.generate(),
            account_id: session.account_id,
            actor_id: session.actor_id,
            auth_provider_id: session.auth_provider_id,
            user_agent: user_agent,
            expires_at: session.expires_at,
            inserted_at: DateTime.utc_now()
          }

          {attrs, user_agent}
        end

      label = "test batch #{System.unique_integer([:positive])}"
      attach_failed_writes(label)

      {{inserted, failed}, log} =
        with_log(fn -> Batch.insert_all(PortalSession, entries, label: label) end)

      assert_received {:failed_writes, 1}
      assert_received {:failed_writes, 1}
      refute_received {:failed_writes, _count}

      assert log =~ "Batch insert"

      assert inserted == 3
      assert Enum.map(failed, &elem(&1, 1)) == [<<0xFF>>, <<0xFE>>]

      inserted_user_agents =
        from(s in PortalSession,
          where: s.account_id == ^session.account_id and s.id != ^session.id,
          select: s.user_agent
        )
        |> Repo.all()

      assert Enum.sort(inserted_user_agents) == ["four", "one", "three"]
    end
  end

  defp attach_failed_writes(label) do
    test_pid = self()

    :telemetry.attach(
      label,
      [:portal, :batch_writes, :failed],
      fn _event, %{count: count}, metadata, _config ->
        if metadata.label == label, do: send(test_pid, {:failed_writes, count})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(label) end)
  end
end
