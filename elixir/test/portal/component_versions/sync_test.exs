defmodule Portal.ComponentVersions.SyncTest do
  use Portal.DataCase, async: true
  use Oban.Testing, repo: Portal.Repo

  import ExUnit.CaptureLog

  alias Portal.ComponentVersions

  setup do
    on_exit(fn -> :persistent_term.erase({ComponentVersions.Sync, :etag}) end)
  end

  defp release(tag, opts \\ []) do
    %{"tag_name" => tag, "draft" => opts[:draft] || false, "prerelease" => opts[:prerelease] || false}
  end

  defp stub_releases(releases) do
    Req.Test.stub(ComponentVersions, fn conn ->
      assert conn.request_path == "/repos/firezone/firezone/releases"
      Req.Test.json(conn, releases)
    end)
  end

  defp versions do
    Map.new(ComponentVersions.Database.list(), &{&1.channel, {&1.component, &1.version}})
  end

  test "stores each component's newest published release on all of its channels" do
    stub_releases([
      release("apple-client-1.5.10"),
      release("apple-client-1.5.9"),
      release("apple-client-1.6.0", draft: true),
      release("android-client-1.5.7"),
      release("gui-client-1.5.8"),
      release("gui-client-1.5.10"),
      release("gui-client-1.6.0", prerelease: true),
      release("headless-client-1.5.4"),
      release("gateway-1.4.18"),
      release("gateway-latest"),
      release("macos-client-9.9.9")
    ])

    assert :ok = perform_job(ComponentVersions.Sync, %{})

    assert versions() == %{
             apple_app_store: {:apple, "1.5.10"},
             macos_standalone: {:apple, "1.5.10"},
             android_play_store: {:android, "1.5.7"},
             windows: {:gui, "1.5.10"},
             linux_apt: {:gui, "1.5.10"},
             linux_package: {:gui, "1.5.10"},
             headless: {:headless, "1.5.4"},
             gateway: {:gateway, "1.4.18"}
           }
  end

  test "keeps the stored releases of a component without a published release" do
    stub_releases([release("gateway-1.4.18")])
    assert :ok = perform_job(ComponentVersions.Sync, %{})

    stub_releases([release("gateway-1.4.19"), release("gui-client-1.5.8")])
    assert :ok = perform_job(ComponentVersions.Sync, %{})

    stub_releases([release("gui-client-1.5.9")])
    assert :ok = perform_job(ComponentVersions.Sync, %{})

    assert %{gateway: {:gateway, "1.4.19"}, windows: {:gui, "1.5.9"}} = versions()
  end

  test "keeps the stored releases when GitHub fails" do
    stub_releases([release("gateway-1.4.18")])
    assert :ok = perform_job(ComponentVersions.Sync, %{})

    Req.Test.stub(ComponentVersions, &Plug.Conn.send_resp(&1, 403, "rate limited"))
    log = capture_log(fn -> assert :ok = perform_job(ComponentVersions.Sync, %{}) end)

    assert log =~ "Can't fetch Firezone releases"
    assert %{gateway: {:gateway, "1.4.18"}} = versions()
  end

  test "sends the stored ETag and keeps the rows when GitHub answers 304" do
    test_pid = self()

    Req.Test.stub(ComponentVersions, fn conn ->
      conn
      |> Plug.Conn.put_resp_header("etag", ~s(W/"abc"))
      |> Req.Test.json([release("gateway-1.4.18")])
    end)

    assert :ok = perform_job(ComponentVersions.Sync, %{})
    before = versions()

    Req.Test.stub(ComponentVersions, fn conn ->
      send(test_pid, {:if_none_match, Plug.Conn.get_req_header(conn, "if-none-match")})
      Plug.Conn.send_resp(conn, 304, "")
    end)

    assert :ok = perform_job(ComponentVersions.Sync, %{})

    assert_received {:if_none_match, [~s(W/"abc")]}
    assert versions() == before
  end

  test "sends the GitHub token only when configured" do
    test_pid = self()

    Req.Test.stub(ComponentVersions, fn conn ->
      send(test_pid, {:authorization, Plug.Conn.get_req_header(conn, "authorization")})
      Req.Test.json(conn, [])
    end)

    assert :ok = perform_job(ComponentVersions.Sync, %{})
    assert_received {:authorization, []}

    Portal.Config.merge_env_override(:portal, ComponentVersions, github_token: "secret")

    assert :ok = perform_job(ComponentVersions.Sync, %{})
    assert_received {:authorization, ["Bearer secret"]}
  end
end
