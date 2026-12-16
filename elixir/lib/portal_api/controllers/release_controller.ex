defmodule PortalAPI.ReleaseController do
  @moduledoc """
  Publishes the latest version of each Firezone component.

  Unauthenticated by design: Clients and scripts read it to learn whether an
  update is available.
  """

  use PortalAPI, :controller

  alias Portal.ComponentVersions

  @components ~w[apple android gui headless gateway]a

  @spec index(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def index(conn, _params) do
    conn
    |> put_resp_header("cache-control", "public, max-age=60")
    |> json(Map.new(@components, &{&1, ComponentVersions.component_version(&1)}))
  end
end
