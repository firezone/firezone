defmodule Portal.Repo.Migrations.AddCursorAtToLogSinkCursors do
  use Ecto.Migration

  def change do
    alter table(:log_sink_cursors) do
      add(:cursor_at, :timestamptz)
    end
  end
end
