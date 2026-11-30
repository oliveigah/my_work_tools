defmodule MWTClient.Sandbox.BootErrorsTest do
  @moduledoc """
  What a VM's boot couldn't do, after the VM itself started: its RAM not
  grown, the boot script failing or cut short. The VM runs on with the
  rest, and its page says what failed.
  """
  use ExUnit.Case, async: true

  alias MWTClient.Sandbox.{FolderSync, Server}
  alias MWTClient.Sandbox.Server.Machine
  alias MWTClient.Vault.Store

  setup do
    context = MWTClient.VaultHelpers.unlocked_identity("boot-errors")
    Map.put(context, :pid, GenServer.whereis(Store.via(Server, context.username)))
  end

  # A start whose boot did `changes`, the rest of it fine. Its image was
  # checked already, so no check starts.
  defp started(context, changes, known \\ nil) do
    state = %{:sys.get_state(context.pid) | memory_copy: known}

    state = %{
      state
      | vm: %{state.vm | status: :stopped, busy: "Starting…"},
        vm_record: %{id: "vm-test", copied: true, image_check: :intact}
    }

    booted =
      Map.merge(
        %{
          resized: {:ok, ""},
          inbox: FolderSync.new("/mnt/mwt", "vm-test"),
          moved: :none,
          seed: nil,
          script: {:ok, ""}
        },
        changes
      )

    Machine.finished(state, {:vm, :start}, {:ok, "", booted})
  end

  test "a boot that did everything leaves no error", context do
    state = started(context, %{})
    assert state.vm.status == :running
    assert state.vm.busy == nil
    assert state.vm.error == nil
  end

  test "RAM that didn't grow and a boot script that failed are the VM's error; it runs on",
       context do
    state =
      started(context, %{
        resized: {:error, "msb modify: virtio-mem refused"},
        script:
          {:error, "mwt-boot: could not add MWT's tools to Claude Code: it didn't answer in 15 s"}
      })

    assert state.vm.status == :running
    assert state.vm.busy == nil
    assert state.vm.error =~ "Growing the VM's RAM to what the settings give it failed"
    assert state.vm.error =~ "virtio-mem refused"
    assert state.vm.error =~ "The VM's boot script failed: mwt-boot: could not add MWT's tools"
  end

  test "a boot that started the VM's memory empty says where MWT's copy went; the next copy compares every file",
       context do
    known = %{brought: %{"memory/LOG.txt" => {320, 1}}, status: nil}
    aside = "/home/me/mwt-vm/optmem.before-20261130T000000"
    state = started(context, %{emptied: {:ok, aside}}, known)

    assert state.vm.error == nil
    assert state.memory_copy.brought == %{}

    assert Enum.any?(
             state.recent_events,
             &(&1.summary ==
                 "The VM's memory started empty: what it remembered is set aside in the VM, and MWT's copy in #{aside}")
           )

    state = started(context, %{emptied: {:error, "Starting the VM's memory empty failed: no"}})
    assert state.vm.error == "Starting the VM's memory empty failed: no"
  end

  test "a boot script msb cut short says so", context do
    state = started(context, %{script: {:error, "msb exec took longer than 60 s"}})
    assert state.vm.error == "The VM's boot script failed: msb exec took longer than 60 s"
  end
end
