defmodule MWTClient.LogFile.RedactTest do
  use ExUnit.Case, async: true

  alias MWTClient.LogFile.Redact

  @secret "hunter2-secret"

  defp translate(level \\ :error, message) do
    case Redact.translate(:info, level, :report, message) do
      {:ok, chardata} -> IO.chardata_to_string(chardata)
      {:ok, chardata, _metadata} -> IO.chardata_to_string(chardata)
      other -> other
    end
  end

  describe "shape/1" do
    test "keeps what says what, hides every text" do
      assert inspect(Redact.shape({:unlock, @secret, 42, :ok})) ==
               "{:unlock, #hidden<14 bytes>, 42, :ok}"

      assert inspect(Redact.shape(~c"secret")) == "#hidden<6 characters>"
      assert inspect(Redact.shape(%{token: @secret})) == "%{token: #hidden<14 bytes>}"

      assert inspect(Redact.shape(username: "demo", key: @secret)) ==
               ~s([username: "demo", key: #hidden<14 bytes>])
    end

    test "cuts what is long or deep" do
      shaped = inspect(Redact.shape(Enum.to_list(1..20)))
      assert shaped =~ "#hidden<12 more>"
      assert inspect(Redact.shape({{{{{{:deep}}}}}})) =~ "#hidden<…>"
    end

    test "structs keep their fields, shaped" do
      shaped = Redact.shape(%URI{host: "example.com", path: "/a", port: 443})
      assert %URI{port: 443} = shaped
      refute inspect(shaped) =~ "example.com"
    end
  end

  describe "reason/1 and words/1" do
    test "an error reads as it is" do
      assert Redact.words({:error, :enoent}) == "{:error, :enoent}"
      assert Redact.words({:error, "database is locked"}) == ~s({:error, "database is locked"})

      assert Redact.words({MWTClient.Storage, {:shutdown, {:error, "disk full"}}}) =~
               ~s({:error, "disk full"})

      assert Redact.words(%RuntimeError{message: "the vault is locked"}) =~ "the vault is locked"
    end

    test "but not a secret in it, data a call carried, or bytes that aren't text" do
      assert Redact.words({:error, %{"password" => @secret, "user" => "demo"}}) ==
               ~s({:error, %{"password" => #hidden<14 bytes>, "user" => "demo"}})

      assert Redact.words({:error, %Req.Response{status: 401, body: @secret}}) =~ "status: 401"
      refute Redact.words({:error, %Req.Response{status: 401, body: @secret}}) =~ @secret
      refute Redact.words({:error, [{"authorization", "Bearer " <> @secret}]}) =~ @secret

      assert Redact.words({:timeout, {GenServer, :call, [self(), {:save, @secret}, 5000]}}) =~
               "{:save, #hidden<14 bytes>}"

      assert Redact.words({:error, :crypto.strong_rand_bytes(32)}) =~ "#hidden<32 bytes>"
      assert Redact.words({:error, String.duplicate("a", 1000)}) =~ "… (1000 bytes)"
    end

    test "a match that failed on an error says the error, on data hides it" do
      error = {%MatchError{term: {:error, "database is locked"}}, []}
      assert Redact.words(error) =~ ~s(term: {:error, "database is locked"})

      refute Redact.words({MWTClient.Storage, {:EXIT, {%MatchError{term: @secret}, []}}}) =~
               @secret
    end

    test "a stacktrace keeps its frames, without their arguments" do
      stack = [{MWTClient.Vault, :open, [@secret, "blob"], [file: ~c"lib/vault.ex", line: 9]}]
      refute Redact.words({:function_clause, stack}) =~ @secret
      assert Redact.words({:function_clause, stack}) =~ "MWTClient.Vault, :open, 2"
    end

    test "crash/3 says what, where and what it said, its data hidden" do
      stack = [{MWTClient.Vault, :open, [@secret], [file: ~c"lib/vault.ex", line: 9]}]

      assert Redact.crash(:error, %MatchError{term: {:error, "database is locked"}}, stack) ==
               ~s[MatchError in MWTClient.Vault.open/1 (lib/vault.ex:9): no match of right hand side value: {:error, "database is locked"}]

      assert Redact.crash(:error, %KeyError{key: :x, term: %{token: @secret}}, stack) =~
               "KeyError in MWTClient.Vault.open/1 (lib/vault.ex:9): key :x not found"

      refute Redact.crash(:error, %KeyError{key: :x, term: %{token: @secret}}, stack) =~ @secret

      assert Redact.crash(:exit, {:noproc, {GenServer, :call, [:x, @secret, 5000]}}, []) =~
               "exit: {:noproc"

      refute Redact.crash(:exit, {:noproc, {GenServer, :call, [:x, @secret, 5000]}}, []) =~
               @secret
    end
  end

  describe "translate/4" do
    test "a server's crash keeps its last message's shape, not its data" do
      report = %{
        label: {:gen_server, :terminate},
        name: MWTClient.Vault.Keyring,
        last_message: {:unlock, @secret},
        state: %{key: @secret},
        reason:
          {%FunctionClauseError{module: MWTClient.Vault, function: :open, arity: 1},
           [{MWTClient.Vault, :open, [@secret], [file: ~c"lib/vault.ex", line: 9]}]},
        client_info: :undefined,
        log: [],
        process_label: :undefined
      }

      text = translate({:logger, report})
      assert text =~ "GenServer MWTClient.Vault.Keyring terminating"
      assert text =~ "Last message: {:unlock, #hidden<14 bytes>}"
      assert text =~ "MWTClient.Vault.open/1"
      refute text =~ @secret
    end

    test "a supervisor's report keeps who started a child, not its key" do
      report = [
        supervisor: {:local, MWTClient.Vault.Supervisors},
        errorContext: :start_error,
        reason: {:EXIT, {%MatchError{term: @secret}, []}},
        offender: [
          pid: :undefined,
          id: MWTClient.Storage,
          mfargs: {MWTClient.Storage, :start_link, [[username: "demo", key: @secret]]},
          restart_type: :permanent,
          significant: false,
          shutdown: 5000,
          child_type: :worker
        ]
      ]

      text = translate({{:supervisor, :start_error}, report})
      assert text =~ "MWTClient.Storage.start_link([username: \"demo\", key: #hidden<14 bytes>])"
      refute text =~ @secret
    end

    test "a task's arguments go" do
      report = %{
        name: self(),
        starter: self(),
        function: &MWTClient.Vault.open/2,
        args: [@secret, "blob"],
        reason:
          {%RuntimeError{message: "boom"},
           [{MWTClient.Vault, :open, [@secret, "blob"], [file: ~c"lib/vault.ex", line: 9]}]},
        process_label: :undefined
      }

      text = translate({{Task.Supervisor, :terminating}, report})
      assert text =~ "(RuntimeError) boom"
      refute text =~ @secret
    end

    test "what it doesn't know goes on as it is" do
      assert Redact.translate(:info, :info, :report, {:logger, %{label: {:other, :thing}}}) ==
               :none
    end
  end
end
