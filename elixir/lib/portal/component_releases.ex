defmodule Portal.ComponentReleases do
  @rollout_steps [1, 2, 5, 10, 20, 50, 100]

  @moduledoc """
  The published releases of each Firezone component.

  Releases are stored in `component_releases`, refreshed by
  `Portal.ComponentReleases.Sync`, and mirrored into an ETS table on every
  node. Until the table has rows for a component, its version comes from config.

  The mirror also holds the encoded body of `GET /releases`, built once per
  reload, so serving it is one ETS lookup.

  The newest `gui` release rolls out to #{inspect(@rollout_steps)} percent of
  devices, one step per day of active rollout. Time spent paused does not
  count, so a paused rollout stays at its current step. Releasing to all jumps
  to 100 percent. Each release has its own rollout, stored in
  `component_rollouts` as the start of its rollout clock and the moment it was
  paused. Resuming moves the start forward by the time paused. `GET /releases`
  serves the percentage as of the last reload.
  """

  use GenServer

  alias __MODULE__.Database
  alias Portal.{ComponentRelease, Device}

  @table __MODULE__.ETS
  @reload_every :timer.minutes(1)
  @components ~w[apple android gui headless gateway]a
  @reload_topic "component_releases"

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  # `reload_every: false` leaves the mirror empty, which the test environment
  # needs: this process has no database sandbox to read through.
  @impl true
  def init(opts) do
    :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])
    :ok = Portal.PubSub.subscribe(@reload_topic)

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

  @doc "Asks the mirror on every connected node to reload from the database now."
  @spec reload() :: :ok
  def reload, do: Portal.PubSub.broadcast(@reload_topic, :reload)

  # Rows are overwritten in place, so a reader never sees the mirror empty.
  # No component loses its releases, so no key goes stale.
  @doc "Reloads the ETS mirror from the database, in the caller's process."
  @spec refresh(:ets.table()) :: :ok
  def refresh(table \\ @table) do
    releases = Database.list()

    rows =
      releases
      |> Enum.group_by(& &1.component, &{&1.version, &1.available_since})
      |> Enum.to_list()

    gui_rollout =
      case newest_release(releases, :gui) do
        nil -> 0
        release -> rollout_at(release, DateTime.utc_now()).percent
      end

    :ets.insert(table, rows)
    :ets.insert(table, {:json, encode_latest(table, gui_rollout)})
    :ok
  end

  @doc """
  The JSON body of `GET /releases`: the newest version of each component, and
  the percentage of GUI Clients that should update to the newest `gui` version.
  """
  @spec latest_json(:ets.table()) :: binary()
  def latest_json(table \\ @table) do
    case :ets.lookup(table, :json) do
      [{:json, json}] -> json
      [] -> encode_latest(table, 0)
    end
  end

  defp encode_latest(table, gui_rollout) do
    @components
    |> Map.new(&{&1, component_version(&1, nil, table)})
    |> Map.put(:gui_rollout, gui_rollout)
    |> JSON.encode!()
  end

  @doc "Replaces the stored releases of every component that has one in `rows`."
  @spec replace([map()]) :: {:ok, {non_neg_integer(), nil}} | {:error, term()}
  def replace(rows), do: Database.replace(rows)

  @doc "The newest stored release of the component with its rollout, read from the database."
  @spec get_release(ComponentRelease.component()) :: ComponentRelease.t() | nil
  def get_release(component), do: Database.list() |> newest_release(component)

  defp newest_release(releases, component) do
    case Enum.filter(releases, &(&1.component == component)) do
      [] -> nil
      releases -> Enum.max_by(releases, & &1.version, Version)
    end
  end

  @doc "Pauses the rollout of the component's release. Does nothing if paused or at 100 percent."
  @spec pause_rollout(ComponentRelease.component(), DateTime.t()) :: {:ok, ComponentRelease.t()} | {:error, :not_found}
  def pause_rollout(component, now \\ DateTime.utc_now()), do: change_rollout(component, now, &pause/2)

  @doc "Resumes the paused rollout of the component's release. Does nothing if not paused."
  @spec resume_rollout(ComponentRelease.component(), DateTime.t()) :: {:ok, ComponentRelease.t()} | {:error, :not_found}
  def resume_rollout(component, now \\ DateTime.utc_now()), do: change_rollout(component, now, &resume/2)

  @doc """
  Rolls the component's release out to all devices, ending a pause. Does
  nothing if at 100 percent, or before the release is available.
  """
  @spec release_to_all(ComponentRelease.component(), DateTime.t()) :: {:ok, ComponentRelease.t()} | {:error, :not_found}
  def release_to_all(component, now \\ DateTime.utc_now()), do: change_rollout(component, now, &release/2)

  defp change_rollout(component, now, changes) do
    with %ComponentRelease{} = release <- get_release(component) || {:error, :not_found},
         {:ok, release} <- Database.put_rollout(release, changes.(release, now)) do
      reload()
      {:ok, release}
    end
  end

  defp pause(%ComponentRelease{rollout_paused_at: nil} = release, now) do
    if rollout_at(release, now).percent < 100, do: %{rollout_paused_at: now}, else: %{}
  end

  defp pause(%ComponentRelease{}, _now), do: %{}

  defp resume(%ComponentRelease{rollout_paused_at: nil}, _now), do: %{}

  defp resume(%ComponentRelease{} = release, now) do
    paused = max(DateTime.diff(now, paused_since(release)), 0)
    %{rollout_started_at: DateTime.add(started_at(release), paused), rollout_paused_at: nil}
  end

  defp release(%ComponentRelease{} = release, now) do
    case rollout_at(release, now) do
      %{day: nil} -> %{}
      %{percent: 100} -> %{}
      _rollout -> %{rollout_started_at: DateTime.add(now, -(length(@rollout_steps) - 1), :day), rollout_paused_at: nil}
    end
  end

  @doc """
  The rollout of the release at `now`: the whole days of active rollout (`nil`
  before `available_since`), the percentage of devices, and whether it is
  paused.
  """
  @spec rollout_at(ComponentRelease.t(), DateTime.t()) :: %{
          day: non_neg_integer() | nil,
          percent: 0..100,
          paused: boolean()
        }
  def rollout_at(%ComponentRelease{} = release, now) do
    paused = not is_nil(release.rollout_paused_at)
    until = if paused, do: paused_since(release), else: now
    active_seconds = DateTime.diff(until, started_at(release))

    if DateTime.before?(now, release.available_since) or active_seconds < 0 do
      %{day: nil, percent: 0, paused: paused}
    else
      day = div(active_seconds, 86_400)
      %{day: day, percent: Enum.at(@rollout_steps, day, List.last(@rollout_steps)), paused: paused}
    end
  end

  defp started_at(%ComponentRelease{} = release), do: release.rollout_started_at || release.available_since

  # A pause only counts from `available_since`.
  defp paused_since(%ComponentRelease{} = release),
    do: Enum.max([release.rollout_paused_at, release.available_since], DateTime)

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
    alias Portal.{ComponentRelease, ComponentRollout, Safe}

    def list do
      from(r in ComponentRelease,
        # Releases are not per account.
        # credo:disable-for-next-line Credo.Check.Warning.MissingAccountIdInJoin
        left_join: o in ComponentRollout,
        on: o.component == r.component and o.version == r.version,
        select_merge: %{
          rollout_started_at: o.rollout_started_at,
          rollout_paused_at: o.rollout_paused_at
        }
      )
      |> Safe.unscoped()
      |> Safe.all()
    end

    def put_rollout(release, changes) do
      release = Map.merge(release, changes)
      now = DateTime.utc_now()

      rollout = %{
        component: release.component,
        version: release.version,
        rollout_started_at: release.rollout_started_at,
        rollout_paused_at: release.rollout_paused_at,
        inserted_at: now,
        updated_at: now
      }

      Safe.unscoped()
      |> Safe.insert_all(ComponentRollout, [rollout],
        on_conflict: {:replace, [:rollout_started_at, :rollout_paused_at, :updated_at]},
        conflict_target: [:component, :version]
      )

      {:ok, release}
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
