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
  `component_rollouts`. `GET /releases` serves the percentage as of the last
  reload.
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

  @doc "Pauses the rollout of the component's release. Does nothing if paused or released to all."
  @spec pause_rollout(ComponentRelease.component()) :: {:ok, ComponentRelease.t()} | {:error, :not_found}
  def pause_rollout(component), do: change_rollout(component, &pause/2)

  @doc "Resumes the paused rollout of the component's release. Does nothing if not paused."
  @spec resume_rollout(ComponentRelease.component()) :: {:ok, ComponentRelease.t()} | {:error, :not_found}
  def resume_rollout(component), do: change_rollout(component, &resume/2)

  @doc "Rolls the component's release out to all devices, ending a pause."
  @spec release_to_all(ComponentRelease.component()) :: {:ok, ComponentRelease.t()} | {:error, :not_found}
  def release_to_all(component), do: change_rollout(component, &release/2)

  defp change_rollout(component, changes) do
    with %ComponentRelease{} = release <- get_release(component) || {:error, :not_found},
         {:ok, release} <- Database.put_rollout(release, changes.(release, DateTime.utc_now())) do
      reload()
      {:ok, release}
    end
  end

  defp pause(%ComponentRelease{rollout_paused_at: nil, released_to_all: false}, now), do: %{rollout_paused_at: now}
  defp pause(%ComponentRelease{}, _now), do: %{}

  defp resume(%ComponentRelease{rollout_paused_at: nil}, _now), do: %{}

  defp resume(%ComponentRelease{} = release, now),
    do: %{rollout_paused_at: nil, rollout_paused_seconds: paused_seconds(release, now)}

  defp release(%ComponentRelease{} = release, now), do: Map.put(resume(release, now), :released_to_all, true)

  @doc """
  The rollout of the release at `now`: the whole days of active rollout (`nil`
  before `available_since`), the percentage of devices, and the seconds spent
  paused.
  """
  @spec rollout_at(ComponentRelease.t(), DateTime.t()) :: %{
          day: non_neg_integer() | nil,
          percent: 0..100,
          paused_seconds: non_neg_integer()
        }
  def rollout_at(%ComponentRelease{} = release, now) do
    paused_seconds = paused_seconds(release, now)
    active_seconds = DateTime.diff(now, release.available_since) - paused_seconds
    day = if active_seconds >= 0, do: div(active_seconds, 86_400)

    percent =
      cond do
        is_nil(day) -> 0
        release.released_to_all -> 100
        true -> Enum.at(@rollout_steps, day, List.last(@rollout_steps))
      end

    %{day: day, percent: percent, paused_seconds: paused_seconds}
  end

  # A pause only counts from `available_since`.
  defp paused_seconds(%ComponentRelease{rollout_paused_at: nil} = release, _now), do: release.rollout_paused_seconds

  defp paused_seconds(%ComponentRelease{} = release, now) do
    since = Enum.max([release.rollout_paused_at, release.available_since], DateTime)
    release.rollout_paused_seconds + max(DateTime.diff(now, since), 0)
  end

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
          rollout_paused_at: o.rollout_paused_at,
          rollout_paused_seconds: coalesce(o.rollout_paused_seconds, 0),
          released_to_all: coalesce(o.released_to_all, false)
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
        rollout_paused_at: release.rollout_paused_at,
        rollout_paused_seconds: release.rollout_paused_seconds,
        released_to_all: release.released_to_all,
        inserted_at: now,
        updated_at: now
      }

      Safe.unscoped()
      |> Safe.insert_all(ComponentRollout, [rollout],
        on_conflict: {:replace, [:rollout_paused_at, :rollout_paused_seconds, :released_to_all, :updated_at]},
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
