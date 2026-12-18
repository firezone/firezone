defmodule Portal.ComponentReleases do
  @moduledoc """
  The published releases of each Firezone component.

  Releases are stored in `component_releases`, refreshed by
  `Portal.ComponentReleases.Sync`, and cached on every node by
  `Portal.TableCache` with the encoded body of `GET /releases`. Until the table
  has rows for a component, its version comes from config.
  """

  alias __MODULE__.Database
  alias Portal.{Device, TableCache}

  @cache __MODULE__.Cache
  @components ~w[apple android gui headless gateway]a

  def child_spec(_opts), do: TableCache.child_spec(name: @cache, table: "component_releases")

  @doc "The JSON body of `GET /releases`: the newest version of each component."
  @spec latest_json() :: binary()
  def latest_json, do: cached().json

  @doc "Stores new releases and updates the publication time of stored ones."
  @spec upsert([map()]) :: {non_neg_integer(), nil}
  def upsert(rows), do: Database.upsert(rows)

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
    releases = Database.list() |> Enum.group_by(& &1.component, &{&1.version, &1.available_since})
    json = @components |> Map.new(&{&1, version(releases, &1, nil)}) |> JSON.encode!()
    %{releases: releases, json: json}
  end

  defp version(releases, component, released_before) do
    case Map.fetch(releases, component) do
      {:ok, component_releases} -> newest(component_releases, released_before)
      :error -> configured_version(component)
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

  defmodule Database do
    import Ecto.Query
    alias Portal.{ComponentRelease, Safe}

    def list do
      ComponentRelease
      |> Safe.unscoped()
      |> Safe.all()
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
