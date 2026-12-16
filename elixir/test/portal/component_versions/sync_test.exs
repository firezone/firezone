defmodule Portal.ComponentVersions.SyncTest do
  use Portal.DataCase, async: true
  use Oban.Testing, repo: Portal.Repo

  import ExUnit.CaptureLog

  alias Portal.ComponentVersions
  alias Portal.Mocks.FirezoneWebsite

  test "stores each component's version on all of its channels" do
    FirezoneWebsite.mock_versions_endpoint(%{
      "apple" => "1.5.10",
      "android" => "1.5.7",
      "gui" => "1.5.8",
      "headless" => "1.5.4",
      "gateway" => "1.4.18"
    })

    assert :ok = perform_job(Portal.ComponentVersions.Sync, %{})

    versions = Map.new(ComponentVersions.Database.list(), &{&1.channel, {&1.component, &1.version}})

    assert versions == %{
             apple_app_store: {:apple, "1.5.10"},
             macos_standalone: {:apple, "1.5.10"},
             android_play_store: {:android, "1.5.7"},
             windows: {:gui, "1.5.8"},
             linux_apt: {:gui, "1.5.8"},
             linux_package: {:gui, "1.5.8"},
             headless: {:headless, "1.5.4"},
             gateway: {:gateway, "1.4.18"}
           }
  end

  test "keeps the stored releases when the endpoint fails" do
    Req.Test.stub(Portal.ComponentVersions, &Plug.Conn.send_resp(&1, 500, "boom"))

    log = capture_log(fn -> assert :ok = perform_job(Portal.ComponentVersions.Sync, %{}) end)

    assert log =~ "Can't fetch Firezone versions"
    assert ComponentVersions.Database.list() == []
  end
end
