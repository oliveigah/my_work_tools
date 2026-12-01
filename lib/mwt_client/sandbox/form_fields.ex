defmodule MWTClient.Sandbox.FormFields do
  @moduledoc """
  The fields of each thing you add, as its form, a preset and an agent's
  proposal name them (`mwt propose … --set FIELD=VALUE`): one list per
  thing, read by `MWTClient.Sandbox.Server.Grants.build_grant/3` and the
  resources' builders, so a preset or a proposal can set any field the
  form has, and nothing the form doesn't.

  The things:

    * `:credential` - a credential, a resource: what it is, the service it
      is for (`adapter`), how its value is made, how tools in the VM find
      its placeholder, and what its adapter takes (a GitHub App's ids, a
      Google login file or metadata server);
    * `:network` - a network, a resource: its destinations, the DNS
      server for their names, the interface they are reached through;
    * `:credential_grant` - a grant over a credential: where its value may
      go (`hosts`), in which headers, what it narrows by (`attributes`),
      the service accounts MWT signs JWTs as for it;
    * `:network_grant` - a grant over a network: all of it, or the
      destinations it lists, but the hosts it leaves out (`except`);
    * `:request_action` - a request MWT sends with a credential's value;
    * `:command_action` - a saved command on your machine.

  Some fields are yours alone (`yours/0`): the value, how a grant starts
  and how its uses are approved, whether it covers what MWT can't read,
  and whatever puts a real value within reach of your machine's scripts.
  An agent never sets them: a proposal naming one is refused. Which
  resource a grant or an action is over, and what kind it is, come from
  the command itself, not from a field.
  """

  alias MWTClient.Sandbox.{Credential, Grant, Network}

  @type thing ::
          :credential
          | :network
          | :credential_grant
          | :network_grant
          | :request_action
          | :command_action

  @fields %{
    credential: ~w(name purpose adapter source mint mint_per keep_minutes prefix env file_env
                   git app_id installation_id present_metadata present_project present_email
                   present_login present_id_header),
    network: ~w(name purpose destinations resolver anchor),
    credential_grant: ~w(name purpose hosts carriers signs_as attributes),
    network_grant: ~w(name purpose destinations except),
    request_action: ~w(name purpose method url headers body params schema),
    command_action: ~w(name purpose script dir params schema)
  }

  @yours ~w(value start state covers_unread confined with writes_dir)

  @doc """
  The fields `thing` has, as its form names them.

      iex> "app_id" in MWTClient.Sandbox.FormFields.of(:credential)
      true
      iex> "hosts" in MWTClient.Sandbox.FormFields.of(:credential)
      false
  """
  @spec of(thing()) :: [String.t()]
  def of(thing), do: Map.fetch!(@fields, thing)

  @doc "The fields only you set, on any thing."
  @spec yours() :: [String.t()]
  def yours, do: @yours

  @doc """
  `set`, fields an agent or a preset gives for `thing`, checked: `:ok`, or
  why not, naming the first field that is yours or that `thing` doesn't
  have.

      iex> alias MWTClient.Sandbox.FormFields
      iex> FormFields.check(:credential, %{"app_id" => "Iv23li", "installation_id" => "12"})
      :ok
      iex> FormFields.check(:credential, %{"value" => "ghp_x"})
      {:error, "value is yours to set, as you review it."}
      iex> FormFields.check(:network, %{"hosts" => "a.example"})
      {:error, "A network has no field hosts. Its fields: name, purpose, destinations, resolver, anchor."}
  """
  @spec check(thing(), map()) :: :ok | {:error, String.t()}
  def check(thing, set) when is_map(set) do
    fields = of(thing)

    Enum.find_value(Enum.sort(Map.keys(set)), :ok, fn field ->
      cond do
        field in @yours ->
          {:error, "#{field} is yours to set, as you review it."}

        field not in fields ->
          {:error,
           "#{String.capitalize(name(thing))} has no field #{field}. Its fields: " <>
             Enum.join(fields, ", ") <> "."}

        true ->
          nil
      end
    end)
  end

  @doc """
  The form fields of a grant, an action or a resource you have, as its
  form shows them when you edit it, every value a text: what an edit, yours
  or one an agent proposes (`MWTClient.Sandbox.Edit`), starts from.
  """
  @spec current(Grant.t() | Credential.t() | Network.t()) :: %{String.t() => String.t() | nil}
  def current(%Credential{} = credential) do
    %{
      "name" => credential.name,
      "purpose" => credential.purpose,
      "source" => if(match?({:minted, _}, credential.source), do: "minted", else: "stored"),
      "mint" =>
        case credential.source do
          {:minted, command} -> command
          _stored -> ""
        end,
      "env" => Enum.join(credential.env, ", "),
      "file_env" => Enum.join(credential.file_env, ", "),
      "git" => to_string(credential.git),
      "keep_minutes" =>
        if(credential.keep_minutes, do: Integer.to_string(credential.keep_minutes), else: ""),
      "mint_per" => Atom.to_string(credential.mint_per),
      "adapter" => Atom.to_string(credential.adapter),
      "app_id" => (credential.app && credential.app.app_id) || "",
      "installation_id" => (credential.app && credential.app.installation_id) || "",
      "present_login" => to_string(Map.has_key?(credential.presents, :login)),
      "present_id_header" => get_in(credential.presents, [:login, :header]) || "",
      "present_metadata" => to_string(Map.has_key?(credential.presents, :metadata)),
      "present_project" => get_in(credential.presents, [:metadata, :project]) || "",
      "present_email" => get_in(credential.presents, [:metadata, :email]) || ""
    }
  end

  def current(%Network{} = network) do
    %{
      "name" => network.name,
      "purpose" => network.purpose,
      "destinations" => Enum.join(network.destinations, "\n"),
      "resolver" => network.resolver || "",
      "anchor" => network.anchor || ""
    }
  end

  def current(%Grant{} = grant) do
    %{
      "name" => grant.name,
      "purpose" => grant.purpose,
      "hosts" => Enum.join(grant.hosts, "\n"),
      "resolver" => grant.resolver || "",
      "anchor" => grant.anchor || "",
      "carriers" => Enum.join(grant.carriers, ", "),
      "env" => Enum.join(grant.env, ", "),
      "file_env" => Enum.join(grant.file_env, ", "),
      "git" => to_string(grant.git),
      "mint_per" => Atom.to_string(grant.mint_per),
      "keep_minutes" =>
        if(grant.keep_minutes, do: Integer.to_string(grant.keep_minutes), else: ""),
      "signs_as" => Enum.join(grant.signs_as, ", "),
      "attributes" => MWTClient.Sandbox.Attributes.text(grant.attributes || %{}),
      "covers_unread" => to_string(grant.covers_unread != false),
      "present_metadata" => to_string(Map.has_key?(grant.presents, :metadata)),
      "present_project" => get_in(grant.presents, [:metadata, :project]) || "",
      "present_email" => get_in(grant.presents, [:metadata, :email]) || "",
      "present_login" => to_string(Map.has_key?(grant.presents, :login)),
      "present_id_header" => get_in(grant.presents, [:login, :header]) || "",
      "source" => if(match?({:minted, _}, grant.source), do: "minted", else: "stored"),
      "mint" =>
        case grant.source do
          {:minted, command} -> command
          _stored -> ""
        end,
      # A grant over all of its network lists none: its targets are the
      # network's, and empty says so.
      "destinations" =>
        if(
          grant.kind == :network and is_binary(grant.network) and not Network.part?(grant),
          do: "",
          else: Enum.join(grant.destinations, "\n")
        ),
      "except" => Enum.join(grant.except, "\n"),
      "path" => grant.path && Path.basename(grant.path),
      "script" => grant.script,
      "dir" => grant.dir,
      "schema" => MWTClient.Sandbox.ParamSchema.text(grant.params),
      "confined" => to_string(grant.confined),
      "writes_dir" => to_string(grant.writes_dir),
      "with" => Enum.join(grant.with, ", "),
      "method" => grant.method,
      "url" => grant.url,
      "headers" => MWTClient.Sandbox.SavedRequest.header_lines(grant.headers),
      "body" => grant.body || "",
      # A request action's credential; a token grant's own form edits
      # what its credential presents, as it always did.
      "credential" => if(grant.kind in [:request, :token], do: Grant.credential_id(grant)),
      "network" => if(grant.kind == :network, do: grant.network),
      "start" => Atom.to_string(grant.start)
    }
  end

  @doc """
  What `thing` is called in a sentence.

      iex> MWTClient.Sandbox.FormFields.name(:credential_grant)
      "a grant over a credential"
  """
  @spec name(thing()) :: String.t()
  def name(:credential), do: "a credential"
  def name(:network), do: "a network"
  def name(:credential_grant), do: "a grant over a credential"
  def name(:network_grant), do: "a grant over a network"
  def name(:request_action), do: "a request action"
  def name(:command_action), do: "a saved command"
end
