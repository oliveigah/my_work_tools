defmodule MWTClientWeb.SandboxSettingsSizeTest do
  @moduledoc """
  The size and timing settings: what they suggest for this machine, the
  most they take, and that nothing is kept before the Runtime tab's Apply,
  which first lists each change by when it applies.
  """
  use MWTClientWeb.ConnCase, async: true

  import MWTClientWeb.RuntimeSettingsHelpers
  import Phoenix.LiveViewTest

  alias MWTClient.Sandbox
  alias MWTClient.Sandbox.Resources

  setup %{conn: conn} do
    host = Resources.host()

    conn
    |> sign_in()
    |> Map.merge(%{suggested: Resources.suggested(host), most: Resources.most(host)})
  end

  test "a new VM starts with what MWT suggests for this machine", %{
    username: username,
    suggested: suggested
  } do
    settings = Sandbox.snapshot(username).settings
    assert %{cpus: settings.cpus, memory_gib: settings.memory_gib} == suggested
  end

  test "every setting says what it is and when a change applies", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/tools/sandbox/settings")

    for field <- MWTClientWeb.SandboxLive.Settings.vm_fields() do
      assert has_element?(view, "#vm_#{field}-help")
    end

    assert has_element?(view, "#vm_cpus-help", "A change applies when the VM is recreated.")
    assert has_element?(view, "#vm_home_gib-help", "A change applies when the VM next starts.")
    assert has_element?(view, "#vm_hold_seconds-help", "A change applies to the next request.")
    assert has_element?(view, "#vm_log_body_kib-help", "A change applies to the next request.")
  end

  test "how much of each body the log keeps: 64 KiB at first, 0 to 1024", %{
    conn: conn,
    username: username
  } do
    assert Sandbox.snapshot(username).settings.log_body_kib == 64
    {:ok, view, _html} = live(conn, ~p"/tools/sandbox/settings")
    assert has_element?(view, "#vm_log_body_kib[value='64']")

    assert {:error, %{log_body_kib: _}} =
             Sandbox.update_settings(username, %{"log_body_kib" => "2048"})

    assert {:ok, %{log_body_kib: 0}} = Sandbox.update_settings(username, %{"log_body_kib" => "0"})
    assert MWTClient.Sandbox.Gate.body_limit(username) == 0
  end

  test "Use suggested fills the form, and only Apply keeps it", %{
    conn: conn,
    username: username,
    suggested: suggested
  } do
    {:ok, _} = Sandbox.update_settings(username, %{"cpus" => "1", "memory_gib" => "1"})
    {:ok, view, _html} = live(conn, ~p"/tools/sandbox/settings")

    assert has_element?(view, "#runtime-state", "Nothing to apply")
    assert has_element?(view, "#runtime-apply[disabled]")

    view |> element("#vm-use-suggested") |> render_click()
    assert has_element?(view, "#vm_cpus[value='#{suggested.cpus}']")
    assert has_element?(view, "#vm_memory_gib[value='#{suggested.memory_gib}']")
    assert has_element?(view, "#vm-on-suggestion")
    assert has_element?(view, "#runtime-state", "To apply: CPUs, Memory")
    assert Sandbox.snapshot(username).settings.cpus == 1

    apply_runtime(view)
    settings = Sandbox.snapshot(username).settings
    assert {settings.cpus, settings.memory_gib} == {suggested.cpus, suggested.memory_gib}
    assert has_element?(view, "#runtime-state", "Nothing to apply")
  end

  test "Apply lists each change by when it applies, and saves only once confirmed", %{
    conn: conn,
    username: username
  } do
    server = MWTClient.Vault.Store.whereis(Sandbox.Server, username)
    :sys.replace_state(server, &%{&1 | vm: %{&1.vm | exists?: true, status: :running}})
    before = Sandbox.snapshot(username).settings
    assert before.timeline_recording

    {:ok, view, _html} = live(conn, ~p"/tools/sandbox/settings")
    assert has_element?(view, "#timeline-recording[checked]")

    params = [
      vm: %{disk_gib: "99", home_gib: "17", hold_seconds: "240"},
      features: %{timeline_recording: "false"}
    ]

    view |> form("#runtime-form", params) |> render_submit()
    assert has_element?(view, "#runtime-review-title", "Apply 4 changes")
    assert has_element?(view, "#runtime-review-now", "At once")
    assert has_element?(view, "#runtime-review-now #runtime-review-hold_seconds", "180 → 240 s")

    assert has_element?(
             view,
             "#runtime-review-now #runtime-review-timeline_recording",
             "On → Off"
           )

    assert has_element?(view, "#runtime-review-next_start", "After a restart")
    assert has_element?(view, "#runtime-review-next_start #runtime-review-home_gib", "→ 17 GiB")
    assert has_element?(view, "#runtime-review-recreate", "After a recreate")
    assert has_element?(view, "#runtime-review-recreate #runtime-review-disk_gib", "→ 99 GiB")

    # Cancel keeps the changes in the form, unsaved.
    view |> element("#runtime-review-cancel") |> render_click()
    refute has_element?(view, "#runtime-review")
    assert has_element?(view, "#runtime-state", "To apply: Root disk, Home disk, Approval wait")
    assert Sandbox.snapshot(username).settings == before

    apply_runtime(view)
    settings = Sandbox.snapshot(username).settings
    assert {settings.disk_gib, settings.home_gib, settings.hold_seconds} == {99, 17, 240}
    refute settings.timeline_recording
    assert has_element?(view, "#notices", "Recreate the VM to apply Root disk and Home disk.")
    assert has_element?(view, "#runtime-state", "Nothing to apply")
  end

  test "the meters follow what you type, and warn past the suggestion", %{
    conn: conn,
    suggested: suggested,
    most: most
  } do
    {:ok, view, _html} = live(conn, ~p"/tools/sandbox/settings")
    host = Resources.host()

    view |> form("#runtime-form", vm: %{cpus: "1"}) |> render_change()
    assert has_element?(view, "#vm-cpus-share-left", "#{host.cores - 1}")
    refute has_element?(view, "#vm-cpus-share-over")

    if most.cpus > suggested.cpus do
      view |> form("#runtime-form", vm: %{cpus: "#{most.cpus}"}) |> render_change()
      assert has_element?(view, "#vm-cpus-share-over")
    end
  end

  test "more than this machine can give is refused", %{
    conn: conn,
    username: username,
    most: most
  } do
    {:ok, view, _html} = live(conn, ~p"/tools/sandbox/settings")
    before = Sandbox.snapshot(username).settings

    view
    |> form("#runtime-form", vm: %{memory_gib: "#{most.memory_gib + 1}"})
    |> render_submit()

    refute has_element?(view, "#runtime-review")

    assert has_element?(
             view,
             "#vm_memory_gib-error",
             "Enter a whole number from 1 to #{most.memory_gib}."
           )

    assert Sandbox.snapshot(username).settings.memory_gib == before.memory_gib
  end
end
