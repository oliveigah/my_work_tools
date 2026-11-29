defmodule MWTClient.Sandbox.ExplainTest do
  @moduledoc """
  `mwt why` on whole requests (`MWTClient.Sandbox.Explain`): how one would
  be decided now, sending nothing; the last decisions on the VM's own
  requests; one of them by id. Each from a list of what may be shown: no
  value, no placeholder, no body, nothing of the firewall's workings.
  """
  use MWTClient.PolicyCase, async: true

  alias MWTClient.Sandbox
  alias MWTClient.Sandbox.{Approval, Channel, Credential, Event, Explain, Made}

  doctest MWTClient.Sandbox.Overlaps

  @google "gcloud auth print-access-token"

  defp google(id, hosts, state) do
    grant = %Grant{
      id: id,
      name: id,
      kind: :token,
      preset: "google",
      source: {:minted, @google},
      placeholder: "ya29.mwt_" <> id,
      hosts: hosts
    }

    case state do
      :auto -> %{grant | state: :on, allowances: [allowance(:all, nil)]}
      :ask -> %{grant | state: :on}
      :off -> Grant.put_down(grant)
    end
  end

  defp internet, do: %{Grant.internet() | state: :on, allowances: [allowance(:all, nil)]}

  defp world(grants, opts \\ []) do
    {grants, _} = Credential.migrate(grants, [])

    %{
      snapshot: snapshot(grants) |> Map.put(:locks, Keyword.get(opts, :locks, %{})),
      isolated: Keyword.get(opts, :isolated, false),
      now: @now
    }
  end

  describe "a request not made yet" do
    test "names each grant's say over each resource, the most permissive giving" do
      world =
        world([
          google("google-all", ["*.googleapis.com"], :auto),
          google("cloud-storage", ["storage.googleapis.com"], :off),
          internet()
        ])

      explain = fn world ->
        {:ok, text} =
          Explain.request(
            "https://storage.googleapis.com/upload/b/o?x=1",
            "post",
            "google-all",
            world
          )

        text
      end

      text = explain.(world)

      assert text =~
               "POST https://storage.googleapis.com/upload/b/o?x=1, carrying the credential google-all"

      assert text =~ "The credential google-all:"
      assert text =~ "google-all (google-all): yes, on, auto-approved"
      assert text =~ "cloud-storage (cloud-storage): nothing, off"
      assert text =~ "The network internet:"
      assert text =~ "Internet (network, internet): yes"
      # Off, it has no say: the one on gives it.
      assert text =~ "Decision: goes through, with google-all's value."
      refute text =~ "ya29.mwt"

      # None on over the credential: refused, naming each one to ask for.
      off =
        world([
          google("google-all", ["*.googleapis.com"], :off),
          google("cloud-storage", ["storage.googleapis.com"], :off),
          internet()
        ])

      text = explain.(off)
      assert text =~ "Decision: refused"
      assert text =~ "mwt request google-all"
      assert text =~ "mwt request cloud-storage"
    end

    test "names the network's grant too: the credential's alone doesn't send it" do
      world = world([google("google-all", ["*.googleapis.com"], :auto), Grant.internet()])

      {:ok, text} =
        Explain.request("https://bigquery.googleapis.com/q", nil, "google-all", world)

      assert text =~ "google-all (google-all): yes, on, auto-approved"
      assert text =~ "Internet (network, internet): nothing, off"
      assert text =~ "Decision: refused: Internet (internet) would give it, and is off."
      assert text =~ "mwt request internet"
    end

    test "goes through with no credential where the Internet lets it" do
      {:ok, text} = Explain.request("https://pypi.org/simple/", nil, nil, world([internet()]))
      assert text =~ "GET https://pypi.org/simple/, carrying no credential"
      assert text =~ "Decision: goes through."
    end

    test "says a lock is the user's to lift, and asking won't" do
      world =
        world([google("google-all", ["*.googleapis.com"], :auto), internet()],
          locks: %{{:credential, "google-all"} => %{you: @now}}
        )

      {:ok, text} = Explain.request("https://bigquery.googleapis.com/q", nil, "google-all", world)
      assert text =~ "locked by the user"
      assert text =~ "only they can unlock it"
    end

    test "names a credential that doesn't exist, and a target that isn't a URL" do
      world = world([internet()])
      assert {:error, message} = Explain.request("https://x.example/", nil, "nope", world)
      assert message =~ "No credential nope"
      assert {:error, _} = Explain.request("ftp://x.example/", nil, nil, world)
    end

    test "shows the path made safe, never a control character" do
      {:ok, text} = Explain.request("https://x.example/a%1Bb", nil, nil, world([internet()]))
      refute text =~ <<27>>
    end
  end

  describe "overlaps" do
    test "only grants over the same network overlap, a name and a range maybe" do
      lan = %Grant{
        id: "lan",
        name: "LAN",
        kind: :network,
        destinations: ["10.0.0.0/8", "db.corp.example:5432"]
      }

      part = fn id, destinations ->
        %Grant{
          id: id,
          name: id,
          kind: :network,
          network: "lan",
          scope: destinations,
          destinations: destinations
        }
      end

      lab = part.("lan-lab", ["10.20.0.0/16"])
      wiki = part.("lan-wiki", ["wiki.corp.example:443"])

      # Another network, and a credential, are other resources: a use that
      # goes through both needs each.
      vpn = %Grant{id: "vpn", name: "VPN", kind: :network, destinations: ["10.20.0.0/16"]}

      token = %Grant{
        id: "dl",
        name: "Datalake",
        kind: :token,
        credential: "dl",
        hosts: ["internal.corp.example"]
      }

      assert [%{grant: %{id: "lan-lab"}, may?: false}, %{grant: %{id: "lan-wiki"}, may?: true}] =
               MWTClient.Sandbox.Overlaps.of(lan, [lan, lab, vpn, wiki, token])

      assert MWTClient.Sandbox.Overlaps.of(token, [lan, lab, vpn, wiki, token]) == []
    end
  end

  describe "the last decisions" do
    test "lists what was refused, denied or waits, newest first, since the VM started" do
      grants = [google("cloud-storage", ["storage.googleapis.com"], :ask)]

      events = [
        %Event{
          id: "event-2",
          at: @later,
          outcome: :refused,
          host: "storage.googleapis.com",
          method: "POST",
          path: "/upload",
          grant_id: "cloud-storage",
          summary: "x"
        },
        %Event{
          id: "event-1",
          at: @earlier,
          outcome: :refused,
          host: "old.example",
          method: "GET",
          path: "/",
          summary: "x"
        },
        %Event{
          id: "event-3",
          at: @later,
          outcome: :firewall,
          host: "paste.example",
          summary: "rule saw it"
        },
        %Event{id: "event-4", at: @later, outcome: :read, host: "pypi.org", summary: "read"}
      ]

      waiting = [
        %Approval{
          id: "approval-1",
          kind: :request,
          title: "GET h/",
          grant_id: "cloud-storage",
          requested_at: @now,
          deadline: @later
        }
      ]

      text = Explain.recent(events, waiting, grants, @now)
      assert text =~ "event-2"
      assert text =~ "refused  POST storage.googleapis.com/upload  · cloud-storage"
      assert text =~ "approval-1"
      assert text =~ "waiting  GET h/  · asks cloud-storage"
      refute text =~ "event-1"
      refute text =~ "paste.example"
      refute text =~ "rule saw it"
      refute text =~ "event-4"
      [_header, first | _] = String.split(text, "\n")
      assert first =~ "event-2"
    end

    test "says when there is nothing" do
      assert Explain.recent([], [], []) =~ "Nothing refused"
    end

    # A client with a CA of its own, or a pinned certificate: only the user
    # can let it through, unread.
    test "lists TLS that failed for MWT reading it, with what the user can do" do
      failed = %Event{
        id: "event-9",
        at: @later,
        outcome: :read_failed,
        host: "pinned.example",
        port: 443,
        summary: "pinned.example: the client refused MWT's certificate · nothing went out"
      }

      text = Explain.recent([failed], [], [], @now)
      assert text =~ "event-9"
      assert text =~ "TLS failed, MWT reading it"
      assert text =~ "Don't read"
      assert text =~ "pinned.example"

      # By its id: what failed, not a dry run of what a request may do.
      world = %{snapshot: MWTClient.Sandbox.Policy.snapshot([]), isolated: false, now: @now}
      assert {:ok, why} = Explain.decision(failed, world)
      assert why =~ "event-9: TLS failed, MWT reading it"
      assert why =~ "the client refused MWT's certificate"
      refute why =~ "dry run"
    end
  end

  describe "a refusal, in words" do
    # A JWT placeholder as MWT writes one, for a signed JWT.
    defp jwt_placeholder do
      [%{"alg" => "RS256"}, %{"aud" => "https://box.example.com/*"}]
      |> Enum.map(&Base.url_encode64(Jason.encode!(&1), padding: false))
      |> Enum.concat(["c2ln"])
      |> Enum.join(".")
      |> Made.jwt_placeholder()
    end

    defp made(placeholder, until) do
      %Made{
        placeholder: placeholder,
        grant_id: "box",
        name: "Box's JWT signed as box@p.iam.gserviceaccount.com for box.example.com",
        account: "box@p.iam.gserviceaccount.com",
        hosts: ["box.example.com"],
        carriers: ["authorization"],
        until: until,
        source: :fixed
      }
    end

    # The kinds of `Policy.refusal()`, as its type lists them.
    defp refusal_kinds do
      {:ok, types} = Code.Typespec.fetch_types(Policy)

      [alternatives] =
        for {:type, {:refusal, {:type, _, :union, alternatives}, []}} <- types,
            do: alternatives

      for alternative <- alternatives, uniq: true do
        case alternative do
          {:atom, _, kind} -> kind
          {:type, _, :tuple, [{:atom, _, kind} | _]} -> kind
        end
      end
    end

    test "every refusal the policy makes has words of its own, and none shows a placeholder" do
      grant = google("box", ["box.example.com"], :auto)
      made = made(jwt_placeholder(), @later)

      refusals = [
        :reserved,
        :private,
        :internet_off,
        :multiple_grants,
        {:wrong_host, grant},
        {:made_elsewhere, made},
        {:made_stale, made},
        {:made_stale, nil},
        {:not_a_carrier, grant, ["x-other"], ["authorization"]},
        {:grant_off, grant},
        {:network_down, grant},
        {:host_blocked, "lan", :default},
        {:host_blocked, "lan", "x.example"},
        {:outside, grant},
        {:outside, "lan"},
        {:excepted, grant, "x.example"},
        {:plain_http, grant},
        {:ambiguous_path, grant},
        {:name_a_grant, ["a"]},
        {:no_such_grant, ["a"]},
        {:fixed_script, grant},
        :no_mwt_grant,
        {:locked, {:credential, "box"}, grant},
        {:uncovered, grant}
      ]

      # A refusal added to the policy needs words here first.
      kinds = Enum.map(refusals, &if(is_tuple(&1), do: elem(&1, 0), else: &1))
      assert Enum.sort(Enum.uniq(kinds)) == Enum.sort(refusal_kinds())

      for {refusal, kind} <- Enum.zip(refusals, kinds) do
        words = Explain.refusal_words(refusal)
        refute words =~ "no words for", "#{kind} has no words of its own"
        refute words =~ made.placeholder
        refute words =~ grant.placeholder
      end

      # One with no words yet says only its kind.
      assert Explain.refusal_words({:new_kind, made}) ==
               "a refusal MWT has no words for (new_kind)"
    end

    test "a request carrying a value MWT no longer holds is explained without its placeholder" do
      placeholder = jwt_placeholder()
      world = world([google("box", ["box.example.com"], :auto), internet()])
      world = put_in(world.snapshot[:made], [made(placeholder, @earlier)])

      request = %{
        scheme: "https",
        host: "box.example.com",
        method: "GET",
        path: "/health",
        headers: [{"authorization", "Bearer " <> placeholder}],
        body: ""
      }

      text = Explain.record(request, world)
      assert text =~ "Decision: refused: Box's JWT signed as box@p.iam.gserviceaccount.com"
      assert text =~ "no longer holds"
      refute text =~ placeholder
    end

    test "a decision an older MWT kept with a placeholder in it is shown without it" do
      grant = google("box", ["box.example.com"], :auto)
      placeholder = jwt_placeholder()

      kept =
        "GET https://box.example.com/health, carrying no credential\n" <>
          ~s(Decision: refused: {:made_stale, %Made{placeholder: "#{placeholder}"}} ) <>
          ~s(and #{grant.placeholder}.)

      event = %Event{
        id: "event-1",
        at: @now,
        outcome: :refused,
        host: "box.example.com",
        details: [Explain.record_section(kept)],
        summary: "x"
      }

      assert {:ok, text} = Explain.decision(event, world([grant]))
      assert text =~ "As decided then"
      assert text =~ "(a placeholder)"
      refute text =~ placeholder
      refute text =~ grant.placeholder
    end
  end

  describe "through the agent channel" do
    setup do
      %{username: username} = MWTClient.VaultHelpers.unlocked_identity("explain")
      %{username: username}
    end

    test "mwt why URL decides a request without sending it, and mwt why --recent lists what was refused",
         %{username: username} do
      {:ok, grant} =
        Sandbox.create_grant(username, %{
          "kind" => "token",
          "name" => "GitHub",
          "purpose" => "Read klife",
          "hosts" => "api.github.com",
          "env" => "GH_TOKEN",
          "value" => "ghp_real_value_0123456789"
        })

      assert {0, text} =
               Channel.answer(
                 "why",
                 %{"target" => "https://api.github.com/user", "with" => grant.credential},
                 username
               )

      assert text =~ "GitHub (github): nothing, off"
      assert text =~ "Decision: refused"
      refute text =~ grant.placeholder
      refute text =~ "ghp_real_value"

      # A request the proxy refused shows among the last decisions.
      request = %{
        host: "api.github.com",
        method: "GET",
        path: "/user",
        headers: [{"authorization", "token " <> grant.placeholder}],
        body: ""
      }

      assert text =~ "Dry run"
      assert {:deny, 403, body} = Sandbox.Server.call(username, {:authorize, request})
      # The refusal names its decision, for mwt why to give back as made.
      assert %{"decision" => "event-" <> _ = id, "why" => "mwt why " <> id} = Jason.decode!(body)

      assert {0, text} = Channel.answer("why", %{"recent" => true}, username)
      assert text =~ "refused  GET api.github.com/user  · GitHub"
      assert text =~ id

      # Turned on since, the decision given back is still the one made then.
      {:ok, _} = Sandbox.turn_on(username, grant.id, 60, :all)
      assert {0, text} = Channel.answer("why", %{"target" => id}, username)
      assert text =~ "As decided then"
      assert text =~ "GitHub (github): nothing, off"
      assert text =~ "Decision: refused"
      refute text =~ "Dry run"
      refute text =~ grant.placeholder
    end
  end
end
