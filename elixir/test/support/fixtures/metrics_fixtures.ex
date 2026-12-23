defmodule Portal.MetricsFixtures do
  @moduledoc """
  Test helpers for creating metrics rules.
  """

  def metrics_rule_fixture(attrs \\ %{}) do
    %Portal.MetricsRule{}
    |> Ecto.Changeset.cast(Enum.into(attrs, %{patterns: ["*"]}), [
      :match,
      :patterns,
      :export_interval_secs,
      :expires_at,
      :label_devices
    ])
    |> Portal.MetricsRule.changeset()
    |> Portal.Repo.insert!()
  end
end
