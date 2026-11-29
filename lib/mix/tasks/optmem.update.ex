defmodule Mix.Tasks.Optmem.Update do
  @shortdoc "Moves the vendored OptMem to another commit"
  @moduledoc """
  Takes OptMem's `memo` at a commit of its repository, as it is, into
  `priv/optmem/memo`, and rewrites `scripts/optmem.pin` with the commit and
  the file's digest:

      mix optmem.update 1fb164cf39028047781f72ac3bb1e5a691c1dcb0

  A full commit id only: a branch moves, and the pin names what was read.
  It runs nothing of OptMem's. Then read the change (`git diff
  priv/optmem/memo`): every agent in the VM runs it, and MWT reads the
  memory it writes (`MWTClient.Sandbox.Memory`, its 320-byte records), so
  a new format there is MWT's to follow first. Then `mix test
  test/mwt_client/sandbox/memory_test.exs`.
  """
  use Mix.Task

  @pin "scripts/optmem.pin"
  @memo "priv/optmem/memo"

  @impl true
  def run([revision]) do
    unless revision =~ ~r/\A[0-9a-f]{40}\z/,
      do: Mix.raise("Name the commit by its full id, 40 hex characters: a branch moves.")

    pin = MWTClient.Sandbox.Memory.pin()
    {:ok, _} = Application.ensure_all_started(:req)

    url =
      String.replace_prefix(
        pin["REPOSITORY"],
        "https://github.com/",
        "https://raw.githubusercontent.com/"
      ) <>
        "/#{revision}/memo"

    body =
      case Req.get(url, retry: false, decode_body: false, receive_timeout: 30_000) do
        {:ok, %{status: 200, body: body}} when is_binary(body) and body != "" -> body
        {:ok, %{status: status}} -> Mix.raise("#{url} answered #{status}.")
        {:error, error} -> Mix.raise("#{url} couldn't be read: #{Exception.message(error)}")
      end

    unless String.starts_with?(body, "#!/usr/bin/env python3"),
      do: Mix.raise("#{url} isn't OptMem's memo: it doesn't start as a Python script.")

    digest = :crypto.hash(:sha256, body) |> Base.encode16(case: :lower)
    File.write!(@memo, body)
    File.chmod!(@memo, 0o755)

    text =
      File.read!(@pin)
      |> String.replace(~r/^REVISION=.*$/m, "REVISION=" <> revision)
      |> String.replace(~r/^MEMO_SHA256=.*$/m, "MEMO_SHA256=" <> digest)

    File.write!(@pin, text)

    Mix.shell().info(
      "OptMem #{String.slice(pin["REVISION"], 0, 7)} -> #{String.slice(revision, 0, 7)}: " <>
        "#{@memo}, #{byte_size(body)} bytes, sha256 #{digest}. Read git diff #{@memo} before you commit it."
    )
  end

  def run(_args), do: Mix.raise("Use: mix optmem.update REVISION")
end
