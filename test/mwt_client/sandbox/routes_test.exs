defmodule MWTClient.Sandbox.RoutesTest do
  @moduledoc """
  The interface this machine routes an address through
  (`MWTClient.Sandbox.Routes`), which a network grant's way out is checked
  against, and the form's checks of a private network's fields.
  """
  use ExUnit.Case, async: true

  alias MWTClient.Sandbox
  alias MWTClient.Sandbox.Routes

  doctest Routes

  test "loopback is routed through an interface of its own, read from the system" do
    assert is_binary(Routes.via({127, 0, 0, 1}))
    # Kept a moment: asked again, the same.
    assert Routes.via({127, 0, 0, 1}) == Routes.via({127, 0, 0, 1})
  end

  # A VPN that routes by policy (Tailscale's table 52, wg-quick's own
  # table) keeps its routes out of the main table: they are this
  # machine's networks all the same.
  test "the networks are every table's, a policy-routed VPN's included" do
    output =
      ~s([{"dst":"default","gateway":"192.168.1.1","dev":"wlan0"},) <>
        ~s({"dst":"192.168.1.0/24","dev":"wlan0"},) <>
        ~s({"dst":"100.64.0.0/10","dev":"tailscale0","table":"52"},) <>
        ~s({"dst":"default","dev":"wg0","table":"51820"},) <>
        ~s({"type":"local","dst":"127.0.0.0/8","dev":"lo","table":"local"}])

    assert Routes.routes(output) == [
             {{192, 168, 1, 0}, 24},
             {{100, 64, 0, 0}, 10},
             {{127, 0, 0, 0}, 8}
           ]

    # Read from the system: loopback is one of them wherever it is read.
    if match?({:unix, os} when os in [:linux, :darwin], :os.type()),
      do: assert({{127, 0, 0, 0}, 8} in Routes.networks())
  end

  test "a connection is bound to its way out only where the system can bind one" do
    assert Routes.options(nil) == []

    case :os.type() do
      {:unix, :linux} -> assert Routes.options("wg0") == [bind_to_device: "wg0"]
      _other -> assert Routes.options("wg0") == []
    end
  end

  test "a network grant's DNS server and way out are checked as the form takes them" do
    %{username: username} = MWTClient.VaultHelpers.unlocked_identity("routes")

    base = %{
      "kind" => "network",
      "name" => "Corp",
      "purpose" => "The company's network",
      "destinations" => "*.corp.example:443\n10.0.0.0/8"
    }

    assert {:error, %{resolver: _}} =
             Sandbox.create_grant(username, Map.put(base, "resolver", "dns.corp.example"))

    assert {:error, %{anchor: _}} =
             Sandbox.create_grant(username, Map.put(base, "anchor", "wg0; rm -rf /"))

    assert {:ok, grant} =
             Sandbox.create_grant(
               username,
               Map.merge(base, %{"resolver" => " 10.8.0.1:5353 ", "anchor" => "wg0"})
             )

    assert {grant.resolver, grant.anchor} == {"10.8.0.1:5353", "wg0"}
    assert grant.destinations == ["*.corp.example:443", "10.0.0.0/8"]
  end
end
