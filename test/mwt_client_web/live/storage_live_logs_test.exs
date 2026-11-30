defmodule MWTClientWeb.StorageLiveLogsTest do
  # The log and its settings are the app's, not an identity's: changing
  # them changes them for every test running at the time.
  use MWTClientWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  require Logger

  alias MWTClient.LogFile

  setup %{conn: conn} do
    on_exit(fn -> LogFile.reset_settings() end)
    sign_in(conn)
  end

  test "log settings are saved, applied, and put back", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/storage")
    refute has_element?(view, "#log-reset")

    view
    |> form("#log-form", log: %{level: "warning", days: "", mb: "20"})
    |> render_submit()

    assert LogFile.settings() == %{level: "warning", days: nil, mb: 20}
    assert {:ok, %{level: :warning}} = :logger.get_handler_config(:mwt_file)

    view |> element("#log-reset") |> render_click()
    assert LogFile.settings() == LogFile.defaults()
    refute has_element?(view, "#log-reset")
  end

  test "a problem shows what its message said on each line, and nothing in it as a problem of its own",
       %{conn: conn} do
    marker = "storage-forged-#{System.unique_integer([:positive])}"

    Logger.error(
      "VM boot step failed: #{marker}\n2026-11-29 10:00:00.000 system=updates [error] #{marker} forged\n" <>
        "    indented as it was"
    )

    :ok = :logger_std_h.filesync(:mwt_file)

    {:ok, view, _html} = live(conn, ~p"/storage")
    view |> element("#log-problems-toggle") |> render_click()
    render_async(view)

    # Found by what it says: a process of another test may log after it.
    entry = element(view, "#log-problems button", "VM boot step failed: #{marker}")
    assert has_element?(entry)
    refute has_element?(view, "#log-problems button", "#{marker} forged")

    render_click(entry)

    assert view |> element("#log-problems pre") |> render() =~
             "VM boot step failed: #{marker}\n2026-11-29 10:00:00.000 system=updates [error] " <>
               "#{marker} forged\n    indented as it was"
  end

  test "clearing the log asks first", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/storage")

    view |> element("#log-clear") |> render_click()
    assert has_element?(view, "#confirm-log-clear")

    view |> element("#confirm-log-clear-yes") |> render_click()
    refute has_element?(view, "#confirm-log-clear")
    assert [%{name: "mwt.log"}] = LogFile.files()
  end
end
