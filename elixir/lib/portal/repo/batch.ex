defmodule Portal.Repo.Batch do
  @moduledoc false

  alias __MODULE__.Database
  require Logger

  @type entry :: {map(), term()}
  @type fk_partition_kind :: :simple | :composite | :composite_optional
  @type fk_partition :: {fk_partition_kind(), atom(), module()}

  @default_delete_batch_size 1_000

  @doc """
  Deletes the rows of an `(account_id, id)` keyed schema that `queryable` matches, at most
  `batch_size` rows per transaction, and returns how many it deleted.

  Each batch commits on its own, so no transaction holds every matched row's locks and the
  change consumers, which read whole transactions at once, get the deletes in bounded
  batches.
  """
  @spec delete_all(Ecto.Queryable.t(), pos_integer()) :: {non_neg_integer(), nil}
  def delete_all(queryable, batch_size \\ @default_delete_batch_size) do
    {do_delete_all(queryable, batch_size, 0), nil}
  end

  defp do_delete_all(queryable, batch_size, deleted) do
    case Database.delete_batch(queryable, batch_size) do
      {count, _} when count < batch_size -> deleted + count
      {count, _} -> do_delete_all(queryable, batch_size, deleted + count)
    end
  end

  @spec insert_all(module(), [entry()], keyword()) :: {non_neg_integer(), [entry()]}
  def insert_all(schema, entries, opts \\ [])

  def insert_all(_schema, [], _opts), do: {0, []}

  def insert_all(schema, entries, opts) when is_list(entries) and is_list(opts) do
    config = %{
      label: Keyword.get(opts, :label, inspect(schema)),
      fk_partitions: Keyword.get(opts, :fk_partitions, %{})
    }

    do_insert_all(schema, entries, [], 0, config)
  end

  defp do_insert_all(_schema, [], failed, inserted, _config), do: {inserted, failed}

  defp do_insert_all(schema, entries, failed, inserted_acc, config) do
    attrs_list = Enum.map(entries, fn {attrs, _meta} -> attrs end)

    {inserted, _} = Database.insert_all(schema, attrs_list)

    {inserted_acc + inserted, failed}
  rescue
    error in [Postgrex.Error] ->
      case error.postgres do
        %{code: :foreign_key_violation, constraint: constraint} ->
          {valid, invalid} = partition_for_constraint(entries, constraint, config)
          do_insert_all(schema, valid, failed ++ invalid, inserted_acc, config)

        # A data or integrity error comes from an entry, so split until each rejected entry
        # fails alone. Other errors (timeouts, lock failures) fail the batch without retries.
        %{pg_code: <<class::binary-size(2), _::binary>>}
        when class in ["22", "23"] and length(entries) > 1 ->
          {left, right} = Enum.split(entries, div(length(entries), 2))
          {inserted, failed} = do_insert_all(schema, left, failed, inserted_acc, config)
          do_insert_all(schema, right, failed, inserted, config)

        _ ->
          Logger.error(
            "Batch insert #{config.label} failed (#{length(entries)} entries): " <>
              Exception.message(error)
          )

          Portal.Telemetry.batch_writes_failed(config.label, length(entries))
          {inserted_acc, failed ++ entries}
      end

    error ->
      Logger.error(
        "Batch insert #{config.label} crashed (#{length(entries)} entries): " <>
          Exception.message(error)
      )

      Portal.Telemetry.batch_writes_failed(config.label, length(entries))
      {inserted_acc, failed ++ entries}
  catch
    kind, reason ->
      Logger.error(
        "Batch insert #{config.label} threw #{kind} (#{length(entries)} entries): " <>
          inspect(reason)
      )

      Portal.Telemetry.batch_writes_failed(config.label, length(entries))
      {inserted_acc, failed ++ entries}
  end

  defp partition_for_constraint(entries, constraint, config) do
    case Map.get(config.fk_partitions, constraint) do
      nil ->
        {[], entries}

      {:simple, key, schema} ->
        partition_by_simple(entries, key, schema)

      {:composite, key, schema} ->
        partition_by_composite(entries, key, schema)

      {:composite_optional, key, schema} ->
        {nil_entries, non_nil_entries} =
          Enum.split_with(entries, fn {attrs, _} -> is_nil(attrs[key]) end)

        {valid, invalid} = partition_by_composite(non_nil_entries, key, schema)
        {nil_entries ++ valid, invalid}
    end
  end

  defp partition_by_simple(entries, key, schema) do
    ids = entries |> Enum.map(fn {attrs, _} -> attrs[key] end) |> Enum.uniq()

    existing_ids = Database.existing_ids(schema, ids)

    Enum.split_with(entries, fn {attrs, _} ->
      MapSet.member?(existing_ids, attrs[key])
    end)
  end

  defp partition_by_composite(entries, key, schema) do
    ids_by_account =
      entries
      |> Enum.map(fn {attrs, _} -> {attrs[:account_id], attrs[key]} end)
      |> Enum.uniq()
      |> Enum.group_by(fn {account_id, _} -> account_id end, fn {_, id} -> id end)

    existing_pairs = Database.existing_pairs(schema, ids_by_account)

    Enum.split_with(entries, fn {attrs, _} ->
      MapSet.member?(existing_pairs, {attrs[:account_id], attrs[key]})
    end)
  end

  defmodule Database do
    @moduledoc false

    import Ecto.Query
    alias Portal.Safe

    def insert_all(schema, attrs_list) do
      Safe.unscoped()
      |> Safe.insert_all(schema, attrs_list)
    end

    def existing_ids(schema, ids) do
      from(t in schema, where: t.id in ^ids, select: t.id)
      |> Safe.unscoped()
      |> Safe.all()
      |> MapSet.new()
    end

    def delete_batch(queryable, batch_size) do
      %Ecto.Query{from: %{source: {_source, schema}}} = Ecto.Queryable.to_query(queryable)

      batch =
        from(r in queryable,
          select: %{account_id: r.account_id, id: r.id},
          limit: ^batch_size
        )

      from(r in schema,
        join: b in subquery(batch),
        on: b.account_id == r.account_id and b.id == r.id
      )
      |> Safe.unscoped()
      |> Safe.delete_all()
    end

    def existing_pairs(schema, ids_by_account) do
      conditions =
        Enum.reduce(ids_by_account, dynamic(false), fn {account_id, ids}, acc ->
          dynamic([t], ^acc or (t.account_id == ^account_id and t.id in ^ids))
        end)

      from(t in schema, where: ^conditions, select: {t.account_id, t.id})
      |> Safe.unscoped()
      |> Safe.all()
      |> MapSet.new()
    end
  end
end
