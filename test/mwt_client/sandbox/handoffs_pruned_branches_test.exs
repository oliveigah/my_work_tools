defmodule MWTClient.Sandbox.HandoffsPrunedBranchesTest do
  @moduledoc """
  Task branches in the VM that nothing needs any more are deleted, so they
  don't pile up: when a slot is freed or taken, when a handoff is closed,
  and when anyone runs `mwt worktree prune`; never one a slot has, one
  another task is based on, or one with commits found nowhere else.
  What landing does is in handoffs_landed_branch_test.exs.
  The sandbox, VM stand-in and helpers are `MWTClient.HandoffsCase`'s.
  """
  use MWTClient.HandoffsCase, async: true

  alias MWTClient.Sandbox.{Channel, Guest, Handoff, Handoffs, Projects}
  alias MWTClient.StandIns

  setup {MWTClient.HandoffsCase, :with_slots}

  test "freed with nothing of its own, an exploration's branch goes; one with a commit stays", %{
    username: username,
    mirror: mirror
  } do
    one = slot(mirror, 1)
    two = slot(mirror, 2)
    {0, _} = worktree(username, one, "new", %{"name" => "explore-login"})
    {0, _} = worktree(username, two, "new", %{"name" => "spike-cache"})
    commit(two, [{"b.txt", "spike\n"}], "the spike")

    assert {0, freed} = worktree(username, one, "free")

    assert freed =~
             "MWT deleted the branch explore-login, as nothing needed it any more and nothing of it is lost."

    assert git(mirror, ["branch", "--list", "explore-login"]) == ""
    refute git(mirror, ["config", "--list", "--local"]) =~ "branch.explore-login."

    assert {0, kept} = worktree(username, two, "free")
    assert kept =~ "The branch spike-cache stays: 1 commit on it is on none of your branches."
    assert git(mirror, ["log", "-1", "--format=%s", "spike-cache"]) == "the spike\n"
  end

  test "closed, a handoff's branch goes and its slot is on no branch; resume makes it again", %{
    username: username,
    mirror: mirror
  } do
    one = slot(mirror, 1)
    {0, _} = worktree(username, one, "new", %{"name" => "fix"})
    commit(one, [{"a.txt", "the fix\n"}], "the fix")
    {0, _} = Channel.answer("handoff", ask(one), username)
    head = sha(one, "HEAD")

    assert {:ok, %Handoff{status: :closed} = closed} = Handoffs.close(username, 1)
    assert %{kind: :branch_deleted, text: deleted} = List.last(closed.timeline)
    assert deleted =~ "MWT deleted its branch fix in the VM"
    assert deleted =~ "#{one} is on no branch now"
    assert git(one, ["branch", "--show-current"]) == ""
    assert sha(one, "HEAD") == head

    # Reopened and asked for more, its thread makes the branch again first.
    {:ok, _} = Handoffs.reopen(username, 1)
    assert {0, resumed} = worktree(username, one, "resume", %{"name" => "fix"})
    assert resumed =~ "Put the branch fix, as it was, in slot-1"
    assert sha(mirror, "fix") == head
  end

  test "a new task sweeps the branches nothing needs, never one a slot has, even just resumed",
       %{username: username, mirror: mirror} do
    one = slot(mirror, 1)
    {0, _} = worktree(username, one, "new", %{"name" => "fix"})
    commit(one, [{"a.txt", "the fix\n"}], "the fix")
    {0, _} = Channel.answer("handoff", ask(one), username)
    {:ok, _} = Handoffs.accept(username, 1, {:commit, "master"})

    # Taken back out and resumed: at the commit that landed, nothing
    # done on it yet, which a sweep leaves to its slot.
    {:ok, _} = Handoffs.undo(username, 1)
    {0, _} = worktree(username, one, "resume", %{"name" => "fix"})

    # Left from before: a task's branch with nothing of its own, one with
    # a commit, one a task is based on; and a branch no task started.
    leftover(mirror, "explored")
    leftover(mirror, "parked")
    git(mirror, ["update-ref", "refs/heads/parked", commit_on(mirror, "parked", "parked work")])
    leftover(mirror, "groundwork")
    git(mirror, ["branch", "--no-track", "mine", "host-origin/master"])

    two = slot(mirror, 2)

    {0, _} =
      worktree(username, two, "new", %{
        "name" => "on-groundwork",
        "from" => "refs/heads/groundwork"
      })

    branches = git(mirror, ["branch", "--format=%(refname:short)"]) |> String.split()
    assert "fix" in branches and git(one, ["branch", "--show-current"]) == "fix\n"
    refute "explored" in branches
    assert "parked" in branches
    assert "groundwork" in branches
    assert "mine" in branches
    assert "on-groundwork" in branches
  end

  test "landed as one commit while the VM was stopped, its branch goes once its slot is taken", %{
    username: username,
    mirror: mirror,
    vm: vm
  } do
    one = slot(mirror, 1)
    {0, _} = worktree(username, one, "new", %{"name" => "fix"})
    commit(one, [{"a.txt", "the fix\n"}], "the fix")
    {0, _} = Channel.answer("handoff", ask(one), username)
    StandIns.remove_guest(username)
    {:ok, _} = Handoffs.accept(username, 1, {:commit, "master"}, one_commit: true)
    StandIns.put_guest(username, Guest.local(vm))

    # Its commit is in no branch of yours, only in its handoff.
    assert git(mirror, ["branch", "--list", "fix"]) =~ "fix"
    {0, _} = worktree(username, one, "new", %{"name" => "next"})
    assert git(mirror, ["branch", "--list", "fix"]) == ""
  end

  test "mwt worktree prune says what it would delete, then deletes it", context do
    %{mirror: mirror} = context
    leftover(mirror, "explored")
    leftover(mirror, "parked")
    git(mirror, ["update-ref", "refs/heads/parked", commit_on(mirror, "parked", "parked work")])
    run = cli(context, mirror)

    assert {said, 0} = run.(["worktree", "prune", "--dry-run"])
    assert said =~ "Would delete 1 task branch in app (a dry run: nothing changed)"
    assert said =~ "  explored\n"
    assert said =~ "  parked stays: 1 commit on it is on none of your branches"
    assert git(mirror, ["branch", "--list", "explored"]) =~ "explored"

    assert {said, 0} = run.(["worktree", "prune"])
    assert said =~ "Deleted 1 task branch in app"
    assert git(mirror, ["branch", "--list", "explored"]) == ""

    assert {said, 0} = run.(["worktree", "prune"])
    assert said =~ "Nothing to delete in app"
  end

  # Gap closed: a worktree whose rebase stopped is on no branch until it
  # ends, so a sweep read its task as in no worktree and deleted it, with
  # its base and holder, while its thread resolved the conflicts; the
  # handoff then failed at the rebase's end ("cannot lock ref").
  test "a sweep keeps the branch a stopped catch-up rebases; the handoff goes on once resolved",
       context do
    %{username: username, repo: repo, mirror: mirror} = context
    one = slot(mirror, 1)
    {0, _} = worktree(username, one, "new", %{"name" => "edit-a", "thread_id" => "t1"})
    File.write!(Path.join(one, "a.txt"), "one\nTWO from the VM\nthree\n")
    run = cli(context, one, [{"CLAUDE_CODE_SESSION_ID", "t1"}])
    assert {_, 0} = run.(["handoff", "--title", "feat(a): edit a"])

    # Your master moves under it, and you ask its thread to catch up.
    commit(repo, [{"a.txt", "one\ntwo from you\nthree\n"}], "your edit")
    assert {stopped, 1} = run.(["handoff"])
    assert stopped =~ "stopped at conflicts in:\n  a.txt"

    # Meanwhile another thread takes a slot, which sweeps the branches.
    {0, _} = worktree(username, slot(mirror, 2), "new", %{"name" => "other-task"})
    assert git(mirror, ["branch", "--list", "edit-a"]) =~ "edit-a"
    assert git(mirror, ["config", "--get", "branch.edit-a.mwt-thread"]) == "t1\n"

    File.write!(Path.join(one, "a.txt"), "one\ntwo from you, TWO from the VM\nthree\n")
    git(one, ["add", "a.txt"])
    assert {handed, 0} = run.(["handoff"])
    assert handed =~ "Continued the rebase you resolved."
    assert handed =~ "Updated handoff #1 (revision 2)"
    assert git(one, ["branch", "--show-current"]) == "edit-a\n"
  end

  test "a slot whose rebase stopped keeps its task: a new thread there resumes it", context do
    %{username: username, repo: repo, mirror: mirror} = context
    one = slot(mirror, 1)
    {0, _} = worktree(username, one, "new", %{"name" => "edit-a", "thread_id" => "old"})
    File.write!(Path.join(one, "a.txt"), "one\nTWO from the VM\nthree\n")
    commit(repo, [{"a.txt", "one\ntwo from you\nthree\n"}], "your edit")
    old = cli(context, one, [{"CLAUDE_CODE_SESSION_ID", "old"}])
    assert {_, 1} = old.(["handoff", "--title", "feat(a): edit a"])

    assert [{"slot-1", "edit-a", false} | _] = states(username)

    new = cli(context, one, [{"CLAUDE_CODE_SESSION_ID", "new"}])
    assert {said, 0} = new.(["project"])
    assert said =~ "which another thread holds for its task edit-a"
    assert said =~ "edit-a, based on master, in a rebase that stopped"

    assert {said, 1} = new.(["worktree", "new", "other-task", "--from", "master"])
    assert said =~ "Another thread holds slot-1, for its task edit-a"

    assert {said, 0} = new.(["worktree", "resume", "edit-a"])
    assert said =~ "this thread holds it now"
    assert git(mirror, ["config", "--get", "branch.edit-a.mwt-thread"]) == "new\n"

    assert {1, freed} = worktree(username, one, "free", %{"thread_id" => "new"})
    assert freed =~ "slot-1 is in a rebase of edit-a that stopped"
  end

  # Gap closed: closing deleted the branch and its base, so the guide's
  # reset left the slot on no branch with the work, and resume refused it
  # ("commit or discard it").
  test "came too soon and closed: resume before or after the reset keeps the work on its branch",
       context do
    %{username: username, mirror: mirror} = context
    one = slot(mirror, 1)
    {0, _} = worktree(username, one, "new", %{"name" => "edit-a", "thread_id" => "t1"})
    File.write!(Path.join(one, "a.txt"), "one\nTWO\nthree\n")
    run = cli(context, one, [{"CLAUDE_CODE_SESSION_ID", "t1"}])
    assert {handed, 0} = run.(["handoff", "--title", "feat(a): edit a"])
    assert handed =~ "if your slot is on no branch then, mwt worktree resume edit-a first"
    {:ok, _} = Handoffs.close(username, 1)
    assert git(one, ["branch", "--show-current"]) == ""

    # The reset first, then resume: the branch is made again there, the work kept.
    git(one, ["reset", String.trim(git(one, ["merge-base", "HEAD", "host-origin/master"]))])
    assert {said, 0} = run.(["worktree", "resume", "edit-a"])
    assert said =~ "Put the branch edit-a, as it was, in slot-1"
    assert git(one, ["branch", "--show-current"]) == "edit-a\n"
    assert git(one, ["status", "--short"]) == " M a.txt\n"
    assert sha(one, "HEAD") == sha(one, "host-origin/master")

    assert git(one, ["config", "--get", "branch.edit-a.mwt-base"]) ==
             "refs/remotes/host-origin/master\n"

    # As the guide says now: resume first, then the reset.
    assert {_, 0} = run.(["handoff", "--title", "feat(a): edit a"])
    %{id: id} = Enum.find(handoffs(username), &(&1.status == :open))
    {:ok, _} = Handoffs.close(username, id)
    assert {_, 0} = run.(["worktree", "resume", "edit-a"])
    base = String.trim(git(one, ["config", "--get", "branch.edit-a.mwt-base"]))
    git(one, ["reset", String.trim(git(one, ["merge-base", "HEAD", base]))])
    assert git(one, ["branch", "--show-current"]) == "edit-a\n"
    assert git(one, ["status", "--short"]) == " M a.txt\n"
  end

  test "resume never takes another task's work on no branch", context do
    %{username: username, mirror: mirror} = context
    one = slot(mirror, 1)
    {0, _} = worktree(username, one, "new", %{"name" => "edit-a"})
    commit(one, [{"a.txt", "edited\n"}], "edit a")
    {0, _} = Channel.answer("handoff", ask(one), username)
    {:ok, _} = Handoffs.close(username, 1)

    # Work of someone's on no branch, not at one of edit-a's commits.
    commit(one, [{"b.txt", "elsewhere\n"}], "elsewhere")
    git(one, ["switch", "-q", "--detach"])
    File.write!(Path.join(one, "c.txt"), "someone's\n")
    git(one, ["add", "c.txt"])
    assert {1, said} = worktree(username, one, "resume", %{"name" => "edit-a"})
    assert said =~ "has uncommitted work"
    assert git(mirror, ["branch", "--list", "edit-a"]) == ""
  end

  test "pruning needs the VM", %{username: username} do
    StandIns.remove_guest(username)
    assert {:error, :vm_not_running} = Projects.prune_branches(username, "app")
  end

  # A task's branch at your master, in no worktree, as one left behind.
  defp leftover(mirror, task) do
    git(mirror, ["branch", "--no-track", task, "host-origin/master"])
    git(mirror, ["config", "branch.#{task}.mwt-base", "refs/remotes/host-origin/master"])
  end

  # A commit on top of `branch`, made without a worktree.
  defp commit_on(mirror, branch, message) do
    tree = git(mirror, ["rev-parse", "#{branch}^{tree}"]) |> String.trim()
    git(mirror, ["commit-tree", tree, "-p", branch, "-m", message]) |> String.trim()
  end
end
