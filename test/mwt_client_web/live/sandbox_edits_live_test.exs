defmodule MWTClientWeb.SandboxEditsLiveTest do
  @moduledoc """
  A change an agent proposed to what you have, as you review it: on the
  page of what it changes, field by field, with accepting and declining
  it there; linked from its approval card and from the Grants page.
  """
  use MWTClientWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias MWTClient.Sandbox
  alias MWTClient.Sandbox.Server

  setup %{conn: conn} do
    sign_in(conn, "edits-live")
  end

  defp propose(username, ask) do
    Server.call(
      username,
      {:propose,
       Map.merge(
         %{reason: "The task needs it", agent: "claude", thread: "Ship the release", minutes: 30},
         ask
       )}
    )
  end

  defp github_grant(username) do
    {:ok, credential} =
      Sandbox.create_resource(username, :credential, %{
        "name" => "GitHub",
        "purpose" => "A GitHub token",
        "source" => "stored",
        "adapter" => "github",
        "env" => "GH_TOKEN",
        "value" => "ghp_real"
      })

    {:ok, grant} =
      Sandbox.create_grant(username, %{
        "kind" => "token",
        "credential" => credential.id,
        "name" => "GitHub API",
        "purpose" => "gh against the API",
        "hosts" => "api.github.com"
      })

    {:ok, grant} = Sandbox.turn_on(username, grant.id, 60)
    grant
  end

  test "a grant's page shows the change field by field; accepting applies it", %{
    conn: conn,
    username: username
  } do
    grant = github_grant(username)

    {:ok, ask} =
      propose(username, %{
        grant: "grant",
        edit: "GitHub API",
        hosts: ["api.github.com", "uploads.github.com"],
        purpose: "gh against the API, and release assets"
      })

    # Its card links to the page, and offers no switch.
    {:ok, approvals, _html} = live(conn, ~p"/tools/sandbox/approvals")

    assert has_element?(
             approvals,
             "#approval-#{ask.id}",
             "Review changes to GitHub API, proposed by claude"
           )

    assert has_element?(approvals, "#review-note-#{ask.id}", "Nothing of it applies")
    refute has_element?(approvals, "#activation-form-#{ask.id}")
    approvals |> element("#review-ask-#{ask.id}") |> render_click()
    assert_patch(approvals, ~p"/tools/sandbox/grants/#{grant.id}")

    {:ok, page, _html} = live(conn, ~p"/tools/sandbox/grants/#{grant.id}")
    assert has_element?(page, "#edit-review", "claude proposes changes to this grant")
    assert has_element?(page, "#edit-review-reason", "The task needs it")
    assert has_element?(page, "#edit-review-thread", "Ship the release")
    assert has_element?(page, "#edit-review-live", "It is on")
    assert has_element?(page, "#edit-change-hosts", "+ uploads.github.com")
    assert has_element?(page, "#edit-change-purpose", "and release assets")
    refute has_element?(page, "#edit-change-name")

    # Its settings show the grant as it is until you accept.
    assert has_element?(page, "#grant-detail-#{grant.id}", "gh against the API")

    page |> element("#edit-accept") |> render_click()
    refute has_element?(page, "#edit-review")

    changed = Enum.find(Sandbox.snapshot(username).grants, &(&1.id == grant.id))
    assert changed.hosts == ["api.github.com", "uploads.github.com"]
    assert changed.purpose == "gh against the API, and release assets"
    assert changed.state == :on
  end

  test "declined on its page, the grant stays as it was", %{conn: conn, username: username} do
    grant = github_grant(username)
    {:ok, _ask} = propose(username, %{grant: "grant", edit: grant.id, carriers: ["X-Token"]})

    {:ok, page, _html} = live(conn, ~p"/tools/sandbox/grants/#{grant.id}")
    assert has_element?(page, "#edit-change-carriers", "+ x-token")
    page |> element("#edit-decline") |> render_click()
    refute has_element?(page, "#edit-review")

    assert Sandbox.snapshot(username).edits == []

    assert %{carriers: []} =
             Enum.find(Sandbox.snapshot(username).grants, &(&1.id == grant.id))
  end

  test "a network's page shows its change, and the Grants page links to it", %{
    conn: conn,
    username: username
  } do
    {:ok, network} =
      Sandbox.create_resource(username, :network, %{
        "name" => "Staging",
        "purpose" => "The staging network",
        "destinations" => "db.staging.corp:5432"
      })

    {:ok, _ask} = propose(username, %{grant: "network", edit: "Staging", resolver: "10.8.0.1"})

    {:ok, catalog, _html} = live(conn, ~p"/tools/sandbox/grants?tab=all")
    assert has_element?(catalog, "#edits-to-review", "Changes agents proposed")
    catalog |> element("#edits-to-review-network-staging") |> render_click()
    assert_patch(catalog, ~p"/tools/sandbox/resources/network/#{network.id}")

    {:ok, page, _html} = live(conn, ~p"/tools/sandbox/resources/network/#{network.id}")
    assert has_element?(page, "#edit-review", "claude proposes changes to this network")
    assert has_element?(page, "#edit-change-resolver", "10.8.0.1")
    assert has_element?(page, "#edit-change-resolver", "empty")

    page |> element("#edit-accept") |> render_click()
    refute has_element?(page, "#edit-review")

    assert %{resolver: "10.8.0.1"} =
             Enum.find(Sandbox.snapshot(username).networks, &(&1.id == network.id))
  end

  test "a change whose script runs on your machine says what deserves a second look", %{
    conn: conn,
    username: username
  } do
    {:ok, ask} =
      propose(username, %{
        grant: "machine",
        name: "issue",
        purpose: "Opens an issue in a repository",
        script: ~s(gh issue create -R "$REPO" --title "$TITLE"),
        params: ["REPO:word:the repository", "TITLE:text:the title"],
        dir: "/nowhere"
      })

    grant = Enum.find(Sandbox.snapshot(username).grants, &(&1.id == ask.grant_id))
    {:ok, _} = Sandbox.review(username, grant.id, :keep_off, grant.proposal.revision)

    {:ok, _ask} =
      propose(username, %{
        grant: "machine",
        edit: "issue",
        script: ~s(gh issue create -R "$REPO" --title $TITLE --label bug)
      })

    {:ok, page, _html} = live(conn, ~p"/tools/sandbox/grants/#{grant.id}")
    assert has_element?(page, "#edit-review", "claude proposes changes to this fixed call")
    # One line each: now, and as proposed.
    assert has_element?(
             page,
             "#edit-change-script",
             ~s(Now gh issue create -R "$REPO" --title "$TITLE")
           )

    assert has_element?(
             page,
             "#edit-change-script",
             ~s(Proposed gh issue create -R "$REPO" --title $TITLE --label bug)
           )

    assert has_element?(page, "#edit-review-hints", "outside double quotes")
  end
end
