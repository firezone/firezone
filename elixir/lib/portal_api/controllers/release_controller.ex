defmodule PortalAPI.ReleaseController do
  @moduledoc """
  Serves the newest version of each Firezone component, which Clients read to
  offer updates.

  Unauthenticated by design. The body is built once per reload of
  `Portal.ComponentReleases`, so a request costs one ETS lookup and touches
  neither the database nor the cluster-wide rate limiter.
  """

  use PortalAPI, :controller

  @spec index(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def index(conn, _params) do
    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("cache-control", "public, max-age=60")
    |> send_resp(200, Portal.ComponentReleases.latest_json())
  end
end
