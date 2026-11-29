defmodule MWTClientWeb.SandboxOptMemLiveTest do
  use MWTClientWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias MWTClient.Sandbox
  alias MWTClient.Sandbox.Memory

  setup %{conn: conn} do
    sign_in(conn)
  end

  test "agent memory is a feature: on, MWT's own OptMem at its commit; off, none in the VM", %{
    conn: conn,
    username: username
  } do
    {:ok, view, _html} = live(conn, ~p"/tools/sandbox/settings")
    inbox = Sandbox.snapshot(username).inbox
    revision = Memory.pin()["REVISION"]

    assert has_element?(view, "#settings-optmem", "Agent memory: OptMem")
    assert has_element?(view, "#optmem option[value=true][selected]")
    assert has_element?(view, "#settings-optmem-commit", String.slice(revision, 0, 7))

    assert has_element?(
             view,
             ~s(#settings-optmem-commit[href="https://github.com/VictorTaelin/OptMem/commit/#{revision}"])
           )

    assert File.read!(Path.join(inbox, "bin/memo")) == File.read!(Memory.vm_memo())

    view |> form("#features-form", features: %{optmem: "false"}) |> render_submit()

    assert has_element?(view, "#notices", "Agent memory reaches agents at the VM's next start.")
    refute Sandbox.snapshot(username).settings.optmem
    refute File.exists?(Path.join(inbox, "bin/memo"))
    refute File.read!(Path.join(inbox, "agents-block.md")) =~ "OptMem"

    view |> form("#features-form", features: %{optmem: "true"}) |> render_submit()
    assert Sandbox.snapshot(username).settings.optmem
    assert File.read!(Path.join(inbox, "bin/memo")) == File.read!(Memory.vm_memo())
    assert File.read!(Path.join(inbox, "agents-block.md")) =~ "## Memory"
  end
end
