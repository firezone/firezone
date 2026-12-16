defmodule PortalAPI.ReleaseControllerTest do
  use PortalAPI.ConnCase, async: true

  test "returns the latest version of each component without credentials", %{conn: conn} do
    Portal.Config.put_env_override(:portal, Portal.ComponentVersions,
      versions: [apple: "1.5.10", android: "1.5.7", gui: "1.5.8", headless: "1.5.4", gateway: "1.4.18"]
    )

    conn = get(conn, "/releases")

    assert json_response(conn, 200) == %{
             "apple" => "1.5.10",
             "android" => "1.5.7",
             "gui" => "1.5.8",
             "headless" => "1.5.4",
             "gateway" => "1.4.18"
           }

    assert get_resp_header(conn, "cache-control") == ["public, max-age=60"]
    assert [content_type] = get_resp_header(conn, "content-type")
    assert content_type =~ "application/json"
  end
end
