defmodule MWTClient.Storage.Migrations.LibraryHandoffSearchVersion do
  @moduledoc """
  `library.db`, version 5: which version of the code wrote each handoff's
  search text (`MWTClient.Sandbox.HandoffRecords`). What a handoff is
  searched by changes with the code, and a handoff kept before is written
  again only when it changes: the sandbox writes again, once, every
  search text older than the code's. Those kept before this have 0.
  """

  use Ecto.Migration

  def up do
    execute("ALTER TABLE handoff_records ADD COLUMN search_version INTEGER NOT NULL DEFAULT 0")
  end

  def down do
    execute("ALTER TABLE handoff_records DROP COLUMN search_version")
  end
end
