defmodule Portal.ComponentReleases do
  @moduledoc """
  The published releases of each Firezone component.

  Releases are stored in `component_releases`, refreshed by
  `Portal.ComponentReleases.Sync`, and mirrored into an ETS table on every
  node. Until the table has rows for a component, its version comes from config.

  The mirror also holds the encoded body of `GET /releases`, built once per
  reload, so serving it is one ETS lookup.
  """

  use GenServer

  alias __MODULE__.Database
  alias Portal.Device

  @table __MODULE__.ETS
  @reload_every :timer.minutes(1)
  @components ~w[apple android gui headless gateway]a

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

    {:ok, %{interval: interval, timer: nil}}
  end

  @impl true
  def handle_info(:reload, %{interval: false} = state), do: {:noreply, state}

  def handle_info(:reload, state) do
    refresh()
    if state.timer, do: Process.cancel_timer(state.timer)
    {:noreply, %{state | timer: Process.send_after(self(), :reload, state.interval)}}
  end

  @doc "Asks the mirror on this node to reload from the database now."
  @spec reload() :: :ok
  def reload do
    send(__MODULE__, :reload)
    :ok
  end

  # Rows are overwritten in place, so a reader never sees the mirror empty.
  # No component loses its releases, so no key goes stale.
  @doc "Reloads the ETS mirror from the database, in the caller's process."
  @spec refresh(:ets.table()) :: :ok
  def refresh(table \\ @table) do
    rows =
      Database.list()
      |> Enum.group_by(& &1.component, &{&1.version, &1.available_since})
      |> Enum.to_list()

    :ets.insert(table, rows)
    :ets.insert(table, {:json, encode_latest(table)})
    :ok
  end

  @doc "The JSON body of `GET /releases`: the newest version of each component."
  @spec latest_json(:ets.table()) :: binary()
  def latest_json(table \\ @table) do
    case :ets.lookup(table, :json) do
      [{:json, json}] -> json
      [] -> encode_latest(table)
    end
  end

  defp encode_latest(table) do
    @components
    |> Map.new(&{&1, component_version(&1, nil, table)})
    |> JSON.encode!()
  end

  @doc "Replaces the stored releases of every component that has one in `rows`."
  @spec replace([map()]) :: {:ok, {non_neg_integer(), nil}} | {:error, term()}
  def replace(rows), do: Database.replace(rows)

  def gateway_version do
    component_version(:gateway)
  end

  @doc """
  The newest release for the client's platform, or with `released_before`,
  the newest one published at or before that moment.
  """
  def client_version(%Device{type: type} = client, released_before \\ nil) when type != :gateway do
    client
    |> get_component_type()
    |> component_version(released_before)
  end

  # A component whose stored releases are all newer than `released_before`
  # resolves to its oldest one.
  def component_version(component, released_before \\ nil, table \\ @table) do
    case :ets.lookup(table, component) do
      [{_component, releases}] -> newest(releases, released_before)
      [] -> configured_version(component)
    end
  end

  defp newest(releases, nil), do: releases |> Enum.map(&elem(&1, 0)) |> Enum.max(Version)

  defp newest(releases, %DateTime{} = released_before) do
    case Enum.filter(releases, fn {_version, at} -> DateTime.compare(at, released_before) != :gt end) do
      [] -> releases |> Enum.map(&elem(&1, 0)) |> Enum.min(Version)
      released -> newest(released, nil)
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

    def replace(rows) do
      components = rows |> Enum.map(& &1.component) |> Enum.uniq()

      Safe.transaction(Safe.unscoped(), fn ->
        from(r in ComponentRelease, where: r.component in ^components)
        |> Safe.unscoped()
        |> Safe.delete_all()

        {:ok, Safe.unscoped() |> Safe.insert_all(ComponentRelease, rows)}
      end)
    end
  end
end
