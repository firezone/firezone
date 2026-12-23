defmodule PortalAPI.ReleaseControllerTest do
  use PortalAPI.ConnCase, async: true

  test "serves the newest version of each component without authentication", %{conn: conn} do
    conn = get(conn, "/releases")

    assert json_response(conn, 200) == %{
             "apple" => "1.0.0",
             "android" => "1.0.0",
             "gui" => "1.0.0",
             "headless" => "1.0.0",
             "gateway" => "1.0.0",
             "gui_rollout" => "0",
             "gateway_rollout" => "0"
           }

    assert get_resp_header(conn, "cache-control") == ["public, max-age=60"]
  end
end
