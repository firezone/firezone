defmodule Portal.ComponentVersions.Sync do
  @moduledoc """
  Oban worker that refreshes `component_releases` from the releases endpoint of
  the Firezone website, which lists one version per component. Every channel of
  a component gets that version.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [period: :infinity, states: :incomplete]

  require Logger

  alias Portal.{ComponentRelease, ComponentVersions}

  @impl Oban.Worker
  def perform(_job) do
    config = Portal.Config.fetch_env!(:portal, ComponentVersions)
    url = Keyword.fetch!(config, :firezone_releases_url)

    case Req.get(url, Keyword.get(config, :req_opts, [])) do
      {:ok, %Req.Response{status: 200, body: %{} = body}} ->
        now = DateTime.utc_now()

        rows =
          for {component, channels} <- ComponentRelease.channels(),
              version = body[Atom.to_string(component)],
              is_binary(version),
              channel <- channels do
            %{
              channel: channel,
              component: component,
              version: version,
              available_since: now,
              inserted_at: now,
              updated_at: now
            }
          end

        ComponentVersions.upsert(rows)
        ComponentVersions.reload()

      {:ok, %Req.Response{status: status, body: body}} ->
        Logger.error("Can't fetch Firezone versions", status: status, body: inspect(body))

      {:error, reason} ->
        Logger.error("Can't fetch Firezone versions", reason: inspect(reason))
    end

    :ok
  end
end
