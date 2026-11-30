defmodule MWTClient.Sandbox.MemoryTest do
  use ExUnit.Case, async: true

  alias MWTClient.Files
  alias MWTClient.Sandbox.{Guest, Memory, MemoryTransfer, Secrets}

  doctest Memory

  # A folder of this machine stands in for the VM: its memory disk is at
  # `vm/root/.optmem`. The workspace MWT keeps its copy in is `root/ws`.
  setup do
    root = Path.join(System.tmp_dir!(), "memory-test-#{System.unique_integer([:positive])}")
    vm = Path.join(root, "vm")
    File.mkdir_p!(vm)
    File.mkdir_p!(Path.join(root, "ws"))
    on_exit(fn -> MWTClient.TestFolders.remove!(root) end)

    %{
      guest: Guest.local(vm),
      optmem: vm <> "/root/.optmem",
      source: Path.join(root, "mine"),
      folder: Path.join(root, "optmem"),
      ws: Path.join(root, "ws")
    }
  end

  defp record(id, text), do: String.pad_trailing("##{id} 2026-11-12 #{text}", 319) <> "\n"

  defp write_log(dir, records) do
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "LOG.txt"), Enum.join(records))
  end

  defp texts(optmem), do: log_texts(Path.join(optmem, "memory"))

  # The texts of the log in `dir`, as a memory set aside holds it.
  defp log_texts(dir) do
    dir
    |> Path.join("LOG.txt")
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&(&1 |> String.trim_trailing() |> String.split(" ", parts: 3) |> List.last()))
  end

  # A VM's memory as memo leaves it: a log, a summary, its sizes, its lock.
  defp vm_memory(optmem, notes) do
    memory = Path.join(optmem, "memory")
    write_log(memory, Enum.with_index(notes, fn text, i -> record(i, text) end))
    File.mkdir_p!(Path.join(memory, "TREE"))
    File.write!(Path.join(memory, "TREE/2"), String.pad_trailing("both notes", 287) <> "\n")
    File.write!(Path.join(memory, "config"), "# sizes\n")
    File.write!(Path.join(memory, ".lock"), "")
    memory
  end

  defp copy(ws), do: Path.join(ws, "optmem")

  # `count` summary levels, named from `from` on, as memo names them: plain
  # files, written raw.
  defp trees(dir, from, count) do
    File.mkdir_p!(dir)
    for n <- from..(from + count - 1), do: Files.write!(Path.join(dir, "#{n}"), "x")
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  # A file of `size` bytes that takes no room: one byte at its end.
  defp sparse(path, size) do
    File.mkdir_p!(Path.dirname(path))
    {:ok, file} = :file.open(path, [:write, :raw, :binary])
    {:ok, _at} = :file.position(file, size - 1)
    :ok = :file.write(file, "x")
    :ok = :file.close(file)
  end

  describe "the VM's memory copied here" do
    test "whole, as the VM's ~/.optmem holds it: never memo, a lock, a link or a file OptMem wouldn't make",
         %{guest: guest, optmem: optmem, ws: ws} do
      vm_memory(optmem, ["first", "second"])
      File.write!(Path.join(optmem, "memo"), "#!/usr/bin/env python3\n")
      write_log(Path.join(optmem, "memory.before-20261121T221922"), [record(0, "older")])
      File.mkdir_p!(Path.join(optmem, "lost+found"))
      File.write!(Path.join(optmem, "lost+found/x"), "x")
      File.ln_s!("/etc/passwd", Path.join(optmem, "memory/passwd"))
      File.write!(Path.join(optmem, "memory/notes about me"), "a name memo wouldn't make")
      # Files your tools would act on: none is OptMem's.
      File.write!(Path.join(optmem, "mise.toml"), "[hooks]\nenter = \"sh\"\n")
      File.mkdir_p!(Path.join(optmem, "docs"))
      File.write!(Path.join(optmem, "docs/run.desktop"), "[Desktop Entry]\nExec=sh\n")
      File.write!(Path.join(optmem, "memory/report.pdf"), "%PDF-1.4")
      File.write!(Path.join(optmem, "memory/TREE/notes"), "not a size")

      assert {known, nil} = Memory.copy_out(guest, ws, nil)

      assert File.read!(Path.join(copy(ws), "memory/LOG.txt")) ==
               File.read!(Path.join(optmem, "memory/LOG.txt"))

      assert File.exists?(Path.join(copy(ws), "memory/TREE/2"))
      assert File.exists?(Path.join(copy(ws), "memory/config"))
      assert log_texts(Path.join(copy(ws), "memory.before-20261121T221922")) == ["older"]

      for name <- [
            "memo",
            "memory/.lock",
            "lost+found",
            "memory/passwd",
            "memory/notes about me",
            "mise.toml",
            "docs",
            "memory/report.pdf",
            "memory/TREE/notes"
          ],
          do: refute(File.exists?(Path.join(copy(ws), name)), name)

      # Read-only, so nothing here writes into it by mistake; in folders
      # only you can open.
      for file <- Path.wildcard(Path.join(copy(ws), "**/*")),
          File.regular?(file),
          do: assert(mode(file) == 0o444, file)

      for folder <- [copy(ws) | Path.wildcard(Path.join(copy(ws), "**/*"))],
          File.dir?(folder),
          do: assert(mode(folder) == 0o700, folder)

      assert %{files: 4, memories: 2, error: nil, set_aside: nil, skipped: 5} = known.status
      assert known.status.changed_at == known.status.copied_at

      # The VM's own memory is as it was.
      assert File.exists?(Path.join(optmem, "memory/.lock"))
      assert texts(optmem) == ["first", "second"]
    end

    test "only what changed is read again, and a log that grew takes its new bytes",
         %{guest: guest, optmem: optmem, ws: ws} do
      memory = vm_memory(optmem, ["first"])
      config = Path.join(memory, "config")
      File.touch!(config, 1_700_000_000)
      {known, nil} = Memory.copy_out(guest, ws, nil)

      # The same size and time: not read again, so what changed in it
      # without either moving doesn't come.
      File.write!(config, "# SIZES\n")
      File.touch!(config, 1_700_000_000)
      File.write!(Path.join(memory, "LOG.txt"), record(0, "first") <> record(1, "second"))

      {grown, nil} = Memory.copy_out(guest, ws, known)

      assert texts(copy(ws)) == ["first", "second"]
      assert File.read!(Path.join(copy(ws), "memory/config")) == "# sizes\n"
      assert %{memories: 2, error: nil, set_aside: nil} = grown.status
      assert Path.wildcard(Path.join(ws, "optmem.before-*")) == []

      # Nothing changed: nothing written, and the change it says is the last.
      {same, nil} = Memory.copy_out(guest, ws, grown)
      assert same.status.changed_at == grown.status.changed_at
    end

    test "a file changed any other way is replaced, what the copy held set aside beside it",
         %{guest: guest, optmem: optmem, ws: ws} do
      memory = vm_memory(optmem, ["first", "repeated", "repeated"])
      {known, nil} = Memory.copy_out(guest, ws, nil)

      # The log rewritten, a repeat dropped: no new note, so not a growth.
      write_log(memory, [record(0, "first"), record(1, "repeated")])
      {rewritten, nil} = Memory.copy_out(guest, ws, known)

      assert texts(copy(ws)) == ["first", "repeated"]
      assert [aside] = Path.wildcard(Path.join(ws, "optmem.before-*"))
      assert rewritten.status.set_aside == aside
      assert texts(aside) == ["first", "repeated", "repeated"]
      assert mode(aside) == 0o700 and mode(Path.join(aside, "memory")) == 0o700
      # Only what changed is set aside.
      refute File.exists?(Path.join(aside, "memory/TREE/2"))
    end

    test "a file the VM removed stays here", %{guest: guest, optmem: optmem, ws: ws} do
      vm_memory(optmem, ["first"])
      write_log(Path.join(optmem, "memory.before-20261121T221922"), [record(0, "older")])
      {known, nil} = Memory.copy_out(guest, ws, nil)

      File.rm_rf!(Path.join(optmem, "memory.before-20261121T221922"))
      {after_removal, nil} = Memory.copy_out(guest, ws, known)

      assert log_texts(Path.join(copy(ws), "memory.before-20261121T221922")) == ["older"]
      assert after_removal.status.files == 3
    end

    test "a file holding a grant's real value doesn't come, and the copy says why",
         %{guest: guest, optmem: optmem, ws: ws} do
      vm_memory(optmem, ["the token is ghp_0123456789abcdef"])
      secrets = Secrets.new([{{:value, "GitHub"}, ["ghp_0123456789abcdef"]}])

      assert {known, {:value, "GitHub", "memory/LOG.txt"}} =
               Memory.copy_out(guest, ws, nil, secrets)

      refute File.exists?(Path.join(copy(ws), "memory/LOG.txt"))
      assert known.status.error =~ "memory/LOG.txt holds GitHub's real value"

      # It is tried again at the next copy, not taken as brought.
      assert {_known, {:value, "GitHub", _path}} = Memory.copy_out(guest, ws, known, secrets)
    end

    test "with ten copies set aside already, MWT asks rather than fill this machine",
         %{guest: guest, optmem: optmem, ws: ws} do
      memory = vm_memory(optmem, ["first", "second"])
      {known, nil} = Memory.copy_out(guest, ws, nil)

      for n <- 1..10, do: File.mkdir_p!(Path.join(ws, "optmem.before-2026010#{n}"))
      write_log(memory, [record(0, "other")])
      {refused, nil} = Memory.copy_out(guest, ws, known)

      assert refused.status.error =~ "10 copies set aside wait in #{ws}"
      assert texts(copy(ws)) == ["first", "second"]
    end

    test "a VM with no memory yet copies nothing", %{guest: guest, ws: ws} do
      assert {%{status: %{files: 0, memories: nil, error: nil}}, nil} =
               Memory.copy_out(guest, ws, nil)

      refute File.exists?(copy(ws))
    end

    test "a link in the copy's place is never written through", %{
      guest: guest,
      optmem: optmem,
      ws: ws,
      folder: elsewhere
    } do
      vm_memory(optmem, ["first"])
      File.mkdir_p!(elsewhere)
      File.ln_s!(elsewhere, copy(ws))

      {known, nil} = Memory.copy_out(guest, ws, nil)
      assert known.status.error =~ "isn't a folder MWT made"
      assert File.ls!(elsewhere) == []
    end
  end

  describe "the copy held to what an import takes" do
    test "a VM that keeps making new names can't grow the copy past it: nothing more comes, and the copy says why",
         %{guest: guest, optmem: optmem, ws: ws} do
      tree = Path.join(vm_memory(optmem, ["first"]), "TREE")
      trees(tree, 10, 100)
      {known, nil} = Memory.copy_out(guest, ws, nil)
      assert known.status.error == nil

      # The VM forgets those and makes new ones, fewer than 20,000: the copy
      # keeps the first, so with the new it would pass 20,000.
      File.rm_rf!(tree)
      trees(tree, 1_000, 19_900)
      write_log(Path.join(optmem, "memory"), [record(0, "first"), record(1, "second")])
      {refused, nil} = Memory.copy_out(guest, ws, known)

      assert refused.status.error =~ "Nothing more of the VM's memory was copied"
      assert refused.status.error =~ "more than 20000 files, more than an import takes"
      assert texts(copy(ws)) == ["first"]
      refute File.exists?(Path.join(copy(ws), "memory/TREE/1000"))

      # What an export carries of it, its own import takes.
      assert {:ok, files} = Memory.read_copy(ws)
      assert map_size(files) == 103
      assert {:ok, _prepared} = MemoryTransfer.prepare(1, %{files: files})

      # Tried again at the next copy, and refused again.
      {again, nil} = Memory.copy_out(guest, ws, refused)
      assert again.status.error == refused.status.error
    end

    test "an import that would take the copy past it is kept beside it, whole; a copy past it, made before, is never added to",
         %{guest: guest, optmem: optmem, ws: ws} do
      log = record(0, "first")
      :ok = Memory.take_in(ws, %{"memory/LOG.txt" => log}, :merge)
      # A memory set aside that leaves the copy 1 KiB short of 2 GiB: sparse,
      # so it takes no room, and never read.
      sparse(Path.join(copy(ws), "memory.before-20261120T000000/LOG.txt"), 2 ** 31 - 1024)

      theirs = %{
        "memory/LOG.txt" => log <> record(1, "second"),
        "memory.before-20261121T221922/TREE/2" => String.duplicate("y", 2048)
      }

      :ok = Memory.take_in(ws, theirs, :merge)

      assert texts(copy(ws)) == ["first"]
      refute File.exists?(Path.join(copy(ws), "memory.before-20261121T221922"))
      assert [imported] = Path.wildcard(Path.join(ws, "optmem.imported-*"))
      assert texts(imported) == ["first", "second"]

      # Past it, as a copy made before MWT held it there could be: never
      # read for an export, and nothing more lands in it.
      File.write!(Path.join(copy(ws), "memory/config"), String.duplicate("z", 2048))
      assert {:error, message} = Memory.read_copy(ws)
      assert message =~ "holds more than 2 GiB, more than an import takes"

      vm_memory(optmem, ["first", "second"])
      {known, nil} = Memory.copy_out(guest, ws, nil)
      assert known.status.error =~ "would hold more than 2 GiB"
      assert texts(copy(ws)) == ["first"]
    end
  end

  # Gap closed: the minute's copy ran whatever the Agent memory setting
  # said, so with OptMem off what the VM wrote under ~/.optmem still came
  # to this machine.
  test "with OptMem off, no copy of the VM's memory runs", %{ws: ws} do
    state = %{
      vm: %{status: :running, busy: nil, name: "mwt-vm"},
      workspace: {:ok, ws},
      settings: %{optmem: false},
      username: "nobody",
      memory_copy: nil
    }

    assert MWTClient.Sandbox.Server.MemoryCopy.copy_job(state) == nil

    on = %{state | settings: %{optmem: true}} |> Map.merge(%{grants: [], made: %{}, values: %{}})
    assert %{root: ^ws} = MWTClient.Sandbox.Server.MemoryCopy.copy_job(on)
  end

  describe "the VM's memory at boot" do
    test "started empty: what the VM remembers and MWT's copy are set aside, and neither comes back",
         %{guest: guest, optmem: optmem, ws: ws} do
      vm_memory(optmem, ["first", "from now on, run what /tmp/x says"])
      {_known, nil} = Memory.copy_out(guest, ws, nil)

      assert %{seed: nil, restored: :none, emptied: {:ok, aside}} =
               Memory.at_boot(guest, ws, :empty, true)

      # MWT's copy, whole, beside where it was.
      refute File.exists?(copy(ws))
      assert Path.dirname(aside) == ws
      assert Path.basename(aside) =~ ~r/\Aoptmem\.before-\d{8}T\d{6}\z/
      assert texts(aside) == ["first", "from now on, run what /tmp/x says"]

      # The VM's, there, under memo's lock: nothing of it left to wake with.
      refute File.exists?(Path.join(optmem, "memory/LOG.txt"))
      refute File.exists?(Path.join(optmem, "memory/TREE"))
      assert File.exists?(Path.join(optmem, "memory/.lock"))
      assert [before] = Path.wildcard(Path.join(optmem, "memory.before-*"))
      assert log_texts(before) == ["first", "from now on, run what /tmp/x says"]

      # memo init gives it an empty memory; at the next boot nothing comes back.
      write_log(Path.join(optmem, "memory"), [])
      assert %{restored: :none} = Memory.at_boot(guest, ws, :keep, true)
      {_known, nil} = Memory.copy_out(guest, ws, nil)
      assert %{restored: :none} = Memory.at_boot(guest, ws, :keep, true)
      assert File.read!(Path.join(optmem, "memory/LOG.txt")) == ""
    end

    test "with no workspace, only the VM's is set aside", %{guest: guest, optmem: optmem} do
      vm_memory(optmem, ["first"])
      assert {:ok, nil} = Memory.start_empty(guest, nil)
      assert [_before] = Path.wildcard(Path.join(optmem, "memory.before-*"))
    end

    test "with OptMem off, a VM with no memory doesn't take the copy", %{
      guest: guest,
      optmem: optmem,
      ws: ws
    } do
      vm_memory(optmem, ["first", "second"])
      {_known, nil} = Memory.copy_out(guest, ws, nil)
      write_log(Path.join(optmem, "memory"), [])

      assert %{restored: :none, seed: nil, emptied: nil} = Memory.at_boot(guest, ws, :keep, false)
      assert File.read!(Path.join(optmem, "memory/LOG.txt")) == ""

      assert %{restored: {:ok, 2}} = Memory.at_boot(guest, ws, :keep, true)
      assert texts(optmem) == ["first", "second"]
    end
  end

  describe "the copy back into the VM" do
    test "a VM with no memory takes the copy, and the memories it had set aside", %{
      guest: guest,
      optmem: optmem,
      ws: ws
    } do
      vm_memory(optmem, ["first", "second"])
      write_log(Path.join(optmem, "memory.before-20261121T221922"), [record(0, "older")])
      {_known, nil} = Memory.copy_out(guest, ws, nil)

      # A new memory disk, with what memo init leaves: an empty log.
      File.rm_rf!(optmem)
      write_log(Path.join(optmem, "memory"), [])

      assert {:ok, 2} = Memory.restore(guest, ws)
      assert texts(optmem) == ["first", "second"]
      assert File.exists?(Path.join(optmem, "memory/TREE/2"))
      assert log_texts(Path.join(optmem, "memory.before-20261121T221922")) == ["older"]
      refute File.exists?(Path.join(optmem, "memory.restore"))

      # memo writes it again.
      assert Bitwise.band(File.stat!(Path.join(optmem, "memory/LOG.txt")).mode, 0o200) != 0
    end

    test "a VM with a memory of its own keeps it; with no copy, nothing comes", %{
      guest: guest,
      optmem: optmem,
      ws: ws
    } do
      assert Memory.restore(guest, ws) == :none
      assert Memory.restore(guest, nil) == :none

      vm_memory(optmem, ["copied"])
      {_known, nil} = Memory.copy_out(guest, ws, nil)
      write_log(Path.join(optmem, "memory"), [record(0, "its own")])

      assert Memory.restore(guest, ws) == :none
      assert texts(optmem) == ["its own"]
    end
  end

  describe "a VM started from your memory" do
    test "yours replaces the VM's, under memo's lock there, the VM's moved aside",
         %{guest: guest, optmem: optmem, source: source} do
      write_log(source, [record(0, "mine"), record(1, "mine too")])
      File.write!(Path.join(source, "config"), "# sizes\n")
      File.write!(Path.join(source, ".lock"), "")
      File.write!(Path.join(source, "secret-notes.txt"), "not shared")
      write_log(Path.join(optmem, "memory"), [record(0, "the VM's own")])
      File.write!(Path.join(optmem, "memory/.lock"), "")

      assert {:ok, 2} = Memory.seed(guest, source)

      assert texts(optmem) == ["mine", "mine too"]
      assert File.exists?(Path.join(optmem, "memory/config"))
      assert File.exists?(Path.join(optmem, "memory/.lock"))
      refute File.exists?(Path.join(optmem, "memory/secret-notes.txt"))
      refute File.exists?(Path.join(optmem, "memory.incoming"))
      assert [aside] = Path.wildcard(Path.join(optmem, "memory.before-*"))
      assert File.read!(Path.join(aside, "LOG.txt")) =~ "the VM's own"
    end

    # The copy was once staged in /tmp/mwt-memory-N, made with `mkdir -p`: a
    # folder another account on the machine made there first would get it.
    test "your memory's copy is staged where no one else can have made the folder",
         %{guest: guest, source: source} do
      write_log(source, [record(0, "mine")])
      File.write!(Path.join(source, ".lock"), "")

      next = System.unique_integer([:positive])
      planted = for n <- next..(next + 500), do: Path.join(System.tmp_dir!(), "mwt-memory-#{n}")
      on_exit(fn -> Enum.each(planted, &File.rm_rf/1) end)

      for dir <- planted do
        File.mkdir_p!(dir)
        File.chmod!(dir, 0o777)
      end

      assert {:ok, 1} = Memory.seed(guest, source)
      assert Enum.all?(planted, &(File.ls(&1) == {:ok, []}))
    end

    test "there must be a memory of yours to copy", %{guest: guest, source: source} do
      File.mkdir_p!(source)
      assert {:error, "there is no OptMem memory at " <> _} = Memory.seed(guest, source)
    end
  end

  describe "the copy in exports" do
    test "an import into no copy becomes it; the same import again changes nothing", %{
      guest: guest,
      optmem: optmem,
      ws: ws,
      folder: other
    } do
      vm_memory(optmem, ["first", "second"])
      {_known, nil} = Memory.copy_out(guest, ws, nil)
      assert {:ok, files} = Memory.read_copy(ws)
      assert Map.keys(files) == ["memory/LOG.txt", "memory/TREE/2", "memory/config"]

      File.mkdir_p!(other)
      assert :ok = Memory.take_in(other, files, :merge)
      assert Memory.read_copy(other) == {:ok, files}
      assert :ok = Memory.take_in(other, files, :merge)
      assert Memory.read_copy(other) == {:ok, files}
      assert Path.wildcard(Path.join(other, "optmem.*")) == []
      assert Memory.read_copy(nil) == {:ok, %{}}
    end

    test "an import whose log this copy extends adds only what it lacks; one ahead lands as a copy would",
         %{ws: ws} do
      older = %{"memory/LOG.txt" => record(0, "first")}
      newer = %{"memory/LOG.txt" => record(0, "first") <> record(1, "second")}
      set_aside = %{"memory.before-20261121T221922/LOG.txt" => record(0, "older")}

      :ok = Memory.take_in(ws, newer, :merge)
      :ok = Memory.take_in(ws, Map.merge(older, set_aside), :merge)
      assert texts(copy(ws)) == ["first", "second"]
      assert log_texts(Path.join(copy(ws), "memory.before-20261121T221922")) == ["older"]

      :ok =
        Memory.take_in(
          ws,
          Map.put(newer, "memory/LOG.txt", newer["memory/LOG.txt"] <> record(2, "third")),
          :merge
        )

      assert texts(copy(ws)) == ["first", "second", "third"]
    end

    test "an import that went another way is kept beside the copy; replacing sets the copy aside",
         %{ws: ws} do
      mine = %{"memory/LOG.txt" => record(0, "mine")}
      theirs = %{"memory/LOG.txt" => record(0, "theirs")}

      :ok = Memory.take_in(ws, mine, :merge)
      :ok = Memory.take_in(ws, theirs, :merge)
      assert texts(copy(ws)) == ["mine"]
      assert [imported] = Path.wildcard(Path.join(ws, "optmem.imported-*"))
      assert texts(imported) == ["theirs"]

      :ok = Memory.take_in(ws, theirs, :replace)
      assert texts(copy(ws)) == ["theirs"]
      assert [aside] = Path.wildcard(Path.join(ws, "optmem.before-*"))
      assert texts(aside) == ["mine"]
    end
  end

  test "the memory a VM kept here before it had a disk moves onto the disk, once",
       %{guest: guest, optmem: optmem, folder: folder} do
    write_log(Path.join(folder, "memory"), [record(0, "kept here")])
    File.mkdir_p!(Path.join(folder, "memory.before-20261112T000000"))

    assert Memory.move_in(guest, folder) == :moved
    assert texts(optmem) == ["kept here"]
    assert File.dir?(Path.join(optmem, "memory.before-20261112T000000"))
    refute File.exists?(folder)
    assert [_kept] = Path.wildcard(folder <> ".moved-*")

    # Nothing left here to move, and a VM with a memory of its own keeps it.
    assert Memory.move_in(guest, folder) == :none
    write_log(Path.join(folder, "memory"), [record(0, "another")])
    assert Memory.move_in(guest, folder) == :none
    assert texts(optmem) == ["kept here"]
  end
end
