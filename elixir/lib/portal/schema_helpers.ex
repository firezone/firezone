defmodule Portal.SchemaHelpers do
  defmodule CastError do
    defexception [:schema, :fields]

    @impl true
    def message(%{schema: schema, fields: fields}) do
      "could not cast #{inspect(schema)} from replicated data, invalid fields: #{inspect(fields)}"
    end
  end

  @doc """
  Converts a map of string params to a schema struct with values casted.
  Uses Ecto changesets for robust casting that handles all Ecto features.

  Raises `Portal.SchemaHelpers.CastError` when any value does not cast, so a
  struct with fields silently reset to their defaults is never returned.
  """
  def struct_from_params(schema_module, params) do
    fields = schema_module.__schema__(:fields)
    embeds = schema_module.__schema__(:embeds)

    changeset =
      schema_module
      |> struct()
      |> Ecto.Changeset.cast(params, fields -- embeds)
      |> cast_all_embeds(schema_module, embeds)

    case invalid_fields(changeset, params, fields) do
      [] when changeset.valid? -> Ecto.Changeset.apply_changes(changeset)
      invalid -> raise CastError, schema: schema_module, fields: invalid
    end
  end

  @doc """
  Folds a struct rebuilt from the WAL onto the copy a process already holds,
  keeping the state that only lives in that process.

  `struct_from_params/2` casts persisted fields and embeds, so a broadcast
  struct carries neither virtual fields (which are not in `__schema__(:fields)`)
  nor associations (which arrive `NotLoaded`). Assigning one wholesale silently
  resets both. `preserve` names any persisted columns the holder also owns, for
  values written to the database later than they are known in memory.

  The broadcast is rebuilt as this node's struct first: during a deploy it can
  come from a node whose struct has other keys.
  """
  def merge_broadcast(%module{} = current, %module{} = broadcast, preserve \\ []) do
    broadcast = struct(module, Map.from_struct(broadcast))

    broadcast =
      Enum.reduce(module.__schema__(:virtual_fields) ++ preserve, broadcast, fn field, struct ->
        Map.replace!(struct, field, Map.fetch!(current, field))
      end)

    Enum.reduce(module.__schema__(:associations), broadcast, fn assoc, struct ->
      case Map.fetch!(current, assoc) do
        %Ecto.Association.NotLoaded{} -> struct
        loaded -> Map.replace!(struct, assoc, loaded)
      end
    end)
  end

  defp invalid_fields(changeset, params, fields) do
    unchanged_toast =
      Enum.filter(fields, &(Map.get(params, Atom.to_string(&1)) == :unchanged_toast))

    changeset
    |> Ecto.Changeset.traverse_errors(& &1)
    |> Map.keys()
    |> Enum.concat(unchanged_toast)
    |> Enum.uniq()
  end

  # Cast all embedded fields
  defp cast_all_embeds(changeset, schema_module, embeds) do
    Enum.reduce(embeds, changeset, fn embed_field, acc ->
      embed_type = schema_module.__schema__(:embed, embed_field)

      case embed_type do
        %Ecto.Embedded{cardinality: :one} ->
          Ecto.Changeset.cast_embed(acc, embed_field, with: &embedded_changeset/2)

        %Ecto.Embedded{cardinality: :many} ->
          Ecto.Changeset.cast_embed(acc, embed_field, with: &embedded_changeset/2)

        _ ->
          acc
      end
    end)
  end

  # Generic changeset function for embedded schemas
  defp embedded_changeset(struct, params) do
    schema_module = struct.__struct__
    fields = schema_module.__schema__(:fields)
    embeds = schema_module.__schema__(:embeds)

    struct
    |> Ecto.Changeset.cast(params, fields -- embeds)
    |> cast_all_embeds(schema_module, embeds)
  end
end
