defmodule Portal.ComponentVersions.Sync do
  @moduledoc """
  Oban worker that refreshes `component_releases` from the published GitHub
  releases of firezone/firezone. Each component's newest release is stored on
  every channel of that component.

  Apple and Android releases are only published on GitHub once the stores have
  approved them.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [period: :infinity, states: :incomplete]

  require Logger

  alias Portal.{ComponentRelease, ComponentVersions}

  @releases_url "https://api.github.com/repos/firezone/firezone/releases?per_page=100"

  # Kept per node: a job that runs on a node without one makes a full request.
  @etag_key {__MODULE__, :etag}

  @tag_prefixes %{
    "apple-client-" => :apple,
    "android-client-" => :android,
    "gui-client-" => :gui,
    "headless-client-" => :headless,
    "gateway-" => :gateway
  }

  @impl Oban.Worker
  def perform(_job) do
    config = Portal.Config.fetch_env!(:portal, ComponentVersions)
    req_opts = Keyword.merge(Keyword.get(config, :req_opts, []), headers: headers(config[:github_token]))

    case Req.get(@releases_url, req_opts) do
      {:ok, %Req.Response{status: 304}} ->
        :ok

      {:ok, %Req.Response{status: 200, body: releases} = response} when is_list(releases) ->
        now = DateTime.utc_now()
        latest = latest_versions(releases)

        rows =
          for {component, channels} <- ComponentRelease.channels(),
              version = latest[component],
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

        case Req.Response.get_header(response, "etag") do
          [etag | _] -> :persistent_term.put(@etag_key, etag)
          [] -> :ok
        end

      {:ok, %Req.Response{status: status, body: body}} ->
        Logger.error("Can't fetch Firezone releases", status: status, body: inspect(body))

      {:error, reason} ->
        Logger.error("Can't fetch Firezone releases", reason: inspect(reason))
    end

    :ok
  end

  defp headers(token) do
    etag = :persistent_term.get(@etag_key, nil)

    [authorization: token && "Bearer #{token}", if_none_match: etag]
    |> Enum.reject(fn {_name, value} -> value in [nil, ""] end)
  end

  defp latest_versions(releases) do
    for(
      %{"tag_name" => tag, "draft" => false, "prerelease" => false} <- releases,
      {component, version} <- [component_and_version(tag)],
      do: {component, version}
    )
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {component, versions} -> {component, Enum.max(versions, Version)} end)
  end

  defp component_and_version(tag) when is_binary(tag) do
    Enum.find_value(@tag_prefixes, :error, fn {prefix, component} ->
      with ^prefix <> version <- tag,
           {:ok, _version} <- Version.parse(version) do
        {component, version}
      else
        _other -> nil
      end
    end)
  end

  defp component_and_version(_tag), do: :error
end
