defmodule MWTClient.Sandbox.Edit do
  @moduledoc """
  A change an agent proposes to a grant, an action or a resource you
  already have (`mwt propose KIND --edit NAME`), kept apart from it until
  you review it on its page: nothing of it applies before you accept it,
  and declining it drops it. A thing has one at most: the agent proposing
  again replaces it.

  It holds only the form fields the agent changes (`fields`), named as the
  forms name them (`MWTClient.Sandbox.FormFields`). Accepting puts them
  over the thing's fields as they are then, and saves the result as your
  own edit from its form would, checked the same way
  (`MWTClient.Sandbox.Server.Edits`). What you changed yourself since the
  agent proposed stays, unless the agent's change is to that same field.

  Pure: what it changes is worked out from the fields before and after.
  """

  alias MWTClient.Sandbox.{Credential, FormFields, Grant, Network}

  @enforce_keys [:target, :thing, :name, :fields, :proposal]
  defstruct [:target, :thing, :name, :fields, :proposal]

  @typedoc "The thing an edit is to: a grant or an action, or a resource."
  @type target :: {:grant, String.t()} | {:credential, String.t()} | {:network, String.t()}

  @type t :: %__MODULE__{
          target: target(),
          thing: FormFields.thing(),
          # The thing's name as the agent named it, for the log and the
          # agent's answer: it may be renamed.
          name: String.t(),
          fields: %{String.t() => String.t()},
          proposal: Grant.proposal()
        }

  @typedoc "A field an edit changes: its form name, its label, and its text before and after."
  @type change :: %{field: String.t(), label: String.t(), before: String.t(), after: String.t()}

  @doc """
  The target `thing` is: `{:grant, id}`, `{:credential, id}` or
  `{:network, id}`.
  """
  @spec target(Grant.t() | Credential.t() | Network.t()) :: target()
  def target(%Grant{id: id}), do: {:grant, id}
  def target(%Credential{id: id}), do: {:credential, id}
  def target(%Network{id: id}), do: {:network, id}

  @doc """
  What `thing` is, as `MWTClient.Sandbox.FormFields` names it, or nil for
  one no agent may change: MWT's own grants, the Internet, a command
  grant agents write the script of.

      iex> MWTClient.Sandbox.Edit.thing(%MWTClient.Sandbox.Network{id: "s", name: "S", internet: false})
      :network
      iex> MWTClient.Sandbox.Edit.thing(%MWTClient.Sandbox.Network{id: "internet", name: "Internet", internet: true})
      nil
  """
  @spec thing(Grant.t() | Credential.t() | Network.t()) :: FormFields.thing() | nil
  def thing(%Credential{}), do: :credential
  def thing(%Network{internet: true}), do: nil
  def thing(%Network{}), do: :network

  def thing(%Grant{} = grant) do
    cond do
      Grant.built_in?(grant) -> nil
      grant.kind == :token -> :credential_grant
      grant.kind == :network -> :network_grant
      grant.kind == :request -> :request_action
      Grant.saved_command?(grant) -> :command_action
      true -> nil
    end
  end

  @doc """
  The fields `thing` shows as changed, in the order its form has them:
  its call's parameters as their schema (`schema`), never as the agent's
  `--param` lines; nothing that only matters as it is made (`prefix`).
  """
  @spec shown_fields(FormFields.thing()) :: [String.t()]
  def shown_fields(thing), do: FormFields.of(thing) -- ["params", "prefix"]

  @doc """
  What changes from `before` to `now`, both a thing's form fields
  (`MWTClient.Sandbox.FormFields.current/1`): each of `thing`'s shown
  fields whose text differs, ends of lines and surrounding blanks aside.

      iex> alias MWTClient.Sandbox.Edit
      iex> Edit.changes(:network, %{"name" => "Staging", "resolver" => ""},
      ...>   %{"name" => "Staging", "resolver" => "10.8.0.1"})
      [%{field: "resolver", label: "DNS server", before: "", after: "10.8.0.1"}]
  """
  @spec changes(FormFields.thing(), map(), map()) :: [change()]
  def changes(thing, before, now) do
    for field <- shown_fields(thing),
        was = text(before[field]),
        now = text(now[field]),
        was != now,
        do: %{field: field, label: label(field), before: was, after: now}
  end

  @doc """
  A field's label, as you read it in a list of changes.

      iex> MWTClient.Sandbox.Edit.label("purpose")
      "What it's for"
  """
  @spec label(String.t()) :: String.t()
  def label("name"), do: "Name"
  def label("purpose"), do: "What it's for"
  def label("adapter"), do: "Service"
  def label("source"), do: "Where its value comes from"
  def label("mint"), do: "Mint command"
  def label("mint_per"), do: "Minted for"
  def label("keep_minutes"), do: "Mint again after at most (minutes)"
  def label("env"), do: "Variables holding its placeholder"
  def label("file_env"), do: "Variables naming a file that holds it"
  def label("git"), do: "Git over HTTPS"
  def label("app_id"), do: "App id"
  def label("installation_id"), do: "Installation id"
  def label("present_metadata"), do: "Metadata server"
  def label("present_project"), do: "Metadata server's project"
  def label("present_email"), do: "Metadata server's account"
  def label("present_login"), do: "Google login file"
  def label("present_id_header"), do: "ID token header"
  def label("destinations"), do: "Destinations"
  def label("resolver"), do: "DNS server"
  def label("anchor"), do: "Interface it goes through"
  def label("hosts"), do: "Hosts it may go to"
  def label("carriers"), do: "Headers it travels in"
  def label("signs_as"), do: "May sign as"
  def label("attributes"), do: "Narrowed to"
  def label("except"), do: "Except these hosts"
  def label("method"), do: "Method"
  def label("url"), do: "URL"
  def label("headers"), do: "Headers"
  def label("body"), do: "Body"
  def label("schema"), do: "Parameters"
  def label("script"), do: "Script"
  def label("dir"), do: "Folder it runs in"
  def label(field), do: field

  # The fields whose text is a list joined by commas, as their forms
  # write them.
  @comma_lists ~w(env file_env carriers signs_as)

  @doc """
  How to show a change: `{:replace, before, after}` for a field of one
  line, or `{:lines, lines}` for a list or a text of several lines, each
  line kept (`:eq`), taken out (`:del`) or put in (`:ins`), so a list
  that gains one entry shows that entry, not the whole list twice.

      iex> alias MWTClient.Sandbox.Edit
      iex> Edit.diff(%{field: "hosts", before: "a.example", after: "a.example\\nb.example"})
      {:lines, [eq: "a.example", ins: "b.example"]}
      iex> Edit.diff(%{field: "env", before: "A, B", after: "A"})
      {:lines, [eq: "A", del: "B"]}
      iex> Edit.diff(%{field: "resolver", before: "", after: "10.8.0.1"})
      {:replace, "", "10.8.0.1"}
  """
  @spec diff(change()) ::
          {:replace, String.t(), String.t()} | {:lines, [{:eq | :del | :ins, String.t()}]}
  def diff(%{field: field, before: before, after: now}) do
    {was, is} = {split(field, before), split(field, now)}

    if field in @comma_lists or length(was) > 1 or length(is) > 1 do
      {:lines, for({op, lines} <- List.myers_difference(was, is), line <- lines, do: {op, line})}
    else
      {:replace, before, now}
    end
  end

  defp split(_field, ""), do: []

  defp split(field, text) when field in @comma_lists,
    do: String.split(text, ~r/\s*,\s*/, trim: true)

  defp split(_field, text), do: String.split(text, "\n")

  @doc "Whether a field's text reads best as code: a script, a mint, a body, a schema."
  @spec code?(String.t()) :: boolean()
  def code?(field), do: field in ~w(script mint body schema headers attributes)

  defp text(nil), do: ""

  defp text(value) when is_binary(value),
    do: value |> String.replace("\r\n", "\n") |> String.trim()

  defp text(value), do: value |> to_string() |> String.trim()
end
