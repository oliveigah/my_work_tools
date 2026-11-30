defmodule MWTClient.Sandbox.MemoryTransferTest do
  use ExUnit.Case, async: true

  import MWTClient.VaultHelpers

  alias MWTClient.Sandbox.{MemoryTransfer, Workspace}

  setup do
    unlocked_identity()
  end

  defp record(id, text), do: String.pad_trailing("##{id} 2026-11-29 #{text}", 319) <> "\n"

  defp copy_of(username, files) do
    {:ok, root} = Workspace.ensure(username)

    for {path, data} <- files do
      full = Path.join(Workspace.memory(root), path)
      File.mkdir_p!(Path.dirname(full))
      File.write!(full, data)
    end

    root
  end

  test "an export carries MWT's copy of the VM's memory, and an import brings it to a new machine",
       %{username: username} do
    files = %{
      "memory/LOG.txt" => record(0, "first") <> record(1, "second"),
      "memory/TREE/2" => "both\n",
      "memory.before-20261121T221922/LOG.txt" => record(0, "older")
    }

    copy_of(username, files)
    assert {:ok, %{files: ^files} = data} = MemoryTransfer.export(username)
    assert {:ok, prepared} = MemoryTransfer.prepare(1, data)
    assert MemoryTransfer.describe(prepared) == "2 memories"

    %{username: other} = unlocked_identity()
    assert {:ok, %{files: empty}} = MemoryTransfer.export(other)
    assert MemoryTransfer.describe(empty) == "No memory"

    assert :ok = MemoryTransfer.merge(other, prepared)
    assert {:ok, %{files: ^files}} = MemoryTransfer.export(other)
    # Twice changes nothing.
    assert :ok = MemoryTransfer.merge(other, prepared)
    {:ok, root} = Workspace.locate(other)
    assert Path.wildcard(Path.join(root, "optmem.*")) == []
  end

  test "a file that isn't OptMem's is refused before anything changes" do
    assert {:error, _} = MemoryTransfer.prepare(1, %{files: %{"../.bashrc" => "x"}})
    assert {:error, _} = MemoryTransfer.prepare(1, %{files: %{"memory/LOG.txt" => 1}})
    assert {:error, _} = MemoryTransfer.prepare(1, %{other: true})

    # Names the copy once took: none is OptMem's.
    for path <- ["mise.toml", "docs/run.desktop", "memory/report.pdf", "memory/TREE/x"],
        do: assert({:error, _} = MemoryTransfer.prepare(1, %{files: %{path => "x"}}), path)
  end

  test "an export never carries a copy its own import would refuse; it says why instead",
       %{username: username} do
    root = copy_of(username, %{"memory/LOG.txt" => record(0, "first")})

    # Past 2 GiB, as a copy made before MWT held it there could be: sparse,
    # so it takes no room, and never read.
    path = Path.join(Workspace.memory(root), "memory.before-20261120T000000/LOG.txt")
    File.mkdir_p!(Path.dirname(path))
    {:ok, file} = :file.open(path, [:write, :raw, :binary])
    {:ok, _at} = :file.position(file, 2 ** 31)
    :ok = :file.write(file, "x")
    :ok = :file.close(file)

    assert {:error, message} = MemoryTransfer.export(username)
    assert message =~ "holds more than 2 GiB, more than an import takes"
    assert message =~ Workspace.memory(root)

    out = Path.join(root, "out.mwtexport")

    assert {:error, {:export_failed, "The VM's memory", ^message}} =
             MWTClient.Transfer.export(username, out, participants: [MemoryTransfer])

    refute File.exists?(out)
  end

  test "replacing sets the copy aside whole, and undoing an import into none leaves none",
       %{username: username} do
    root = copy_of(username, %{"memory/LOG.txt" => record(0, "mine")})
    theirs = %{"memory/LOG.txt" => record(0, "theirs")}

    assert :ok = MemoryTransfer.replace(username, theirs)
    assert {:ok, %{files: ^theirs}} = MemoryTransfer.export(username)
    assert [aside] = Path.wildcard(Path.join(root, "optmem.before-*"))
    assert File.read!(Path.join(aside, "memory/LOG.txt")) =~ "mine"

    %{username: fresh} = unlocked_identity()
    assert :ok = MemoryTransfer.replace(fresh, %{})
    assert Workspace.locate(fresh) == :none
  end
end
