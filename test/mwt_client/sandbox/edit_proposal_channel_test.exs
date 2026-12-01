defmodule MWTClient.Sandbox.EditProposalChannelTest do
  @moduledoc """
  What an agent proposes through the `mwt` command in the VM to change
  what you have (`mwt propose KIND --edit NAME`): kept apart, shown with
  what it changes, applied only as you accept it; and the words of any
  proposal kept whole.
  """
  use MWTClient.MwtCommandCase, async: true

  alias MWTClient.Sandbox
  alias MWTClient.Sandbox.Grant

  defp network(username, id),
    do: Enum.find(Sandbox.snapshot(username).networks, &(&1.id == id))

  defp grant(username, id),
    do: Enum.find(Sandbox.snapshot(username).grants, &(&1.id == id))

  defp edit_view(username, target),
    do: Enum.find(Sandbox.snapshot(username).edits, &(&1.edit.target == target))

  defp staging(context) do
    {:ok, network} =
      Sandbox.create_resource(context.username, :network, %{
        "name" => "Staging",
        "purpose" => "The staging network",
        "destinations" => "db.staging.corp:5432"
      })

    network
  end

  describe "a change to a network you have" do
    test "waits apart, shows what it changes, and applies only as you accept it", context do
      staging(context)

      assert {output, 2} =
               mwt(context, [
                 "propose",
                 "network",
                 "--edit",
                 "Staging",
                 "--resolver",
                 "10.8.0.1",
                 "--reason",
                 "Its names resolve only through the VPN's DNS",
                 "--wait",
                 "0"
               ])

      assert output =~ "Saved your changes to Staging, for the user to review on its page"
      assert output =~ "They change: DNS server."

      # Nothing of it applies yet.
      assert %{resolver: nil, proposal: nil} = network(context.username, "staging")

      ask = waiting(context.username, &(&1.pattern == "edit network:staging"))
      assert ask.title == "Review changes to Staging"
      assert ask.resource == {:network, "staging"}
      assert %{edit: true, updated: false} = ask.proposal
      assert {"It changes", "DNS server"} in ask.claims

      assert %{
               edit: edit,
               error: nil,
               changes: [%{field: "resolver", before: "", after: "10.8.0.1"}]
             } = edit_view(context.username, {:network, "staging"})

      assert %{agent: "claude", reason: "Its names resolve only through the VPN's DNS"} =
               edit.proposal

      # Only as the page showed it.
      assert {:error, :changed} =
               Sandbox.accept_edit(context.username, {:network, "staging"}, "old")

      assert {:ok, %{resolver: "10.8.0.1"}} =
               Sandbox.accept_edit(
                 context.username,
                 {:network, "staging"},
                 edit.proposal.revision
               )

      assert %{resolver: "10.8.0.1", destinations: ["db.staging.corp:5432"], proposal: nil} =
               network(context.username, "staging")

      assert Sandbox.snapshot(context.username).edits == []
      assert {said, 0} = mwt(context, ["wait", ask.id])
      assert said =~ "The user accepted your changes to Staging: they apply now."
    end

    test "proposed again, it replaces the one waiting and its ask says so", context do
      staging(context)

      propose = fn resolver ->
        mwt(context, [
          "propose",
          "network",
          "--edit",
          "staging",
          "--resolver",
          resolver,
          "--reason",
          "r",
          "--wait",
          "0"
        ])
      end

      assert {_output, 2} = propose.("10.8.0.1")
      first = edit_view(context.username, {:network, "staging"}).edit

      assert {output, 2} = propose.("10.8.0.2")
      assert output =~ "Your changes to Staging are replaced by these: still to review."

      assert [%{edit: second, changes: [%{after: "10.8.0.2"}]}] =
               Sandbox.snapshot(context.username).edits

      assert second.proposal.revision != first.proposal.revision

      assert [%{proposal: %{updated: true}}] =
               Enum.filter(
                 Sandbox.snapshot(context.username).waiting,
                 &(&1.pattern == "edit network:staging")
               )

      # The page that showed the first one accepts nothing.
      assert {:error, :changed} =
               Sandbox.accept_edit(
                 context.username,
                 {:network, "staging"},
                 first.proposal.revision
               )
    end

    test "declined, the agent hears so and the network stays as it was", context do
      staging(context)

      asking =
        Task.async(fn ->
          mwt(context, [
            "propose",
            "network",
            "--edit",
            "Staging",
            "--destination",
            "*.staging.corp:443",
            "--reason",
            "r"
          ])
        end)

      waiting(context.username, &(&1.pattern == "edit network:staging"))
      :ok = Sandbox.decline_edit(context.username, {:network, "staging"})

      assert {output, 3} = Task.await(asking)
      assert output =~ "The user declined your changes: Staging stays as it was."
      assert %{destinations: ["db.staging.corp:5432"]} = network(context.username, "staging")
      assert Sandbox.snapshot(context.username).edits == []
    end

    test "declined from its card, the change goes; its card offers nothing else", context do
      staging(context)

      assert {_output, 2} =
               mwt(context, [
                 "propose",
                 "network",
                 "--edit",
                 "Staging",
                 "--via",
                 "wg0",
                 "--reason",
                 "r",
                 "--wait",
                 "0"
               ])

      ask = waiting(context.username, &(&1.pattern == "edit network:staging"))

      assert {:error, :bad_decision} =
               Sandbox.decide(context.username, ask.id, {:turn_on, 60, :ask})

      :ok = Sandbox.decide(context.username, ask.id, :decline)
      assert Sandbox.snapshot(context.username).edits == []
      assert %{anchor: nil} = network(context.username, "staging")
    end

    test "removed while its change waits, the agent hears its change went with it", context do
      staging(context)

      asking =
        Task.async(fn ->
          mwt(context, [
            "propose",
            "network",
            "--edit",
            "Staging",
            "--via",
            "wg0",
            "--reason",
            "r"
          ])
        end)

      waiting(context.username, &(&1.pattern == "edit network:staging"))
      :ok = Sandbox.delete_resource(context.username, {:network, "staging"})

      assert {output, 3} = Task.await(asking)
      assert output =~ "Staging was removed while you waited, and your changes with it."
      assert Sandbox.snapshot(context.username).edits == []
    end
  end

  describe "a change to a grant you have" do
    setup context do
      {:ok, credential} =
        Sandbox.create_resource(context.username, :credential, %{
          "name" => "GitHub",
          "purpose" => "A GitHub token",
          "source" => "stored",
          "adapter" => "github",
          "env" => "GH_TOKEN",
          "value" => "ghp_real"
        })

      {:ok, grant} =
        Sandbox.create_grant(context.username, %{
          "kind" => "token",
          "credential" => credential.id,
          "name" => "GitHub API",
          "purpose" => "gh against the API",
          "hosts" => "api.github.com"
        })

      {:ok, _on} = Sandbox.turn_on(context.username, grant.id, 60)
      %{grant: grant}
    end

    test "is checked as your edit is, and on its own: turning the grant on answers nothing",
         context do
      %{grant: grant} = context

      assert {output, 1} =
               mwt(context, [
                 "propose",
                 "grant",
                 "--edit",
                 "GitHub API",
                 "--host",
                 "not a host",
                 "--reason",
                 "r",
                 "--wait",
                 "0"
               ])

      assert output =~ "--host:"
      assert Sandbox.snapshot(context.username).edits == []

      assert {output, 2} =
               mwt(context, [
                 "propose",
                 "grant",
                 "--edit",
                 "github-api",
                 "--host",
                 "api.github.com",
                 "--host",
                 "uploads.github.com",
                 "--reason",
                 "Releases upload their assets there",
                 "--wait",
                 "0"
               ])

      assert output =~ "They change: Hosts it may go to."

      # It works as it is meanwhile: still on, over its one host.
      assert %Grant{hosts: ["api.github.com"], state: :on} = grant(context.username, grant.id)

      ask = waiting(context.username, &(&1.pattern == "edit grant:#{grant.id}"))
      assert ask.grant_id == grant.id

      {:ok, _off} = Sandbox.turn_off(context.username, grant.id)
      {:ok, _on} = Sandbox.turn_on(context.username, grant.id, 30)
      assert Enum.any?(Sandbox.snapshot(context.username).waiting, &(&1.id == ask.id))

      %{edit: edit, changes: [change]} = edit_view(context.username, {:grant, grant.id})

      assert change == %{
               field: "hosts",
               label: "Hosts it may go to",
               before: "api.github.com",
               after: "api.github.com\nuploads.github.com"
             }

      {:ok, changed} =
        Sandbox.accept_edit(context.username, {:grant, grant.id}, edit.proposal.revision)

      # Changed as your edit would change it: its id, state and credential stay.
      assert %Grant{
               id: id,
               hosts: ["api.github.com", "uploads.github.com"],
               state: :on,
               credential: "github"
             } = changed

      assert id == grant.id
      assert {said, 0} = mwt(context, ["wait", ask.id])
      assert said =~ "accepted your changes to GitHub API"
    end

    test "removed while its change waits, the change goes with it", context do
      %{grant: grant} = context

      assert {_output, 2} =
               mwt(context, [
                 "propose",
                 "grant",
                 "--edit",
                 "GitHub API",
                 "--for",
                 "gh against the API, nothing else",
                 "--reason",
                 "r",
                 "--wait",
                 "0"
               ])

      ask = waiting(context.username, &(&1.pattern == "edit grant:#{grant.id}"))
      :ok = Sandbox.delete_grant(context.username, grant.id)
      assert Sandbox.snapshot(context.username).edits == []
      assert {said, 3} = mwt(context, ["wait", ask.id])
      assert said =~ "GitHub API was removed while you waited"
    end
  end

  describe "a change to a saved command" do
    test "replaces its script, keeps its folder and stays confined", context do
      assert {_output, 2} =
               mwt(context, [
                 "propose",
                 "machine",
                 "--name",
                 "repo view",
                 "--for",
                 "Shows a repository",
                 "--param",
                 "REPO:word:the repository",
                 "--reason",
                 "r",
                 "--wait",
                 "0",
                 "--",
                 ~s(gh repo view "$REPO")
               ])

      ask = waiting(context.username, &(&1.kind == :activation))
      proposed = grant(context.username, ask.grant_id)

      {:ok, _accepted} =
        Sandbox.review(context.username, proposed.id, :keep_off, proposed.proposal.revision)

      # From another folder: a change keeps the folder it runs in.
      elsewhere = Path.join(context.project, "elsewhere")
      File.mkdir_p!(elsewhere)

      assert {output, 2} =
               mwt(
                 context,
                 [
                   "propose",
                   "commands",
                   "--edit",
                   "repo view",
                   "--reason",
                   "I need its topics too",
                   "--wait",
                   "0",
                   "--",
                   ~s(gh repo view "$REPO" --json repositoryTopics)
                 ],
                 cd: elsewhere
               )

      assert output =~ "They change: Script."

      %{edit: edit, changes: [%{field: "script"}]} =
        edit_view(context.username, {:grant, proposed.id})

      {:ok, changed} =
        Sandbox.accept_edit(context.username, {:grant, proposed.id}, edit.proposal.revision)

      assert changed.script == ~s(gh repo view "$REPO" --json repositoryTopics)
      assert changed.dir == proposed.dir
      assert changed.confined
      assert [%{name: "REPO"}] = changed.params
    end
  end

  describe "a change refused before it waits" do
    test "for what it names, what it gives, or nothing to change", context do
      staging(context)

      propose = fn args ->
        mwt(context, ["propose" | args] ++ ["--reason", "r", "--wait", "0"])
      end

      assert {output, 1} = propose.(["network", "--edit", "Prod", "--via", "wg0"])
      assert output =~ ~s(No network is called "Prod")

      assert {output, 1} = propose.(["grant", "--edit", "internet", "--for", "everything"])
      assert output =~ "is MWT's own"

      assert {output, 1} =
               propose.(["network", "--edit", "Staging", "--preset", "x", "--via", "wg0"])

      assert output =~ "--preset starts something new"

      assert {output, 1} = propose.(["network", "--edit", "Staging", "--host", "a.example"])
      assert output =~ "--host isn't for a network"

      assert {output, 1} =
               propose.(["network", "--edit", "Staging", "--destination", "db.staging.corp:5432"])

      assert output =~ "nothing of Staging would change"

      # One still to review is changed by proposing it again under its name.
      assert {_output, 2} =
               propose.([
                 "network",
                 "--name",
                 "Lab",
                 "--for",
                 "The lab",
                 "--destination",
                 "10.1.0.0/16:22"
               ])

      assert {output, 1} = propose.(["network", "--edit", "Lab", "--via", "wg0"])
      assert output =~ "Lab is still to review"
      assert Sandbox.snapshot(context.username).edits == []
    end
  end

  describe "a proposal's words" do
    test "are kept whole, and refused when too long, never cut", context do
      long = String.duplicate("It reads the staging database. ", 30) |> String.trim()
      assert String.length(long) > 280

      assert {_output, 2} =
               mwt(context, [
                 "propose",
                 "network",
                 "--name",
                 "Staging DB",
                 "--for",
                 long,
                 "--destination",
                 "db.staging.corp:5432",
                 "--reason",
                 "r",
                 "--wait",
                 "0"
               ])

      assert %{purpose: ^long} = network(context.username, "staging-db")

      assert {output, 1} =
               mwt(context, [
                 "propose",
                 "network",
                 "--name",
                 "Staging DB 2",
                 "--for",
                 String.duplicate("x", 1_001),
                 "--destination",
                 "db.staging.corp:5432",
                 "--reason",
                 "r",
                 "--wait",
                 "0"
               ])

      assert output =~ "--for is 1001 characters, and MWT takes at most 1000"
      refute network(context.username, "staging-db-2")

      assert {output, 1} =
               mwt(context, [
                 "propose",
                 "network",
                 "--name",
                 String.duplicate("n", 61),
                 "--for",
                 "x",
                 "--destination",
                 "db.staging.corp:5432",
                 "--reason",
                 "r",
                 "--wait",
                 "0"
               ])

      assert output =~ "--name is 61 characters, and MWT takes at most 60"
    end
  end
end
