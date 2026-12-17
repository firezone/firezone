defmodule Portal.ComponentVersions.SyncTest do
  use Portal.DataCase, async: true
  use Oban.Testing, repo: Portal.Repo

  import ExUnit.CaptureLog

  alias Portal.ComponentVersions

  setup do
    on_exit(fn -> :persistent_term.erase({ComponentVersions.Sync, :etag}) end)
  end

  defp release(tag, opts \\ []) do
    %{
      "tag_name" => tag,
      "draft" => opts[:draft] || false,
      "prerelease" => opts[:prerelease] || false,
      "published_at" => opts[:published_at] || "2026-12-01T10:00:00Z"
    }
  end

  defp stub_releases(releases) do
    Req.Test.stub(ComponentVersions, fn conn ->
      assert conn.request_path == "/repos/firezone/firezone/releases"
      Req.Test.json(conn, releases)
    end)
  end

  defp versions do
    ComponentVersions.Database.list()
    |> Enum.group_by(& &1.component, & &1.version)
    |> Map.new(fn {component, versions} -> {component, Enum.sort(versions)} end)
  end

  test "stores every published release" do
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
             apple: ["1.5.10", "1.5.9"],
             android: ["1.5.7"],
             gui: ["1.5.10", "1.5.8"],
             headless: ["1.5.4"],
             gateway: ["1.4.18"]
           }
  end

  test "stores the time GitHub published each release" do
    stub_releases([
      release("gateway-1.4.18", published_at: "2026-12-01T10:00:00Z"),
      release("gateway-1.4.19", published_at: "2026-12-08T12:30:00Z")
    ])

    assert :ok = perform_job(ComponentVersions.Sync, %{})

    assert ComponentVersions.Database.list() |> Map.new(&{&1.version, &1.available_since}) == %{
             "1.4.18" => ~U[2026-12-01 10:00:00.000000Z],
             "1.4.19" => ~U[2026-12-08 12:30:00.000000Z]
           }
  end

  test "keeps the stored releases of a component without a published release" do
    stub_releases([release("gateway-1.4.18")])
    assert :ok = perform_job(ComponentVersions.Sync, %{})

    stub_releases([release("gateway-1.4.19"), release("gui-client-1.5.8")])
    assert :ok = perform_job(ComponentVersions.Sync, %{})

    stub_releases([release("gui-client-1.5.9")])
    assert :ok = perform_job(ComponentVersions.Sync, %{})

    assert %{gateway: ["1.4.19"], gui: ["1.5.9"]} = versions()
  end

  test "keeps the stored releases when GitHub fails" do
    stub_releases([release("gateway-1.4.18")])
    assert :ok = perform_job(ComponentVersions.Sync, %{})

    Req.Test.stub(ComponentVersions, &Plug.Conn.send_resp(&1, 403, "rate limited"))
    log = capture_log(fn -> assert :ok = perform_job(ComponentVersions.Sync, %{}) end)

    assert log =~ "Can't fetch Firezone releases"
    assert %{gateway: ["1.4.18"]} = versions()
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
