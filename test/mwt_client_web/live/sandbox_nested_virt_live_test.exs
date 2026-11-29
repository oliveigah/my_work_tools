defmodule MWTClientWeb.SandboxNestedVirtLiveTest do
  # Not async: one test points MWT at a machine that doesn't allow nesting,
  # through the application env.
  use MWTClientWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias MWTClient.NestedVirtHelpers
  alias MWTClient.Sandbox
  alias MWTClient.Sandbox.NestedVirt

  setup %{conn: conn} do
    sign_in(conn)
  end

  test "VMs inside the VM: off until turned on, after a warning", %{
    conn: conn,
    username: username
  } do
    server = MWTClient.Vault.Store.whereis(Sandbox.Server, username)
    :sys.replace_state(server, &%{&1 | vm: %{&1.vm | exists?: true}})
    {:ok, view, _html} = live(conn, ~p"/tools/sandbox/settings")

    assert has_element?(view, "#nested-virt:not([checked])")
    assert has_element?(view, "#nested-virt-host", "This machine allows it.")
    assert has_element?(view, "#runtime-state", "Nothing to apply")
    assert has_element?(view, "#runtime-apply[disabled]")

    view |> form("#runtime-form", features: %{nested_virt: "true"}) |> render_change()
    assert has_element?(view, "#runtime-state", "To apply: VMs inside the VM")
    refute has_element?(view, "#runtime-apply[disabled]")
    refute Sandbox.snapshot(username).settings.nested_virt

    # Apply first says it waits for a recreate, and what it exposes.
    view |> form("#runtime-form", features: %{nested_virt: "true"}) |> render_submit()
    assert has_element?(view, "#runtime-review-recreate", "After a recreate")
    assert has_element?(view, "#runtime-review-nested_virt", "Off → On")
    assert has_element?(view, "#runtime-review-nested-warning", "escapes")
    refute Sandbox.snapshot(username).settings.nested_virt

    view |> element("#runtime-review-apply") |> render_click()
    assert has_element?(view, "#notices", "Recreate the VM to apply VMs inside the VM.")
    assert has_element?(view, "#nested-virt[checked]")
    assert Sandbox.snapshot(username).settings.nested_virt

    # Turning it off warns of nothing.
    view |> form("#runtime-form", features: %{nested_virt: "false"}) |> render_submit()
    assert has_element?(view, "#runtime-review-nested_virt", "On → Off")
    refute has_element?(view, "#runtime-review-nested-warning")
    view |> element("#runtime-review-apply") |> render_click()
    refute Sandbox.snapshot(username).settings.nested_virt
  end

  test "where this machine doesn't allow it, there is no On, only how to allow it", %{
    conn: conn,
    username: username
  } do
    root = Path.join(System.tmp_dir!(), "nested-virt-live-#{System.unique_integer([:positive])}")
    saved = Application.get_env(:mwt_client, NestedVirt)

    on_exit(fn ->
      Application.put_env(:mwt_client, NestedVirt, saved)
      File.rm_rf!(root)
    end)

    Application.put_env(:mwt_client, NestedVirt, root: NestedVirtHelpers.fake_host!(root, :off))

    {:ok, view, _html} = live(conn, ~p"/tools/sandbox/settings")

    refute has_element?(view, "#nested-virt")
    assert has_element?(view, "#nested-virt-host", "loaded without nesting")
    assert has_element?(view, "#nested-virt-enable", "options kvm_amd nested=1")

    # A VM that has it on can still turn it off.
    assert {:ok, _} = Sandbox.update_settings(username, %{"nested_virt" => "true"})
    {:ok, view, _html} = live(conn, ~p"/tools/sandbox/settings")
    assert has_element?(view, "#nested-virt")
  end
end
