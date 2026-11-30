defmodule MWTClient.Sandbox.HandoffCatchingUpTest do
  # A handoff's later revisions: folded into its commit, caught up with a
  # base that moved and handed off again. Apart from
  # handoff_revisions_test.exs so the two run side by side.
  use MWTClient.HandoffsCase, async: true

  alias MWTClient.Sandbox.{Channel, HandoffStore, Handoffs, Projects, Server}

  doctest MWTClient.Sandbox.Handoff, only: [checks: 2]

  test "the CLI fetches, commits the work and catches up by rebasing onto host-origin", context do
    %{username: username, repo: repo} = context
    {_project, tree} = project_with_worktree(context)
    commit(repo, [{"host.txt", "host\n"}], "host work")
    host = sha(repo, "HEAD")
    File.write!(Path.join(tree, "a.txt"), "edited\n")
    {:ok, _} = Projects.update(username, "app", %{"checks" => "test -f host.txt"})
    run = cli(context, tree)

    assert {words, 0} = run.(["handoff", "--title", "Edit a"])
    assert words =~ "Committed what was uncommitted: Edit a"
    assert words =~ "Rebased onto host-origin/master"
    assert words =~ "The checks passed"
    assert words =~ "Handed off"
    assert sha(tree, "HEAD~1") == host
    assert git(tree, ["log", "-1", "--format=%s"]) == "Edit a\n"
    assert [%{head: head, stats: %{behind: 0, commits: 1}, checks: checks}] = handoffs(username)
    assert checks == {:passed, "test -f host.txt"}
    assert head == sha(tree, "HEAD")

    # It lands as it is: your master moves to that very commit.
    assert {:ok, %{accepted: %{how: :as_is, commits: 1}}} = Handoffs.accept(username, 1)
    assert sha(repo, "master") == head
  end

  test "a new revision folds into the handoff's commit; your own commits stay", context do
    %{username: username} = context
    {_project, tree} = project_with_worktree(context)
    run = cli(context, tree)
    File.write!(Path.join(tree, "a.txt"), "first\n")
    assert {_, 0} = run.(["handoff", "--title", "The fix"])
    [%{head: first, checks: :none}] = handoffs(username)

    File.write!(Path.join(tree, "a.txt"), "second\n")
    assert {words, 0} = run.(["handoff"])
    assert words =~ "Folded what was uncommitted into the handoff's commit"
    [%{head: second, revision: 2, stats: %{commits: 1}}] = handoffs(username)
    assert second != first
    assert sha(tree, "HEAD~1") == sha(tree, "host-origin/master")

    # The user commits a piece of their own: it stays, and the next
    # revision is a commit on top of it.
    commit(tree, [{"b.txt", "mine\n"}], "My own piece")
    mine = sha(tree, "HEAD")
    File.write!(Path.join(tree, "a.txt"), "third\n")
    assert {words, 0} = run.(["handoff"])
    assert words =~ "Committed what was uncommitted: The fix"
    assert sha(tree, "HEAD~1") == mine
    assert [%{revision: 3, stats: %{commits: 3}}] = handoffs(username)
  end

  test "asked to catch up after its branch moved under it, the caught-up revision lands as it is",
       context do
    %{username: username, repo: repo} = context
    {_project, tree} = project_with_worktree(context)
    run = cli(context, tree)
    File.write!(Path.join(tree, "a.txt"), "VM edit\n")
    assert {_, 0} = run.(["handoff", "--title", "Edit a"])

    # Another piece of work lands on master, changing the same lines.
    commit(repo, [{"a.txt", "host edit\n"}], "host work")

    # The thread catches up: mwt handoff's rebase stops at the conflict,
    # the thread resolves it, and runs it again.
    assert {words, status} = run.(["handoff"])
    assert status != 0 and words =~ "a.txt"
    File.write!(Path.join(tree, "a.txt"), "host edit\nVM edit\n")
    git(tree, ["add", "a.txt"])

    assert {words, 0} = run.(["handoff"])
    assert words =~ "Continued the rebase you resolved"
    assert words =~ "Updated handoff #1 (revision 2)"

    # Measured from where it is now, not from where revision 1 was: the
    # branch's own commit is neither its work nor a conflict.
    assert [%{revision: 2, stats: stats}] = handoffs(username)

    assert %{behind: 0, commits: 1, conflicts: 0} =
             Map.take(stats, [:behind, :commits, :conflicts])

    assert {:ok, %{accepted: %{how: :as_is}}} = Handoffs.accept(username, 1)
    assert File.read!(Path.join(repo, "a.txt")) == "host edit\nVM edit\n"
  end

  test "caught up here, MWT replays its commits onto the moved branch and it lands as it is",
       context do
    %{username: username, repo: repo} = context
    {_project, tree} = project_with_worktree(context)
    commit(tree, [{"vm.txt", "VM\n"}], "VM work")
    commit(tree, [{"vm2.txt", "more\n"}], "More VM work")
    assert {0, _} = Channel.answer("handoff", ask(tree), username)
    [%{head: first}] = handoffs(username)
    commit(repo, [{"host.txt", "host\n"}], "host work")
    host = sha(repo, "HEAD")
    git(repo, ["config", "user.name", "Me Here"])
    git(repo, ["config", "user.email", "me@example.test"])

    assert {:ok, %{as: :one_commit, behind: 1}} = Handoffs.preview(username, 1)
    assert {:ok, caught} = Handoffs.catch_up(username, 1)
    assert %{revision: 2, base_commit: ^host} = caught
    assert caught.head != first
    assert Enum.any?(caught.timeline, &(&1.kind == :caught_up and &1.commits == 2))
    # Nothing in your repository moved: the commits are in MWT's store.
    assert sha(repo, "HEAD") == host

    # Each commit kept its author, date and words; you are its committer.
    store = HandoffStore.path(Server.call(username, :projects).dir, repo)

    assert git(store, ["log", "--format=%s|%an|%cn", "#{host}..#{caught.head}"]) ==
             "More VM work|Someone|Me Here\nVM work|Someone|Me Here\n"

    assert git(store, ["log", "-1", "--format=%ad", "--date=raw", "#{caught.head}"]) ==
             git(tree, ["log", "-1", "--format=%ad", "--date=raw", "HEAD"])

    # The revision it replaces stays reachable.
    assert git(store, ["rev-parse", "refs/handoff-revisions/1/1"]) == first <> "\n"

    assert {:ok, %{as: :as_is, behind: 0}} = Handoffs.preview(username, 1)
    assert {:ok, %{accepted: %{how: :as_is}}} = Handoffs.accept(username, 1)
    assert sha(repo, "master") == caught.head
    assert sha(repo, "master~2") == host
  end

  test "it doesn't catch up here where its changes conflict; nothing changes", context do
    %{username: username, repo: repo} = context
    {_project, tree} = project_with_worktree(context)
    commit(tree, [{"a.txt", "VM edit\n"}], "VM work")
    assert {0, _} = Channel.answer("handoff", ask(tree), username)
    [before] = handoffs(username)
    commit(repo, [{"a.txt", "host edit\n"}], "host work")

    assert {:error, {:catch_up, {:conflicts, ["a.txt"]}} = reason} =
             Handoffs.catch_up(username, 1)

    assert Handoffs.explain(reason) =~ "Ask its thread, in Zed, to catch up"
    assert [^before] = handoffs(username)
  end

  # Gap closed: the run that stopped had committed the work already, and
  # the next one, with no handoff to fold into, added a second commit with
  # the same title, which a fast-forward landing kept.
  test "a first handoff stopped by its checks folds the fix into the commit it made", context do
    %{username: username} = context
    {_project, tree} = project_with_worktree(context)
    File.write!(Path.join(tree, "a.txt"), "edited\n")
    {:ok, _} = Projects.update(username, "app", %{"checks" => "test -f fixed.txt"})
    run = cli(context, tree)

    assert {words, 1} = run.(["handoff", "--title", "feat(a): edit a"])
    assert words =~ "Committed what was uncommitted: feat(a): edit a"
    assert words =~ "checks failed"

    File.write!(Path.join(tree, "fixed.txt"), "ok\n")
    git(tree, ["add", "fixed.txt"])

    # Run again as it was, or with no title: it keeps the one it committed with.
    assert {words, 0} = run.(["handoff"])
    assert words =~ "Folded what was uncommitted into the commit the last mwt handoff made"
    assert git(tree, ["log", "--format=%s", "host-origin/master..HEAD"]) == "feat(a): edit a\n"
    assert [%{title: "feat(a): edit a", stats: %{commits: 1, files: 2}}] = handoffs(username)

    # Once sent, the next change is a revision of the handoff, as before.
    File.write!(Path.join(tree, "a.txt"), "edited again\n")
    assert {words, 0} = run.(["handoff", "--no-checks"])
    assert words =~ "Folded what was uncommitted into the handoff's commit"
    assert [%{revision: 2, checks: :skipped}] = handoffs(username)
  end

  test "checks that change files: the next run folds those changes into the same commit",
       context do
    %{username: username} = context
    {_project, tree} = project_with_worktree(context)
    File.write!(Path.join(tree, "a.txt"), "edited\n")
    {:ok, _} = Projects.update(username, "app", %{"checks" => "printf 'formatted\\n' > a.txt"})
    run = cli(context, tree)

    assert {words, 1} = run.(["handoff", "--title", "feat(a): edit a"])
    assert words =~ "the checks passed but changed these files"
    assert {_words, 0} = run.(["handoff", "--title", "feat(a): edit a"])
    assert git(tree, ["log", "--format=%s", "host-origin/master..HEAD"]) == "feat(a): edit a\n"
    assert [%{stats: %{commits: 1}}] = handoffs(username)
  end

  test "failed CLI checks leave the last submitted revision unchanged", context do
    %{username: username} = context
    {_project, tree} = project_with_worktree(context)
    commit(tree, [{"vm.txt", "first\n"}], "first")
    {0, _} = Channel.answer("handoff", ask(tree), username)
    [previous] = handoffs(username)
    commit(tree, [{"vm.txt", "second\n"}], "second")
    {:ok, _} = Projects.update(username, "app", %{"checks" => "false"})
    run = cli(context, tree)

    assert {words, 1} = run.(["handoff", "--title", "Failing revision"])
    assert words =~ "checks failed"
    assert [^previous] = handoffs(username)
  end
end
