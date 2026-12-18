defmodule Portal.OSReleases do
  @moduledoc """
  Answers whether a device runs a current, supported operating system release.

  Android is judged differently: its monthly security bulletin is what keeps a
  device safe, not the platform version, so an Android device is current only
  on the patch level of the latest bulletin. Google publishes the bulletin on
  the first Monday of each month, so until then the previous month's is the
  latest.

  The releases live in the `os_releases` table, refreshed daily by
  `Portal.OSReleases.Sync`, and are cached on every node by `Portal.TableCache`
  so a posture evaluation reads the database only after the table changes.
  """

  alias __MODULE__.Database
  alias Portal.{Defender, Intune, Iru, OSRelease, Santa, SentinelOne, Sophos, TableCache}
  alias Portal.Policies.Postures

  @cache __MODULE__.Cache

  def child_spec(_opts), do: TableCache.child_spec(name: @cache, table: "os_releases")

  @doc "Replaces one operating system's release lines with a freshly fetched set."
  @spec replace(OSRelease.os(), [map()]) :: {non_neg_integer(), nil}
  def replace(os, rows), do: Database.replace(os, rows)

  @doc """
  Whether a provider row describes a device on the newest release of a
  supported line. `nil` when the row carries no OS version this can judge.
  """
  @spec row_up_to_date?(struct(), Date.t()) :: boolean() | nil
  def row_up_to_date?(row, today \\ Date.utc_today()) when is_struct(row) do
    case os_and_version(row) do
      {:android, %Date{} = patch_level} ->
        Date.compare(patch_level, latest_android_bulletin(today)) != :lt

      {os, version} when is_binary(version) ->
        up_to_date?(os, version)

      _unknown ->
        nil
    end
  end

  @spec up_to_date?(OSRelease.os(), String.t()) :: boolean() | nil
  def up_to_date?(os, version) do
    segments = Postures.parse_version(version)

    with line when is_binary(line) <- line_for(os, segments),
         {:ok, release} <- Map.fetch(releases(), {os, line}) do
      release.supported and
        Postures.compare_versions(segments, Postures.parse_version(release.latest_version)) != :lt
    else
      :error -> false
      nil -> nil
    end
  end

  @doc "The first day of the month whose Android security bulletin is the latest published on `today`."
  @spec latest_android_bulletin(Date.t()) :: Date.t()
  def latest_android_bulletin(today) do
    this_month = Date.beginning_of_month(today)
    first_monday = Date.add(this_month, rem(8 - Date.day_of_week(this_month), 7))

    if Date.compare(today, first_monday) == :lt do
      this_month |> Date.add(-1) |> Date.beginning_of_month()
    else
      this_month
    end
  end

  @doc "The release line a version belongs to, in the form the feeds are stored under."
  @spec line_for(OSRelease.os(), [non_neg_integer()]) :: String.t() | nil
  def line_for(:windows, [10, 0, build | _rest]), do: "10.0.#{build}"
  def line_for(:linux, [major, minor | _rest]), do: "#{major}.#{minor}"
  def line_for(os, [major | _rest]) when os in [:macos, :ios], do: Integer.to_string(major)
  def line_for(_os, _segments), do: nil

  defp releases, do: TableCache.get(@cache, &load/0)

  defp load, do: Map.new(Database.list(), &{{&1.os, &1.line}, &1})

  defp os_and_version(
         %Intune.Device{operating_system: os, android_security_patch_level: patch_level} = row
       ) do
    case apple_or_other(os) do
      :android -> {:android, patch_level}
      other -> {other, row.os_version}
    end
  end

  defp os_and_version(%Iru.Device{os_name: os, os_version: version}),
    do: {apple_or_other(os), version}

  defp os_and_version(%Defender.Device{os_platform: "macOS", version: version}),
    do: {:macos, version}

  defp os_and_version(%Santa.Device{os_version: version}), do: {:macos, version}

  defp os_and_version(%SentinelOne.Device{os_type: "macos", os_revision: version}),
    do: {:macos, version}

  # SentinelOne reports a Windows build only sometimes; a marketing name such as
  # 24H2 cannot be placed on a line.
  defp os_and_version(%SentinelOne.Device{
         os_type: "windows",
         os_revision: "10.0." <> _rest = version
       }),
       do: {:windows, version}

  # Sophos reports a Windows build without its update revision, which is what
  # tells the releases of one line apart, so only macOS can be judged.
  defp os_and_version(%Sophos.Device{os_platform: "macOS", os_major_version: major} = row)
       when is_integer(major) do
    version =
      [major, row.os_minor_version, row.os_build] |> Enum.reject(&is_nil/1) |> Enum.join(".")

    {:macos, version}
  end

  defp os_and_version(_row), do: nil

  defp apple_or_other(nil), do: nil

  defp apple_or_other(name) do
    case String.downcase(name) do
      "windows" -> :windows
      "macos" -> :macos
      "ios" -> :ios
      "ipados" -> :ios
      "android" -> :android
      _other -> nil
    end
  end

  defmodule Database do
    import Ecto.Query
    alias Portal.{OSRelease, Safe}

    def list do
      OSRelease
      |> Safe.unscoped()
      |> Safe.all()
    end

    # Replaces one operating system's lines with the fetched set; a line that
    # left the feed is gone, which the lookup reads as unsupported.
    def replace(os, rows) do
      lines = Enum.map(rows, & &1.line)

      from(r in OSRelease, where: r.os == ^os and r.line not in ^lines)
      |> Safe.unscoped()
      |> Safe.delete_all()

      Safe.unscoped()
      |> Safe.insert_all(OSRelease, rows,
        on_conflict: {:replace, ~w[latest_version supported fetched_at updated_at]a},
        conflict_target: [:os, :line]
      )
    end
  end
end
