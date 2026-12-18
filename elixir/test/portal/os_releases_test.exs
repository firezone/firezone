defmodule Portal.OSReleasesTest do
  use Portal.DataCase, async: true

  alias Portal.{OSRelease, OSReleases}

  setup do
    put(:macos, "95", "95.6.1", true)
    put(:macos, "93", "93.7.6", false)
    put(:ios, "98", "98.6", true)
    put(:windows, "10.0.96100", "10.0.96100.4652", true)
    put(:windows, "10.0.99045", "10.0.99045.6093", false)
    put(:linux, "96.12", "96.12.34", true)
    :ok
  end

  defp put(os, line, latest, supported?) do
    Repo.insert!(%OSRelease{
      os: os,
      line: line,
      latest_version: latest,
      supported: supported?,
      fetched_at: DateTime.utc_now()
    })
  end

  test "line_for/2 places a version on its release line" do
    assert OSReleases.line_for(:windows, [10, 0, 26100, 4652]) == "10.0.26100"
    assert OSReleases.line_for(:windows, [11]) == nil
    assert OSReleases.line_for(:macos, [15, 6, 1]) == "15"
    assert OSReleases.line_for(:ios, [18]) == "18"
    assert OSReleases.line_for(:linux, [6, 12, 34]) == "6.12"
    assert OSReleases.line_for(:linux, [6]) == nil
    assert OSReleases.line_for(:macos, []) == nil
  end

  test "up_to_date?/2 is true only on the newest patch of a supported line" do
    assert OSReleases.up_to_date?(:macos, "95.6.1")
    assert OSReleases.up_to_date?(:macos, "95.7")
    refute OSReleases.up_to_date?(:macos, "95.6")
    refute OSReleases.up_to_date?(:macos, "93.7.6"), "an unsupported line is never up to date"

    refute OSReleases.up_to_date?(:macos, "94.7.6"),
           "a line the feed does not list is not supported"

    assert OSReleases.up_to_date?(:windows, "10.0.96100.4652")
    refute OSReleases.up_to_date?(:windows, "10.0.96100.2894")
    refute OSReleases.up_to_date?(:windows, "10.0.99045.6093")
    assert OSReleases.up_to_date?(:linux, "96.12.34")
    refute OSReleases.up_to_date?(:linux, "96.12.1")
    assert OSReleases.up_to_date?(:macos, "garbage") == nil
  end

  test "row_up_to_date?/2 reads the OS and version off each provider's row" do
    assert OSReleases.row_up_to_date?(%Portal.Intune.Device{
             operating_system: "macOS",
             os_version: "95.6.1"
           })

    refute OSReleases.row_up_to_date?(%Portal.Intune.Device{
             operating_system: "Windows",
             os_version: "10.0.96100.1000"
           })

    assert OSReleases.row_up_to_date?(%Portal.Intune.Device{
             operating_system: "iOS",
             os_version: "98.6"
           })

    android = %Portal.Intune.Device{operating_system: "Android", os_version: "95"}
    after_bulletin = ~D[2026-09-15]

    assert OSReleases.row_up_to_date?(
             %{android | android_security_patch_level: ~D[2026-09-05]},
             after_bulletin
           )

    assert OSReleases.row_up_to_date?(
             %{android | android_security_patch_level: ~D[2026-09-01]},
             after_bulletin
           )

    refute OSReleases.row_up_to_date?(
             %{android | android_security_patch_level: ~D[2026-08-05]},
             after_bulletin
           )

    before_bulletin = ~D[2026-09-03]

    assert OSReleases.row_up_to_date?(
             %{android | android_security_patch_level: ~D[2026-08-05]},
             before_bulletin
           )

    refute OSReleases.row_up_to_date?(
             %{android | android_security_patch_level: ~D[2026-07-05]},
             before_bulletin
           )

    assert OSReleases.row_up_to_date?(android, after_bulletin) == nil
    assert OSReleases.row_up_to_date?(%Portal.Iru.Device{os_name: "iPadOS", os_version: "98.6"})

    assert OSReleases.row_up_to_date?(%Portal.Defender.Device{
             os_platform: "macOS",
             version: "95.6.1"
           })

    assert OSReleases.row_up_to_date?(%Portal.Santa.Device{os_version: "95.6.1"})

    assert OSReleases.row_up_to_date?(%Portal.SentinelOne.Device{
             os_type: "macos",
             os_revision: "95.6.1"
           })

    assert OSReleases.row_up_to_date?(%Portal.SentinelOne.Device{
             os_type: "windows",
             os_revision: "10.0.96100.4652"
           })

    assert OSReleases.row_up_to_date?(%Portal.Defender.Device{
             os_platform: "Windows11",
             version: "24H2"
           }) == nil

    assert OSReleases.row_up_to_date?(%Portal.SentinelOne.Device{
             os_type: "windows",
             os_revision: "24H2"
           }) == nil

    assert OSReleases.row_up_to_date?(%Portal.SentinelOne.Device{
             os_type: "linux",
             os_revision: "24.04.2 LTS"
           }) == nil

    assert OSReleases.row_up_to_date?(%Portal.Intune.Device{
             operating_system: nil,
             os_version: nil
           }) == nil

    assert OSReleases.row_up_to_date?(%Portal.Sophos.Device{
             os_platform: "macOS",
             os_major_version: 95,
             os_minor_version: 6,
             os_build: 1
           })

    refute OSReleases.row_up_to_date?(%Portal.Sophos.Device{
             os_platform: "macOS",
             os_major_version: 95,
             os_minor_version: 5
           })

    assert OSReleases.row_up_to_date?(%Portal.Sophos.Device{
             os_platform: "windows",
             os_major_version: 10,
             os_minor_version: 0,
             os_build: 96100
           }) == nil
  end

  test "latest_android_bulletin/1 is this month once its first Monday has passed" do
    assert OSReleases.latest_android_bulletin(~D[2026-09-07]) == ~D[2026-09-01]
    assert OSReleases.latest_android_bulletin(~D[2026-09-06]) == ~D[2026-08-01]
    assert OSReleases.latest_android_bulletin(~D[2026-06-01]) == ~D[2026-06-01]
    assert OSReleases.latest_android_bulletin(~D[2026-01-03]) == ~D[2025-12-01]
  end
end
