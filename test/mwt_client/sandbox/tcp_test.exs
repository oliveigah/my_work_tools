defmodule MWTClient.Sandbox.TcpTest do
  @moduledoc """
  How MWT can read a TCP connection, from its first bytes
  (`MWTClient.Sandbox.Egress.Tcp`): a ClientHello's host name and
  protocols, as a real client writes them and as the VM could bend them.
  """
  use ExUnit.Case, async: true

  alias MWTClient.Sandbox.Egress.Tcp

  # A ClientHello with these extensions, in this order.
  defp hello(extensions) do
    body = IO.iodata_to_binary(extensions)
    hello = <<3, 3, 0::256, 0, 2::16, 0x13, 0x01, 1, 0, byte_size(body)::16, body::binary>>
    handshake = <<1, byte_size(hello)::24, hello::binary>>
    <<0x16, 3, 1, byte_size(handshake)::16, handshake::binary>>
  end

  defp sni(name) do
    entry = <<0, byte_size(name)::16, name::binary>>
    <<0::16, byte_size(entry) + 2::16, byte_size(entry)::16, entry::binary>>
  end

  defp alpn(protocols) do
    list = for p <- protocols, into: "", do: <<byte_size(p), p::binary>>
    <<16::16, byte_size(list) + 2::16, byte_size(list)::16, list::binary>>
  end

  # An extension MWT doesn't read (supported_versions), to skip over.
  @other <<43::16, 3::16, 2, 3, 4>>

  # What Erlang's own client sends, to be sure of real bytes. The waits are
  # long, as a loaded run can starve the client for seconds; closing the
  # socket once the hello came ends it.
  defp real_hello(options) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listen)

    spawn(fn ->
      _ = :ssl.connect(~c"127.0.0.1", port, [verify: :verify_none] ++ options, 30_000)
    end)

    {:ok, socket} = :gen_tcp.accept(listen, 30_000)
    {:ok, data} = :gen_tcp.recv(socket, 0, 30_000)
    :gen_tcp.close(socket)
    data
  end

  test "a ClientHello's name and protocols, wherever its extensions put them" do
    assert Tcp.first(hello([sni("API.Example.com"), @other, alpn(["h2", "http/1.1"])])) ==
             {:tls, %{name: "api.example.com", alpn: ["h2", "http/1.1"]}}

    assert Tcp.first(hello([alpn(["http/1.1"]), @other, sni("example.com")])) ==
             {:tls, %{name: "example.com", alpn: ["http/1.1"]}}

    assert Tcp.first(hello([@other])) == {:tls, %{name: nil, alpn: nil}}

    # As a real client writes it.
    assert {:tls, %{name: "api.example.com", alpn: ["h2", "http/1.1"]}} =
             Tcp.first(
               real_hello(
                 server_name_indication: ~c"api.example.com",
                 alpn_advertised_protocols: ["h2", "http/1.1"]
               )
             )

    assert {:tls, %{name: nil, alpn: nil}} =
             Tcp.first(real_hello(server_name_indication: :disable))
  end

  # Read from its first record only, a hello split in two would name no
  # host, and pass the rules that go by its name.
  test "a ClientHello split over TLS records names its host all the same" do
    <<0x16, 3, 1, _length::16, handshake::binary>> =
      hello([@other, sni("admin.corp.example"), alpn(["http/1.1"])])

    <<one::binary-size(20), two::binary>> = handshake
    split = <<0x16, 3, 1, 20::16, one::binary, 0x16, 3, 1, byte_size(two)::16, two::binary>>

    assert Tcp.first(split) == {:tls, %{name: "admin.corp.example", alpn: ["http/1.1"]}}

    # Its records not all there yet: not read as one that names nothing,
    # nor as bytes that aren't TLS.
    assert Tcp.first(binary_part(split, 0, 30)) == :bad_hello

    # One byte per record, as far as MWT reads.
    bytewise = for <<byte <- handshake>>, into: "", do: <<0x16, 3, 1, 1::16, byte>>
    assert {:tls, %{name: "admin.corp.example"}} = Tcp.first(bytewise)
  end

  test "TLS whose ClientHello MWT can't read whole is told apart from bytes that aren't TLS" do
    # Past 64 KiB (a padding extension makes it so), in records of 16 KiB.
    padding = <<21::16, 65_496::16, 0::size(65_496 * 8)>>
    <<0x16, 3, 1, _length::16, handshake::binary>> = hello([padding, sni("a.example")])
    assert byte_size(handshake) > 64 * 1024
    assert Tcp.first(records(handshake)) == :bad_hello

    # Cut short, or another handshake message.
    assert Tcp.first(<<0x16, 3, 1, 0, 5, 1, 2>>) == :bad_hello
    assert Tcp.first(<<0x16, 3, 1, 0, 5, 2, 0, 0, 1, 0>>) == :bad_hello
    assert Tcp.readable(:bad_hello) == {:no, :bad_hello}
  end

  defp records(<<record::binary-size(16_384), rest::binary>>) when rest != "",
    do: records(record) <> records(rest)

  defp records(record), do: <<0x16, 3, 1, byte_size(record)::16, record::binary>>

  test "a name ending in the root's dot is the same name without it" do
    assert {:tls, %{name: "blocked.example.com"}} =
             Tcp.first(hello([sni("Blocked.Example.COM.")]))

    assert {:tls, %{name: nil}} = Tcp.first(hello([sni("blocked.example.com..")]))
    assert {:tls, %{name: nil}} = Tcp.first(hello([sni(".")]))
  end

  test "the first bytes are TLS, nothing, or anything else" do
    assert Tcp.first("") == :silent
    assert Tcp.first("GET / HTTP/1.1\r\n\r\n") == :other
    assert Tcp.first("SSH-2.0-OpenSSH_9.6\r\n") == :other
  end

  test "MWT reads TLS that names a host and offers HTTP/1.1, HTTP/2 or nothing; else says why not" do
    readable = fn extensions -> Tcp.readable(Tcp.first(hello(extensions))) end

    assert readable.([sni("example.com")]) == :ok
    assert readable.([sni("example.com"), alpn(["h2", "http/1.1"])]) == :ok
    assert readable.([sni("example.com"), alpn(["http/1.1"])]) == :ok
    assert readable.([sni("example.com"), alpn(["h2"])]) == :ok
    assert readable.([sni("example.com"), alpn(["imap"])]) == {:no, {:protocols, ["imap"]}}
    assert readable.([alpn(["http/1.1"])]) == {:no, :no_name}
    assert Tcp.readable(:silent) == {:no, :silent}
    assert Tcp.readable(:other) == {:no, :not_tls}
  end
end
