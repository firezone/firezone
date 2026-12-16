defmodule Portal.ComponentVersions do
  @moduledoc """
  The current version of each Firezone component.

  Releases are stored per distribution channel in `component_releases`,
  refreshed by `Portal.ComponentVersions.Sync`, and mirrored into an ETS table
  on every node. A component's version is the lowest across its channels, so
  nothing requires a version that some channel does not offer yet. Until the
  table has rows, the versions come from config.
  """

  use GenServer

  alias __MODULE__.Database
  alias Portal.Device
  alias Portal.Policies.Postures

  @table __MODULE__.ETS
  @reload_every :timer.minutes(1)

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  # `reload_every: false` leaves the mirror empty, which the test environment
  # needs: this process has no database sandbox to read through.
  @impl true
  def init(opts) do
    :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])

    interval =
      case Keyword.get(opts, :reload_every, Portal.Config.get_env(:portal, __MODULE__, [])[:reload_every]) do
        nil -> @reload_every
        interval -> interval
      end

    if interval do
      send(self(), :reload)
    end

    {:ok, %{interval: interval}}
  end

  @impl true
  def handle_info(:reload, %{interval: false} = state), do: {:noreply, state}

  def handle_info(:reload, state) do
    refresh()
    Process.send_after(self(), :reload, state.interval)
    {:noreply, state}
  end

  @doc "Asks the mirror on this node to reload from the database now."
  @spec reload() :: :ok
  def reload do
    send(__MODULE__, :reload)
    :ok
  end

  @doc "Reloads the ETS mirror from the database, in the caller's process."
  @spec refresh(:ets.table()) :: :ok
  def refresh(table \\ @table) do
    rows =
      Database.list()
      |> Enum.group_by(& &1.component, &Postures.parse_version(&1.version))
      |> Enum.map(fn {component, versions} ->
        {component, versions |> Enum.min(&(Postures.compare_versions(&1, &2) != :gt)) |> Enum.join(".")}
      end)

    :ets.delete_all_objects(table)
    :ets.insert(table, rows)
    :ok
  end

  @doc "Stores the given channel releases, keeping `available_since` of a channel whose version is unchanged."
  @spec upsert([map()]) :: {non_neg_integer(), nil}
  def upsert(rows), do: Database.upsert(rows)

  def gateway_version do
    component_version(:gateway)
  end

  def client_version(%Device{type: type} = client) when type != :gateway do
    client
    |> get_component_type()
    |> component_version()
  end

  def component_version(component, table \\ @table) do
    case :ets.lookup(table, component) do
      [{_component, version}] -> version
      [] -> configured_version(component)
    end
  end

  defp configured_version(component) do
    Portal.Config.get_env(:portal, __MODULE__, [])
    |> Keyword.get(:versions, [])
    |> Keyword.get(component, "0.0.0")
  end

  def get_component_type(%Device{
        type: type,
        actor: %Portal.Actor{type: :service_account}
      })
      when type != :gateway,
      do: :headless

  def get_component_type(%Device{type: type, last_seen_user_agent: ua})
      when type != :gateway and is_binary(ua),
      do: get_component_type_from_user_agent(ua)

  def get_component_type(%Device{type: type}) when type != :gateway, do: :gui

  def get_component_type_from_user_agent(user_agent) when is_binary(user_agent) do
    cond do
      String.contains?(user_agent, "headless-client/") -> :headless
      String.contains?(user_agent, "gui-client/") -> :gui
      String.contains?(user_agent, "apple-client/") -> :apple
      String.contains?(user_agent, "android-client/") -> :android
      String.starts_with?(user_agent, "Mac OS") -> :apple
      String.starts_with?(user_agent, "macOS") -> :apple
      String.starts_with?(user_agent, "iOS") -> :apple
      String.starts_with?(user_agent, "Android") -> :android
      true -> :gui
    end
  end

  defmodule Database do
    import Ecto.Query
    alias Portal.{ComponentRelease, Safe}

    def list do
      ComponentRelease
      |> Safe.unscoped()
      |> Safe.all()
    end

    def upsert(rows) do
      on_conflict =
        from(r in ComponentRelease,
          where: r.version != fragment("EXCLUDED.version"),
          update: [
            set: [
              component: fragment("EXCLUDED.component"),
              version: fragment("EXCLUDED.version"),
              available_since: fragment("EXCLUDED.available_since"),
              updated_at: fragment("EXCLUDED.updated_at")
            ]
          ]
        )

      Safe.unscoped()
      |> Safe.insert_all(ComponentRelease, rows, on_conflict: on_conflict, conflict_target: [:channel])
    end
  end
end
