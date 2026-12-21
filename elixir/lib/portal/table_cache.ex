defmodule Portal.TableCache do
  @moduledoc """
  Keeps one value built from a database table on each node.

  The first read builds the value with the caller's loader and keeps it. Each
  change to the table drops the value on every node, so the next read builds it
  again. The table's `Portal.Changes.Hooks` module calls `invalidate/1`.

  Loads run in the cache process, after any drop that arrived before them. A
  change that commits during a load is dropped after that load, so a stale value
  never stays.

  With `enabled: false`, reads call the loader in the caller and keep nothing.
  Tests need this: the cache process has no database sandbox.
  """
  use GenServer

  alias Portal.PubSub

  def child_spec(opts) do
    %{id: Keyword.fetch!(opts, :name), start: {__MODULE__, :start_link, [opts]}}
  end

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))
  end

  @doc "The cached value, or the result of `load`, which is then cached."
  @spec get(atom(), (-> value)) :: value when value: term()
  def get(name, load) do
    if enabled?() do
      case :ets.lookup(name, :value) do
        [{:value, value}] -> value
        [] -> GenServer.call(name, {:load, load})
      end
    else
      load.()
    end
  end

  @doc "Drops the value built from `table` on every node."
  @spec invalidate(String.t()) :: :ok | {:error, term()}
  def invalidate(table), do: PubSub.broadcast(topic(table), :invalidate)

  @impl true
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    :ets.new(name, [:named_table, :set, :protected, read_concurrency: true])
    :ok = PubSub.subscribe(opts |> Keyword.fetch!(:table) |> topic())
    {:ok, name}
  end

  @impl true
  def handle_call({:load, load}, _from, name) do
    case :ets.lookup(name, :value) do
      [{:value, value}] ->
        {:reply, value, name}

      [] ->
        value = load.()
        :ets.insert(name, {:value, value})
        {:reply, value, name}
    end
  end

  @impl true
  def handle_info(:invalidate, name) do
    :ets.delete(name, :value)
    {:noreply, name}
  end

  defp topic(table), do: "table_cache:" <> table

  defp enabled? do
    Portal.Config.get_env(:portal, __MODULE__, []) |> Keyword.get(:enabled, true)
  end
end
