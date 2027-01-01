defmodule Portal.ComponentReleases do
  @rollout_steps [1, 2, 5, 10, 20, 50, 100]

  @moduledoc """
  The published releases of each Firezone component.

  Releases are stored in `component_releases`, refreshed by
  `Portal.ComponentReleases.Sync`, and cached on every node by
  `Portal.TableCache` with the newest version of each component. Until the
  table has rows for a component, its version comes from config.

  The newest `gui` and `gateway` releases roll out to #{inspect(@rollout_steps)} percent of
  devices, one step per day of active rollout. Time spent paused does not
  count, so a paused rollout stays at its current step. Each release has its
  own rollout, stored on its row as the start of its rollout clock and the
  moment it was paused. Resuming moves the start forward by the time
  paused. The percentage changes without a write to the table, so
  `GET /releases` computes it on each request from the cached release.
  """

  alias __MODULE__.Database
  alias Portal.{ComponentRelease, Device, TableCache}

  @cache __MODULE__.Cache
  @components ~w[apple android gui headless gateway]a
  @rollout_components ~w[gui gateway]a

  def child_spec(_opts), do: TableCache.child_spec(name: @cache, table: "component_releases")

  @doc """
  The JSON body of `GET /releases`: the newest version of each component, and
  the percentage of GUI Clients and Gateways that should update to their newest
  version. Every value is a string, because Apple Clients decode the body as a
  map of strings.
  """
  @spec latest_json() :: binary()
  def latest_json do
    %{versions: versions, rollouts: rollouts} = cached()
    now = DateTime.utc_now()

    rollouts
    |> Map.new(fn
      {component, nil} ->
        {"#{component}_rollout", "0"}

      {component, release} ->
        {"#{component}_rollout", Integer.to_string(rollout_at(release, now).percent)}
    end)
    |> Map.merge(versions)
    |> JSON.encode!()
  end

  @doc "Stores new releases and updates the publication time of stored ones."
  @spec upsert([map()]) :: {non_neg_integer(), nil}
  def upsert(rows), do: Database.upsert(rows)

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
  @spec pause_rollout(ComponentRelease.component(), DateTime.t()) ::
          {:ok, ComponentRelease.t()} | {:error, :not_found}
  def pause_rollout(component, now \\ DateTime.utc_now()),
    do: change_rollout(component, now, &pause/2)

  @doc "Resumes the paused rollout of the component's release. Does nothing if not paused."
  @spec resume_rollout(ComponentRelease.component(), DateTime.t()) ::
          {:ok, ComponentRelease.t()} | {:error, :not_found}
  def resume_rollout(component, now \\ DateTime.utc_now()),
    do: change_rollout(component, now, &resume/2)

  defp change_rollout(component, now, changes) do
    with %ComponentRelease{} = release <- get_release(component) || {:error, :not_found} do
      Database.put_rollout(release, changes.(release, now))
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

    if DateTime.before?(now, release.available_since) do
      %{day: nil, percent: 0, paused: paused}
    else
      day = div(DateTime.diff(until, started_at(release)), 86_400)

      %{
        day: day,
        percent: Enum.at(@rollout_steps, day, List.last(@rollout_steps)),
        paused: paused
      }
    end
  end

  defp started_at(%ComponentRelease{} = release),
    do: release.rollout_started_at || release.available_since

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
  def client_version(%Device{type: type} = client, released_before \\ nil)
      when type != :gateway do
    client
    |> get_component_type()
    |> component_version(released_before)
  end

  # A component whose stored releases are all newer than `released_before`
  # resolves to its oldest one.
  def component_version(component, released_before \\ nil) do
    version(cached().releases, component, released_before)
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

  defp cached, do: TableCache.get(@cache, &load/0)

  defp load do
    stored = Database.list()
    releases = Enum.group_by(stored, & &1.component, &{&1.version, &1.available_since})
    versions = Map.new(@components, &{&1, version(releases, &1, nil)})
    rollouts = Map.new(@rollout_components, &{&1, newest_release(stored, &1)})
    %{releases: releases, versions: versions, rollouts: rollouts}
  end

  defp version(releases, component, released_before) do
    case Map.fetch(releases, component) do
      {:ok, component_releases} -> newest(component_releases, released_before)
      :error -> configured_version(component)
    end
  end

  defp newest(releases, nil), do: releases |> Enum.map(&elem(&1, 0)) |> Enum.max(Version)

  defp newest(releases, %DateTime{} = released_before) do
    case Enum.filter(releases, fn {_version, at} ->
           DateTime.compare(at, released_before) != :gt
         end) do
      [] -> releases |> Enum.map(&elem(&1, 0)) |> Enum.min(Version)
      released -> newest(released, nil)
    end
  end

  defp configured_version(component) do
    Portal.Config.get_env(:portal, __MODULE__, [])
    |> Keyword.get(:versions, [])
    |> Keyword.get(component, "0.0.0")
  end

  defmodule Database do
    import Ecto.Query
    alias Portal.{ComponentRelease, Safe}

    def list do
      ComponentRelease
      |> Safe.unscoped()
      |> Safe.all()
    end

    def put_rollout(release, changes) do
      release
      |> Ecto.Changeset.change(changes)
      |> Safe.unscoped()
      |> Safe.update()
    end

    def upsert(rows) do
      Safe.unscoped()
      |> Safe.insert_all(ComponentRelease, rows,
        on_conflict: changed_release(),
        conflict_target: [:component, :version]
      )
    end

    defp changed_release do
      from(r in ComponentRelease,
        where: r.available_since != fragment("EXCLUDED.available_since"),
        update: [
          set: [
            available_since: fragment("EXCLUDED.available_since"),
            updated_at: fragment("EXCLUDED.updated_at")
          ]
        ]
      )
    end
  end
end
