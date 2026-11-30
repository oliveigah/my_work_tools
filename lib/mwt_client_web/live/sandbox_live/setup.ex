defmodule MWTClientWeb.SandboxLive.Setup do
  @moduledoc """
  The setup page: the few steps from nothing to an agent working in the VM
  (build the image, share folders, start it), each with where it stands,
  and the two things Zed needs to reach the VM, filled in for this VM.
  """
  use MWTClientWeb, :html

  import MWTClientWeb.SandboxLive.Components

  alias MWTClient.Sandbox.Msb.Commands

  @ssh_host MWTClient.Sandbox.Zed.ssh_host()

  @doc "The host name the VM has in your SSH config."
  def ssh_host, do: @ssh_host

  attr :vm, :any, required: true
  attr :image, :map, required: true
  attr :settings, :any, required: true
  attr :tools, :map, required: true

  attr :ssh_entry, :any,
    default: :missing,
    doc: "how ~/.ssh/config reaches the VM (`MWTClient.Sandbox.Msb.ssh_entry/2`)"

  def page(assigns) do
    ~H"""
    <.page_header id="setup-header" title="Setup">
      <:help>
        The VM boots from an image built here, sees only the folders you share, and sends all its traffic through MWT. Do these once; after that the Overview is enough.
      </:help>
    </.page_header>

    <div
      :if={@tools.needs != []}
      id="setup-needs"
      class="mb-4 rounded-lg border border-bad/40 bg-bad-soft/30 px-4 py-3 text-xs leading-5 text-bad"
    >
      <p class="flex items-center gap-1.5 font-medium">
        <.icon name="hero-exclamation-triangle-micro" class="size-3.5" />
        This machine can't run the VM yet
      </p>
      <ul class="mt-1 list-disc space-y-0.5 pl-5">
        <li :for={need <- @tools.needs}>{need}</li>
      </ul>
    </div>

    <ol id="setup-steps" class="mb-6 grid gap-3 md:grid-cols-3">
      <.step
        id="setup-step-image"
        n={1}
        done={@image.loaded?}
        title="Build the image"
        text={
          cond do
            @image.building? -> "Building…"
            @image.loaded? -> @image.tag |> String.split(":") |> List.last()
            true -> "Bash, runtimes and dev CLIs, ready."
          end
        }
      >
        <.button
          :if={not @image.loaded?}
          id="setup-build"
          variant="primary"
          phx-click="build_image"
          disabled={@image.building? or not @tools.podman}
        >
          <.icon
            name={
              if @image.building?, do: "hero-arrow-path-micro", else: "hero-wrench-screwdriver-micro"
            }
            class={["size-3.5", @image.building? && "animate-spin"]}
          />
          {if @image.building?, do: "Building…", else: "Build"}
        </.button>
        <.link
          patch={~p"/tools/sandbox/settings?tab=build"}
          class="text-[11px] text-accent hover:underline"
        >
          {if @image.loaded?, do: "Change the recipe", else: "Customize first"}
        </.link>
        <p :if={not @tools.podman} class="w-full text-[11px] text-bad">podman isn't installed.</p>
      </.step>

      <.step
        id="setup-step-folders"
        n={2}
        done={@settings.shares != []}
        title="Share your folders"
        text={
          case length(@settings.shares) do
            0 -> "Project folders only, one by one."
            1 -> "1 folder shared."
            n -> "#{n} folders shared."
          end
        }
      >
        <.button
          id="setup-folders"
          variant={if(@settings.shares == [], do: "primary", else: "secondary")}
          patch={~p"/tools/sandbox/settings"}
        >
          <.icon name="hero-folder-plus-micro" class="size-3.5" />
          {if @settings.shares == [], do: "Choose folders", else: "Change"}
        </.button>
      </.step>

      <.step
        id="setup-step-vm"
        n={3}
        done={@vm.status == :running}
        title="Start the VM"
        text={
          cond do
            @vm.status == :running -> "Running."
            @vm.exists? -> "Created, stopped."
            true -> "You choose what it keeps first."
          end
        }
      >
        <.button
          :if={@vm.status != :running}
          id="setup-start"
          variant="primary"
          phx-click="start_vm"
          disabled={not @image.loaded? or not is_nil(@vm.busy)}
        >
          <.icon name="hero-play-micro" class="size-3.5" /> {start_label(@vm)}
        </.button>
      </.step>
    </ol>

    <.build_log :if={@image.building? or @image.error} image={@image} />

    <.connect_card
      vm={@vm}
      launcher={@tools.launcher}
      ssh_entry={@ssh_entry}
    />
    """
  end

  defp start_label(%{busy: busy}) when is_binary(busy), do: busy
  defp start_label(%{exists?: true, stale?: true}), do: "Recreate and start…"
  defp start_label(%{exists?: true}), do: "Start"
  defp start_label(_vm), do: "Create and start"

  @doc "Whether the steps before connecting an editor are all done."
  @spec done?(map(), map(), map()) :: boolean()
  def done?(vm, image, settings),
    do: image.loaded? and settings.shares != [] and vm.exists?

  attr :id, :string, required: true
  attr :n, :integer, required: true
  attr :done, :boolean, required: true
  attr :title, :string, required: true
  attr :text, :string, required: true
  slot :inner_block

  defp step(assigns) do
    ~H"""
    <li
      id={@id}
      data-done={@done && "true"}
      class={[
        "flex flex-col gap-3 rounded-xl border bg-panel p-4 transition-colors",
        if(@done, do: "border-ok/30", else: "border-line")
      ]}
    >
      <div class="flex items-start gap-3">
        <span class={[
          "flex size-6 shrink-0 items-center justify-center rounded-full text-[11px] font-semibold",
          if(@done, do: "bg-ok-soft text-ok-strong", else: "bg-accent-soft text-accent-strong")
        ]}>
          <.icon :if={@done} name="hero-check-micro" class="size-3.5" />
          <span :if={not @done}>{@n}</span>
        </span>
        <div class="min-w-0 flex-1">
          <p class="text-[13px] font-semibold text-ink">{@title}</p>
          <p class="mt-0.5 truncate text-[11px] text-muted" title={@text}>{@text}</p>
        </div>
      </div>
      <div class="mt-auto flex flex-wrap items-center gap-x-3 gap-y-2">
        {render_slot(@inner_block)}
      </div>
    </li>
    """
  end

  attr :image, :map, required: true

  # The build as it goes, and why it failed, where you started it: the last
  # lines of its log, the whole of it in Settings.
  defp build_log(assigns) do
    ~H"""
    <div id="setup-image-log" class="mb-6 overflow-hidden rounded-xl border border-line bg-panel">
      <div class="flex items-center justify-between gap-3 border-b border-line-soft px-4 py-2">
        <p class="text-xs font-semibold text-ink">
          {if @image.building?, do: "Building the image", else: "The image didn't build"}
        </p>
        <.link
          patch={~p"/tools/sandbox/settings?tab=build"}
          class="text-[11px] text-accent hover:underline"
        >
          The whole log
        </.link>
      </div>
      <p
        :if={@image.error}
        id="setup-image-error"
        class="border-b border-bad/30 bg-bad-soft/20 px-4 py-2 text-[11px] text-bad"
      >
        {@image.error}
      </p>
      <pre
        id="setup-image-log-tail"
        class="max-h-64 overflow-auto bg-deep/60 px-4 py-3 font-mono text-[10px] leading-4 text-muted"
        phx-no-curly-interpolation
      ><%= @image.log |> Enum.take(30) |> Enum.reverse() |> Enum.join("\n") %></pre>
    </div>
    """
  end

  attr :vm, :any, required: true
  attr :launcher, :string, required: true
  attr :ssh_entry, :any, required: true

  # What Zed needs to reach the VM, filled in for this VM: your key let in,
  # and the SSH entry. The launcher runs MWT's own msb with this identity's
  # microsandbox home, and reaches the VM only while MWT runs it. Opening
  # a project is the Projects page's.
  defp connect_card(assigns) do
    msb = assigns.launcher

    assigns =
      assign(assigns,
        # On stdin: the launcher runs msb confined, with no home folder of
        # yours, so it can't open the key itself.
        authorize:
          Enum.join([msb | Commands.ssh_authorize_stdin()], " ") <> " < ~/.ssh/id_ed25519.pub",
        ssh_config:
          """
          Host #{@ssh_host}
            HostName #{@ssh_host}
            User root
            ProxyCommand #{Enum.join([msb | Commands.ssh_serve(assigns.vm.name)], " ")}
            IdentityFile ~/.ssh/id_ed25519
            IdentitiesOnly yes
            ForwardAgent no
            StrictHostKeyChecking no
            UserKnownHostsFile /dev/null
            LogLevel ERROR
          """
          |> String.trim_trailing()
      )

    ~H"""
    <.card id="connect-zed" title="Connect from Zed" body_class="">
      <:help>
        Zed's window stays on this machine; its terminals, agents and language servers run in the VM, over SSH. Do this once per machine.
      </:help>
      <ol class="space-y-5 px-4 py-4">
        <.connect_step
          n={1}
          title="Let your SSH key in, once"
          id="connect-authorize"
          text={@authorize}
        >
          <:help>
            Microsandbox keeps its own list of keys; this adds your public key to MWT's. The command is MWT's own msb, which MWT keeps at this path across updates. It runs confined, without your home folder, so your shell hands it the key. Another key works too: change the path.
          </:help>
        </.connect_step>
        <li :if={match?({:other, _}, @ssh_entry)} id="connect-ssh-stale">
          <div class="rounded-lg border border-bad/40 bg-bad-soft/30 px-3 py-2.5 text-xs leading-5 text-bad">
            <p class="flex items-center gap-1.5 font-medium">
              <.icon name="hero-exclamation-triangle-micro" class="size-3.5" />
              Your ~/.ssh/config reaches {ssh_host()} another way
            </p>
            <p class="mt-1">
              It runs <code class="font-mono break-all">{elem(@ssh_entry, 1)}</code>, not this VM's launcher. Zed would open a VM MWT doesn't run, which has no internet. Replace that entry with the one in step 2, then reconnect.
            </p>
          </div>
        </li>
        <.connect_step
          n={2}
          title="Add the VM to ~/.ssh/config"
          id="connect-ssh-config"
          text={@ssh_config}
        >
          <:help>
            The connection is a local process, not the network, so host keys aren't checked (they change when the VM is recreated). Your SSH agent is not forwarded. The launcher reaches the VM only while MWT runs it: with MWT stopped or the VM down, connecting fails instead of finding another one.
          </:help>
        </.connect_step>
      </ol>
      <p
        id="connect-next"
        class="flex items-center gap-1.5 border-t border-line-soft bg-deep/30 px-4 py-2.5 text-[11px] text-muted"
      >
        <.icon name="hero-arrow-right-circle-micro" class="size-3.5 text-accent" />
        Then open a project from
        <.link patch={~p"/tools/sandbox/projects"} class="text-accent hover:underline">
          Projects
        </.link>
        and Zed opens it in the VM.
      </p>
    </.card>
    """
  end

  attr :n, :integer, required: true
  attr :title, :string, required: true
  attr :id, :string, required: true
  attr :text, :string, required: true
  slot :help
  slot :inner_block

  defp connect_step(assigns) do
    ~H"""
    <li class="flex gap-3">
      <span class="flex size-5 shrink-0 items-center justify-center rounded-full bg-accent-soft text-[10px] font-semibold text-accent-strong">
        {@n}
      </span>
      <div class="min-w-0 flex-1">
        <p class="flex items-center gap-1.5 text-xs font-semibold text-ink">
          {@title}
          <.help :if={@help != []} id={"#{@id}-help"} label={"About: #{@title}"}>
            {render_slot(@help)}
          </.help>
        </p>
        <p :if={@inner_block != []} class="mt-0.5 text-[11px] leading-4 text-muted">
          {render_slot(@inner_block)}
        </p>
        <div class="mt-2 overflow-hidden rounded-lg border border-line-soft bg-deep">
          <div class="flex justify-end border-b border-line-soft px-2 py-1">
            <button
              id={"#{@id}-copy"}
              type="button"
              phx-hook="CopyText"
              phx-update="ignore"
              data-copy-target={@id}
              class="cursor-pointer rounded px-2 py-0.5 text-[10px] text-accent transition-colors hover:bg-accent-soft"
            >Copy</button>
          </div>
          <pre id={@id} class="overflow-x-auto px-3 py-2 font-mono text-[11px] leading-5 text-ink">{@text}</pre>
        </div>
      </div>
    </li>
    """
  end
end
