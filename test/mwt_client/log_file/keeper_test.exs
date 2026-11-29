defmodule MWTClient.LogFile.KeeperTest do
  use ExUnit.Case, async: true

  alias MWTClient.LogFile.Keeper

  @mb 1_048_576
  @now ~U[2026-11-29 12:00:00Z]

  defp file(archive, bytes, days_ago) do
    name = if archive, do: "mwt.log.#{archive}.gz", else: "mwt.log"

    %{
      name: name,
      path: "/logs/" <> name,
      bytes: bytes,
      at: DateTime.add(@now, -days_ago * 86_400),
      archive: archive
    }
  end

  defp settings(days, mb), do: %{level: "info", days: days, mb: mb}

  test "archives past the age limit go" do
    files = [file(nil, 100, 0), file(0, 100, 1), file(1, 100, 10), file(2, 100, 40)]
    plan = Keeper.plan(files, settings(30, 50), @now, @now)

    assert Enum.map(plan.remove, & &1.archive) == [2]
    refute plan.rotate
  end

  test "the oldest archives go while the log takes more than its room" do
    files = [file(nil, 3 * @mb, 0), file(0, 2 * @mb, 1), file(1, 2 * @mb, 2), file(2, 2 * @mb, 3)]
    plan = Keeper.plan(files, settings(nil, 6), @now, @now)

    # 3 MB written now leave room for one archive of 2 MB.
    assert Enum.map(plan.remove, & &1.archive) == [2, 1]
  end

  test "with an age limit, the file being written is archived once its first line is a day old" do
    files = [file(nil, 100, 0)]

    assert Keeper.plan(files, settings(30, 50), @now, DateTime.add(@now, -2 * 86_400)).rotate
    refute Keeper.plan(files, settings(30, 50), @now, DateTime.add(@now, -3600)).rotate
    refute Keeper.plan(files, settings(nil, 50), @now, DateTime.add(@now, -2 * 86_400)).rotate
    refute Keeper.plan(files, settings(30, 50), @now, nil).rotate
  end
end
