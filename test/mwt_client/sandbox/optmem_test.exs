defmodule MWTClient.Sandbox.OptMemTest do
  @moduledoc """
  The memory agents in the VM keep, OptMem: MWT's own copy of its `memo`,
  pinned to a commit, and the feature that gives it to them.
  """
  use ExUnit.Case, async: true

  alias MWTClient.Sandbox.{CertificateAuthority, Inbox, Instructions, Memory, Settings}

  test "the VM's memo is the file the pin names, by its digest, whatever this machine has" do
    pin = Memory.pin()
    assert pin["REPOSITORY"] == "https://github.com/VictorTaelin/OptMem"
    assert pin["REVISION"] =~ ~r/\A[0-9a-f]{40}\z/

    memo = File.read!(Memory.vm_memo())
    assert :crypto.hash(:sha256, memo) |> Base.encode16(case: :lower) == pin["MEMO_SHA256"]
    assert String.starts_with?(memo, "#!/usr/bin/env python3")
    assert Bitwise.band(File.stat!(Memory.vm_memo()).mode, 0o111) != 0

    # Vendored in the repository, beside what it ships with: not this
    # machine's ~/.optmem.
    refute Memory.vm_memo() == Memory.host_memo()
    assert String.ends_with?(Memory.vm_memo(), "priv/optmem/memo")
  end

  test "on, the VM gets MWT's memo and agents are told how to keep their memory; off, neither" do
    dir = Path.join(System.tmp_dir!(), "optmem-inbox-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    ca = CertificateAuthority.new() |> Map.fetch!(:cert) |> CertificateAuthority.pem()

    :ok = Inbox.write(dir, [], ca)
    assert File.read!(Path.join(dir, "bin/memo")) == File.read!(Memory.vm_memo())
    assert File.read!(Path.join(dir, "agents-block.md")) =~ "## Memory\n\nYour memory is OptMem."
    assert File.read!(Path.join(dir, "AGENTS.md")) =~ "~/.optmem/memo wake"

    # Room in the VM's memories for the mark they get when they join yours.
    assert File.read!(Path.join(dir, "optmem-entry-chars")) == "#{Memory.vm_limit()}\n"

    :ok = Inbox.write(dir, [], ca, optmem: false)
    refute File.exists?(Path.join(dir, "bin/memo"))
    refute File.exists?(Path.join(dir, "optmem-entry-chars"))
    refute File.read!(Path.join(dir, "agents-block.md")) =~ "OptMem"
    refute File.read!(Path.join(dir, "AGENTS.md")) =~ "memo"
  end

  test "the instructions are the same as before the memory had a file of its own" do
    agents = File.read!(Path.join([:code.priv_dir(:mwt_client), "sandbox", "agents.md"]))
    memory = File.read!(Path.join([:code.priv_dir(:mwt_client), "sandbox", "memory.md"]))

    assert Instructions.text() == agents <> "\n" <> memory
    assert Instructions.text(optmem: false) == agents
    assert String.starts_with?(memory, "## Memory\n")

    # The user's way of working still comes last.
    assert Instructions.text(way_of_working: "Short.") =~
             ~r/## Memory.*## The user's way of working/s
  end

  test "it is a feature, on unless turned off" do
    assert Settings.optmem?(%Settings{})
    # Settings kept before it existed.
    assert Settings.optmem?(Map.delete(%Settings{}, :optmem))

    assert {:ok, %Settings{optmem: false} = off} =
             Settings.cast(%Settings{}, %{"optmem" => "false"})

    refute Settings.optmem?(off)
    assert {:ok, %Settings{optmem: true}} = Settings.cast(off, %{"optmem" => "true"})
    assert {:error, %{optmem: _}} = Settings.cast(%Settings{}, %{"optmem" => "maybe"})
  end
end
