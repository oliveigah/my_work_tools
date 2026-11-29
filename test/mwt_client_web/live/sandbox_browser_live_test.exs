defmodule MWTClientWeb.SandboxBrowserLiveTest do
  @moduledoc "A page the VM asks to open in your browser, on the sandbox's pages: its card and its grant."
  use MWTClientWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias MWTClient.Sandbox
  alias MWTClient.Sandbox.{Browser, MwtTools}

  setup %{conn: conn} do
    sign_in(conn)
  end

  defp until(fun) do
    Enum.find_value(1..300, fn _ -> fun.() || (Process.sleep(10) && nil) end) ||
      flunk("it never happened")
  end

  test "its card shows the whole URL and where a login comes back, and only allows it once",
       %{conn: conn, username: username} do
    test = self()
    url = "https://login.example/auth?redirect_uri=http%3A%2F%2F127.0.0.1%3A41234%2F&state=s"
    {:ok, page} = Browser.parse(url)

    assert {:ask, id} =
             MwtTools.ask(username, %{
               grant: :browser,
               tool: "mwt open",
               title: page.site,
               args: %{"url" => url},
               page: page,
               claims: %{agent: "antigravity"},
               apply: fn id ->
                 send(test, {:applied, id})
                 {:done, "It opened in the user's browser."}
               end
             })

    until(fn -> Enum.find(Sandbox.snapshot(username).waiting, &(&1.id == id)) end)
    {:ok, view, _html} = live(conn, ~p"/tools/sandbox/approvals")

    assert has_element?(view, "#approval-#{id}", "Open login.example in your browser")
    assert has_element?(view, "#approval-#{id}", "antigravity")
    assert has_element?(view, "#approval-facts-#{id}", url)
    assert has_element?(view, "#approval-facts-#{id}", "to port 41234 in the VM")
    assert has_element?(view, "#approval-words-#{id}", "a login, which comes back to the VM")

    # Every open asks: nothing to allow for a while.
    refute has_element?(view, "#allow-more-#{id}")
    refute has_element?(view, "#allow-all-#{id}")
    assert has_element?(view, "#deny-#{id}")

    view |> element("#allow-once-#{id}") |> render_click()
    assert_receive {:applied, ^id}
  end

  test "its grant says what opens and how a login comes back, and only asks", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/tools/sandbox/grants/browser")

    assert has_element?(view, "#grant-browser-hooks", "BROWSER")
    assert has_element?(view, "#grant-browser-hooks", "never one on loopback")
    assert has_element?(view, "#grant-kept", "can't be removed")
  end
end
