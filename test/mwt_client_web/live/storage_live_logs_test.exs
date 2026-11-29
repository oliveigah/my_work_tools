defmodule MWTClientWeb.StorageLiveLogsTest do
  # The log and its settings are the app's, not an identity's: changing
  # them changes them for every test running at the time.
  use MWTClientWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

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

  test "clearing the log asks first", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/storage")

    view |> element("#log-clear") |> render_click()
    assert has_element?(view, "#confirm-log-clear")

    view |> element("#confirm-log-clear-yes") |> render_click()
    refute has_element?(view, "#confirm-log-clear")
    assert [%{name: "mwt.log"}] = LogFile.files()
  end
end
