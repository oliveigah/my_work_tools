defmodule MWTClientWeb.SandboxLive.Settings do
  @moduledoc """
  The settings page, in two tabs, with only what you can change:

    * **Runtime** - how the VM runs: the folders it sees, its CPUs, memory
      and disks, how long a request waits for you, VMs inside it, its
      memory (OptMem), and your notes about this machine for agents;
    * **Build** - its image: the name, your Containerfile, MWT's layer, the
      build and the builds kept.

  Each setting carries a "?" that says what it is and when it applies. The
  CPUs and memory show how much of this machine they take, against what
  MWT suggests (`MWTClient.Sandbox.Resources`).
  """
  use MWTClientWeb, :html

  import MWTClientWeb.SandboxLive.Components

  alias MWTClient.Sandbox.{Image, LayerVersions, NestedVirt, Resources}

  @tabs [
    {"runtime", "Runtime", "hero-cpu-chip-micro"},
    {"build", "Build", "hero-cube-micro"}
  ]

  @tab_ids Enum.map(@tabs, &elem(&1, 0))

  # The tabs before there were two, so links to them still land.
  @old_tabs %{
    "general" => "runtime",
    "storage" => "runtime",
    "host" => "runtime",
    "image" => "build"
  }

  # The fields of the size and timing form.
  @vm_fields ~w(cpus memory_gib disk_gib home_gib cache_gib work_gib hold_seconds log_body_kib)a

  @doc "The tab a `tab` query parameter names, Runtime if none or unknown."
  @spec tab(String.t() | nil) :: String.t()
  def tab(id) when id in @tab_ids, do: id
  def tab(id) when is_map_key(@old_tabs, id), do: Map.fetch!(@old_tabs, id)
  def tab(_id), do: "runtime"

  @doc "The settings the size and timing form holds."
  @spec vm_fields() :: [atom()]
  def vm_fields, do: @vm_fields

  attr :tab, :string, default: "runtime"
  attr :vm, :any, required: true
  attr :image, :map, required: true
  attr :builds, :list, required: true
  attr :created_ref, :string, default: nil
  attr :name_form, :any, required: true
  attr :name_error, :string, default: nil
  attr :tools, :map, required: true
  attr :settings, :any, required: true
  attr :layer_form, :any, required: true
  attr :layer_error, :string, default: nil
  attr :layer_versions, :list, default: [], doc: "the versions of your layer, on its tab"
  attr :layer_versions_open, :boolean, default: false
  attr :layer_version, :integer, default: nil, doc: "the version of your layer chosen"

  attr :image_pane, :atom,
    default: nil,
    doc:
      "what shows beside your layer: `:full`, `:log`, or nil for the build log when there is one"

  attr :vm_form, :any, required: true
  attr :vm_errors, :map, required: true
  attr :resources, :map, required: true, doc: "this machine: `host`, `suggested`, `most`"
  attr :share_form, :any, required: true
  attr :share_error, :string, default: nil

  attr :sync, :map,
    default: %{},
    doc:
      "each shared folder's copy in the VM, by path: its status, a sync under way, one due (`MWTClient.Sandbox.Server.ShareSync.view/1`)"

  attr :host, :map, required: true
  attr :features_form, :any, required: true
  attr :features_errors, :map, default: %{}

  attr :runtime_review, :boolean,
    default: false,
    doc: "whether Apply's list of changes, by when each applies, is open"

  def page(assigns) do
    assigns = assign(assigns, :tabs, @tabs)

    ~H"""
    <.page_header id="settings-header" title="Settings">
      <:help>
        How the VM runs and how its image is built. Microsandbox can't change mounts or resources on a VM that exists, so most changes here apply when it is recreated; each setting's "?" says when.
      </:help>
    </.page_header>

    <div
      :if={@vm.stale?}
      id="settings-stale"
      class="mb-4 flex flex-wrap items-center gap-3 rounded-xl border border-warn/35 bg-warn-soft/30 px-4 py-2.5"
    >
      <.icon name="hero-arrow-path" class="size-4 text-warn" />
      <p class="flex flex-1 items-center gap-1.5 text-xs text-ink">
        The VM still runs with the previous settings or image.
        <.help id="settings-stale-help" label="About recreating">
          Recreating starts a fresh root filesystem from the current image; you choose what happens to its Home and Cache.
        </.help>
      </p>
      <.button
        id="settings-recreate"
        phx-click="recreate_vm"
        disabled={not is_nil(@vm.busy) or not @image.loaded?}
      >
        Recreate now
      </.button>
    </div>

    <nav
      id="settings-tabs"
      aria-label="Settings sections"
      class="mb-5 flex flex-wrap items-center gap-1 border-b border-line-soft"
    >
      <.link
        :for={{id, label, icon} <- @tabs}
        id={"settings-tab-#{id}"}
        patch={tab_path(id)}
        aria-current={@tab == id && "page"}
        class={[
          "-mb-px flex items-center gap-1.5 border-b-2 px-3 py-2 text-[13px] transition-colors",
          if(@tab == id,
            do: "border-accent font-medium text-ink",
            else: "border-transparent text-muted hover:border-line hover:text-ink"
          )
        ]}
      >
        <.icon
          name={icon}
          class={["size-3.5", if(@tab == id, do: "text-accent", else: "text-faint")]}
        />
        {label}
        <span
          :if={id == "build" and not @image.loaded?}
          class="size-1.5 rounded-full bg-accent"
          title="Not built yet"
        ></span>
      </.link>
    </nav>

    <%= case @tab do %>
      <% "runtime" -> %>
        <.runtime {assigns} />
      <% "build" -> %>
        <.image_tab {assigns} />
    <% end %>
    """
  end

  defp tab_path("runtime"), do: ~p"/tools/sandbox/settings"
  defp tab_path(id), do: ~p"/tools/sandbox/settings?tab=#{id}"

  ## Runtime

  # The shared folders change as you add them; the rest is one form, which
  # one Apply at its end sends, once you have seen when each change applies.
  defp runtime(assigns) do
    assigns =
      assign(assigns,
        pick_from: pick_from(assigns.settings.shares),
        changes: runtime_changes(assigns.vm_form, assigns.features_form, assigns.settings)
      )

    ~H"""
    <div class="space-y-5">
      <.card id="settings-shares" title="Shared folders" body_class="">
        <:help>
          What you share here reaches the VM two ways, and nothing of your machine is mounted. Every git repository in it is a project: the Projects page opens it in the VM, with a writable clone in /work whose origin is your repository through MWT, and work comes back as handoffs; nothing of a repository is copied, so a .env or an ignored secrets file in one stays here. Everything else is copied into the VM, one way, and shown there read-only at the same path. A copy changes only when synced: when you add the folder, each time the VM starts, with Sync, after a command you approved ran in it, and when an agent runs mwt sync (the grant Shared folders: sync). The VM never writes to your folders. Adding or removing one needs no recreate. Never shared: your home folder itself, ~/.ssh, ~/.gnupg, ~/.optmem, cloud CLI logins, MWT's own data, a folder inside a repository (share the repository), and folders at a path the VM uses itself (/work, /cache, /root, /mnt). Folders can't sit inside one another.
        </:help>
        <:actions>
          <span class="text-[11px] text-faint">{length(@settings.shares)} shared</span>
          <.share_sync_button
            :if={@settings.shares != []}
            id="shares-sync-all"
            label="Sync all"
            running?={@vm.status == :running}
            busy?={Enum.any?(Map.values(@sync), &(&1.progress != nil))}
          />
        </:actions>
        <ul id="shares" class="divide-y divide-line-soft">
          <li :if={@settings.shares == []}>
            <.empty icon="hero-folder">
              The VM sees no folder of yours yet. Share project folders, one by one.
            </.empty>
          </li>
          <li
            :for={{share, index} <- Enum.with_index(@settings.shares)}
            id={"share-#{index}"}
            class="group/share flex items-center gap-3 px-4 py-2.5 transition-colors hover:bg-hover/30"
          >
            <.icon name="hero-folder" class="size-4 shrink-0 text-faint" />
            <div class="min-w-0 flex-1">
              <p class="truncate text-xs font-medium text-ink">{Path.basename(share.path)}</p>
              <p class="truncate font-mono text-[10px] text-faint" title={share.path}>
                {share.path}
              </p>
              <.share_copy
                id={"share-copy-#{index}"}
                entry={@sync[share.path]}
                running?={@vm.status == :running}
              />
            </div>
            <.share_sync_button
              id={"share-sync-#{index}"}
              path={share.path}
              running?={@vm.status == :running}
              busy?={match?(%{progress: progress} when progress != nil, @sync[share.path])}
            />
            <button
              type="button"
              id={"share-remove-#{index}"}
              phx-click="remove_share"
              phx-value-path={share.path}
              data-confirm={"Stop sharing #{share.path}? The VM's copy of it goes at once, without waiting for Apply."}
              title="Stop sharing"
              aria-label={"Stop sharing #{share.path}"}
              class="flex size-7 cursor-pointer items-center justify-center rounded text-faint transition-colors hover:bg-bad-soft/40 hover:text-bad"
            >
              <.icon name="hero-x-mark" class="size-3.5" />
            </button>
          </li>
        </ul>
        <.form
          for={@share_form}
          id="share-form"
          phx-submit="add_share"
          phx-change="share_changed"
          class="border-t border-line-soft bg-deep/30 px-4 py-3"
        >
          <div class="flex flex-wrap items-center gap-2">
            <button
              type="button"
              id="share-pick"
              phx-hook=".PickFolders"
              data-default-path={@pick_from}
              class="inline-flex cursor-pointer items-center gap-1.5 rounded-md bg-accent px-3 py-1.5 text-[13px] font-semibold leading-none text-deep transition-all hover:brightness-110 active:scale-[0.98] active:brightness-95 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-accent"
            >
              <.icon name="hero-folder-plus-micro" class="size-3.5" /> Choose folders…
            </button>
            <span class="text-[11px] text-faint">or</span>
            <div class="min-w-48 flex-1">
              <input
                type="text"
                name={@share_form[:path].name}
                id="share-path"
                value={@share_form[:path].value}
                placeholder="type a path: ~/projects/some-repo"
                autocomplete="off"
                spellcheck="false"
                class={[input_classes(), "font-mono text-xs", @share_error && "border-bad/70"]}
              />
            </div>
            <.button type="submit" id="share-add">
              <.icon name="hero-plus-micro" class="size-3.5" /> Share
            </.button>
          </div>
          <p
            :if={@share_error}
            id="share-error"
            class="mt-2 flex items-start gap-1.5 text-[11px] leading-4 text-bad"
          >
            <.icon name="hero-exclamation-circle-micro" class="mt-px size-3.5 shrink-0" />
            {@share_error}
          </p>
        </.form>
      </.card>

      <.form
        for={%{}}
        id="runtime-form"
        phx-hook=".RuntimeForm"
        phx-change="runtime_changed"
        phx-submit="review_runtime"
        autocomplete="off"
        class="space-y-5"
      >
        <input type="hidden" name="features[_base]" value={@features_form.params["_base"]} />
        <.size_card
          vm_form={@vm_form}
          vm_errors={@vm_errors}
          settings={@settings}
          resources={@resources}
        />
        <.features
          form={@features_form}
          errors={@features_errors}
          settings={@settings}
          nested_host={@tools.nested_virt}
          host={@host}
        />
        <.runtime_bar changes={@changes} />
      </.form>
    </div>
    <.runtime_review :if={@runtime_review} changes={@changes} vm={@vm} settings={@settings} />
    <script :type={Phoenix.LiveView.ColocatedHook} name=".RuntimeForm">
      // A switch's value is whether it is checked; a text's, what it holds.
      const valueOf = (field) => field.type === "checkbox" ? String(field.checked) : field.value

      const setValue = (field, value) => {
        if (field.type === "checkbox") field.checked = value === "true"
        else field.value = value
      }

      // Another window applied a feature: a focused field you haven't
      // changed takes the new value, which LiveView keeps from it.
      export default {
        beforeUpdate() {
          const field = document.activeElement
          const key = field?.name?.match(/^features\[([^\]]+)\]$/)?.[1]
          const base = JSON.parse(this.el.elements.namedItem("features[_base]").value)
          this.cleanField = this.el.contains(field) && key && valueOf(field) === base[key]
            ? {field, key, value: valueOf(field)}
            : null
        },
        updated() {
          if (!this.cleanField) return
          const {field, key, value} = this.cleanField
          const base = JSON.parse(this.el.elements.namedItem("features[_base]").value)
          if (valueOf(field) === value && base[key] !== value) setValue(field, base[key])
        }
      }
    </script>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".PickFolders">
      export default {
        mounted() {
          this.el.addEventListener("click", async (event) => {
            event.preventDefault()
            await this.pick()
          })
        },

        async pick() {
          // The desktop shell exposes the native picker through the Tauri IPC.
          // In a plain browser there is nothing to call, so the path is typed.
          const dialog = window.__TAURI__?.dialog
          const invoke = window.__TAURI_INTERNALS__?.invoke || window.__TAURI__?.core?.invoke

          if (!dialog && !invoke) {
            document.getElementById("share-path")?.focus()
            return this.pushEvent("folder_picker_unavailable", {
              reason: "The folder picker only opens in the desktop app.",
            })
          }

          const options = {
            directory: true,
            multiple: true,
            recursive: false,
            title: "Share folders with the VM",
            defaultPath: this.el.dataset.defaultPath || undefined,
          }

          try {
            const selection = dialog
              ? await dialog.open(options)
              : await invoke("plugin:dialog|open", {options})
            const picked = selection == null ? [] : Array.isArray(selection) ? selection : [selection]
            const paths = picked
              .map((item) => (item && typeof item === "object" ? item.path : item))
              .filter(Boolean)

            if (!paths.length) return
            this.pushEvent("add_shares", {paths})
          } catch (error) {
            this.pushEvent("folder_picker_unavailable", {
              reason: `The folder picker could not be opened: ${error?.message || error}.`,
            })
          }
        },
      }
    </script>
    """
  end

  ## Size and timing

  attr :vm_form, :any, required: true
  attr :vm_errors, :map, required: true
  attr :settings, :any, required: true
  attr :resources, :map, required: true

  # In three parts. The CPUs and memory show what they take of this machine
  # as you type (the form reports each change), against what MWT suggests;
  # nothing is saved until the Runtime tab's Apply.
  defp size_card(assigns) do
    %{host: host, suggested: suggested, most: most} = assigns.resources
    cpus = number(assigns.vm_form[:cpus].value)
    memory_gib = number(assigns.vm_form[:memory_gib].value)

    assigns =
      assign(assigns,
        host: host,
        suggested: suggested,
        most: most,
        cpus: cpus,
        memory_gib: memory_gib,
        on_suggestion?: cpus == suggested.cpus and memory_gib == suggested.memory_gib
      )

    ~H"""
    <.card id="settings-vm" title="Size and timing" body_class="">
      <:help>
        What the VM is given, and how long it waits for you. Each "?" says what a setting is and when a change applies: when the VM is recreated, at its next start, or at once.
      </:help>
      <div id="vm-settings">
        <div
          id="vm-suggestion"
          class="flex flex-wrap items-center gap-x-4 gap-y-2 border-b border-line-soft bg-accent-soft/15 px-4 py-2.5"
        >
          <.icon name="hero-sparkles-micro" class="size-4 shrink-0 text-accent" />
          <p class="min-w-0 flex-1 text-[11px] leading-4 text-muted">
            <span class="text-ink">
              This machine has {plural(@host.cores, "core", "cores")}<span :if={@host.memory}> and {Resources.gib_text(@host.memory)} GiB of memory</span>.
            </span>
            MWT suggests
            <span id="vm-suggested" class="font-medium text-ink">
              {plural(@suggested.cpus, "CPU", "CPUs")} and {@suggested.memory_gib} GiB
            </span>
            for the VM: nearly all of it, with enough kept back for your desktop.
            <.help id="vm-suggestion-help" label="How MWT suggests">
              <span class="block">
                The VM gets every core but an eighth (one at least) and all the memory but a fifth (from 4 to 16 GiB), since builds and tests in it are what this machine works on while agents do.
              </span>
              <span class="mt-1.5 block">
                The most it can have is every core, and the memory less an eighth of it (from 2 to 8 GiB). Past that, this machine would run out of memory and start killing programs.
              </span>
            </.help>
          </p>
          <.button
            :if={not @on_suggestion?}
            type="button"
            id="vm-use-suggested"
            phx-click="use_suggested"
          >
            Use {plural(@suggested.cpus, "CPU", "CPUs")}, {@suggested.memory_gib} GiB
          </.button>
          <span
            :if={@on_suggestion?}
            id="vm-on-suggestion"
            class="inline-flex items-center gap-1 text-[11px] font-medium text-ok-strong"
          >
            <.icon name="hero-check-micro" class="size-3.5" /> Suggested values
          </span>
        </div>

        <.section title="Processor and memory">
          <.setting
            field={@vm_form[:cpus]}
            label="CPUs"
            unit={if(@cpus == 1, do: "CPU", else: "CPUs")}
            applies={:recreate}
            min="1"
            max={@most.cpus}
            error={@vm_errors[:cpus]}
          >
            <:help>
              How many virtual CPUs the VM has, up to this machine's {@host.cores} cores. Each is a thread here that this machine's scheduler shares out like any other program's, so an idle VM takes nothing, and a busy one slows your desktop but can't stop it.
            </:help>
            <:meter>
              <.share
                id="vm-cpus-share"
                value={@cpus}
                total={@host.cores}
                suggested={@suggested.cpus}
                most={@most.cpus}
                unit="cores"
                over="More than suggested: your desktop slows down while the VM is busy."
              />
            </:meter>
          </.setting>
          <.setting
            field={@vm_form[:memory_gib]}
            label="Memory"
            unit="GiB"
            applies={:recreate}
            min="1"
            max={@most.memory_gib}
            error={@vm_errors[:memory_gib]}
          >
            <:help>
              The most RAM the VM can have. MWT returns RAM when your desktop needs it and grows the VM again as memory becomes available, keeping headroom for its programs. Capped at {@most.memory_gib} GiB here.
            </:help>
            <:meter :if={@host.memory}>
              <.share
                id="vm-memory-share"
                value={@memory_gib}
                total={@host.memory / (1024 * 1024 * 1024)}
                suggested={@suggested.memory_gib}
                most={@most.memory_gib}
                unit="GiB"
                over="More than suggested: with the VM busy, this machine may run short of memory and swap."
              />
            </:meter>
          </.setting>
        </.section>

        <.section title="Disks">
          <:help>
            Each disk is a file on this machine that takes space only as it fills, so a generous size costs nothing until the VM uses it. Only the VM opens them: nothing here reads what is inside.
          </:help>
          <.setting
            field={@vm_form[:disk_gib]}
            label="Root disk"
            unit="GiB"
            applies={:recreate}
            min="4"
            max="4096"
            error={@vm_errors[:disk_gib]}
          >
            <:help>
              The VM's /: the image, and what is written outside the disks below (apt packages, /tmp, /var). It starts again from the image whenever the VM is recreated.
            </:help>
          </.setting>
          <.setting
            field={@vm_form[:home_gib]}
            label="Home"
            path="/root"
            unit="GiB"
            applies={:next_start}
            min="1"
            max="4096"
            error={@vm_errors[:home_gib]}
          >
            <:help>
              Logins, shell history, Zed's server, agent settings. Kept when the VM is recreated, unless you choose to start it empty then. A bigger size applies at the next start; it is never made smaller.
            </:help>
          </.setting>
          <.setting
            field={@vm_form[:cache_gib]}
            label="Cache"
            path="/cache"
            unit="GiB"
            applies={:next_start}
            min="1"
            max="4096"
            error={@vm_errors[:cache_gib]}
          >
            <:help>
              Tool versions installed in the VM (mise) and package caches. Kept when the VM is recreated, unless you choose to start it empty then. A bigger size applies at the next start; it is never made smaller.
            </:help>
          </.setting>
          <.setting
            field={@vm_form[:work_gib]}
            label="Work"
            path="/work"
            unit="GiB"
            applies={:next_start}
            min="1"
            max="4096"
            error={@vm_errors[:work_gib]}
          >
            <:help>
              Your projects in the VM, their worktrees, and everything built in them. Recreating the VM never empties it. A bigger size applies at the next start; it is never made smaller.
            </:help>
          </.setting>
        </.section>

        <.section title="Waiting for you">
          <.setting
            field={@vm_form[:hold_seconds]}
            label="Approval wait"
            unit="s"
            applies={:now}
            min="30"
            max="600"
            error={@vm_errors[:hold_seconds]}
          >
            <:help>
              How long a request that needs your decision waits on Approvals before it gives up and the agent gets a refusal. The image sets HEX_HTTP_TIMEOUT above it, since Hex otherwise gives up after 15 seconds.
            </:help>
          </.setting>
        </.section>

        <.section title="What the log keeps">
          <.setting
            field={@vm_form[:log_body_kib]}
            label="Of each body"
            unit="KiB"
            applies={:now}
            min="0"
            max="1024"
            error={@vm_errors[:log_body_kib]}
          >
            <:help>
              Every request MWT reads is kept in the Activity log with what came back; this is how much of each body, the request's and the answer's, from 0 (heads only) to 1024. A package install makes hundreds of requests, so a larger one fills the log sooner: how long it is kept is the Agent activity rule on the Storage page. The card for a request always shows what MWT read before deciding, at most 64 KiB.
            </:help>
          </.setting>
        </.section>
      </div>
    </.card>
    """
  end

  attr :title, :string, required: true
  slot :help
  slot :inner_block, required: true

  defp section(assigns) do
    ~H"""
    <div class="border-b border-line-soft last:border-b-0">
      <p class="flex items-center gap-1.5 px-4 pb-1 pt-3 text-[10px] font-semibold uppercase tracking-wide text-faint">
        {@title}
        <.help :if={@help != []} id={"vm-section-#{slug(@title)}-help"} label={"About #{@title}"}>
          {render_slot(@help)}
        </.help>
      </p>
      <div class="divide-y divide-line-soft/60">{render_slot(@inner_block)}</div>
    </div>
    """
  end

  attr :field, Phoenix.HTML.FormField, required: true
  attr :label, :string, required: true
  attr :path, :string, default: nil
  attr :unit, :string, required: true
  attr :applies, :atom, required: true, values: [:recreate, :next_start, :now]
  attr :error, :string, default: nil
  attr :min, :any, required: true
  attr :max, :any, required: true
  slot :help, required: true
  slot :meter

  # A setting on one row: its name, a "?" for what it is, when a change
  # applies, and the number with its unit; a meter beneath when it has one.
  defp setting(assigns) do
    ~H"""
    <div id={"setting-#{@field.id}"} class="px-4 py-2.5">
      <div class="flex flex-wrap items-center gap-x-4 gap-y-1.5">
        <div class="flex min-w-0 flex-1 items-center gap-1.5">
          <label for={@field.id} class="text-xs font-medium text-ink">{@label}</label>
          <span :if={@path} class="font-mono text-[10px] text-faint">{@path}</span>
          <.help id={"#{@field.id}-help"} label={"About #{@label}"}>
            {render_slot(@help)}
            <span class="mt-1.5 block text-muted">{applies_text(@applies)}</span>
          </.help>
          <.applies_chip applies={@applies} />
        </div>
        <div class={[
          "flex items-center overflow-hidden rounded-md border bg-deep transition-colors focus-within:border-accent/60 focus-within:ring-2 focus-within:ring-accent/15",
          if(@error, do: "border-bad/70", else: "border-line")
        ]}>
          <.input
            field={@field}
            type="number"
            min={@min}
            max={@max}
            class="w-20 border-0 bg-transparent px-2 py-1 text-right text-[13px] tabular-nums text-ink outline-none [appearance:textfield] [&::-webkit-inner-spin-button]:appearance-none [&::-webkit-outer-spin-button]:appearance-none"
          />
          <span class="w-12 border-l border-line-soft px-2 py-1 text-[11px] text-faint">{@unit}</span>
        </div>
      </div>
      <p :if={@error} id={"#{@field.id}-error"} class="mt-1 text-right text-[11px] text-bad">
        {@error}
      </p>
      <div :if={@meter != []} class="mt-2">{render_slot(@meter)}</div>
    </div>
    """
  end

  # What the VM has of a shared folder: its copy, as the last sync left it,
  # what a sync under way is doing, and the repositories left to projects.
  attr :id, :string, required: true
  attr :entry, :map, default: nil
  attr :running?, :boolean, default: false

  defp share_copy(assigns) do
    assigns = assign(assigns, :status, assigns.entry && assigns.entry.status)

    ~H"""
    <div id={@id} class="mt-0.5 space-y-0.5 text-[10px] leading-4">
      <%= if @status && @status.project? do %>
        <p id={"#{@id}-project"} class="flex items-center gap-1 text-muted">
          <.icon name="hero-code-bracket-square-micro" class="size-3 shrink-0 text-accent" />
          A git repository: it reaches the VM as a project, by git. Nothing of it is copied.
        </p>
      <% else %>
        <p id={"#{@id}-files"} class="flex min-w-0 items-center gap-1 text-muted">
          <.icon name="hero-document-duplicate-micro" class="size-3 shrink-0 text-accent" />
          <span :if={@status} class="shrink-0">
            {count(@status.files, "file")} ({bytes(@status.bytes)}), read-only in the VM ·
          </span>
          <.share_sync_state id={"#{@id}-state"} entry={@entry} running?={@running?} />
        </p>
      <% end %>
      <p
        :if={@status && not @status.project? && @status.trees != []}
        id={"#{@id}-projects"}
        class="flex items-center gap-1 text-faint"
        title={Enum.join(@status.trees, "\n")}
      >
        <.icon name="hero-code-bracket-square-micro" class="size-3 shrink-0" />
        <span class="truncate">
          Left to projects, not copied: {Enum.map_join(
            Enum.take(@status.trees, 4),
            ", ",
            &Path.basename/1
          )}{if length(@status.trees) > 4,
            do: ", …"}.
        </span>
      </p>
      <p :if={@status && @status.error} id={"#{@id}-error"} class="flex items-start gap-1 text-bad">
        <.icon name="hero-exclamation-circle-micro" class="mt-0.5 size-3 shrink-0" />
        <span>{@status.error}</span>
      </p>
    </div>
    """
  end

  defp count(1, noun), do: "1 #{noun}"
  defp count(n, noun), do: "#{n} #{noun}s"

  attr :id, :string, required: true
  attr :value, :any, required: true, doc: "what the form holds now, nil when not a number"
  attr :total, :any, required: true, doc: "this machine's whole"
  attr :suggested, :integer, required: true
  attr :most, :integer, required: true
  attr :unit, :string, required: true
  attr :over, :string, required: true, doc: "what giving more than suggested costs"

  # How much of this machine the VM takes: its share filled, the part it
  # can never have hatched, and a mark where MWT suggests.
  defp share(assigns) do
    value = assigns.value
    total = max(assigns.total, 1)
    taken = if is_number(value), do: min(max(value, 0), total), else: 0

    assigns =
      assign(assigns,
        taken: percent_of(taken, total),
        mark: percent_of(assigns.suggested, total),
        beyond: percent_of(assigns.most, total),
        left: if(is_number(value), do: round_text(total - value)),
        total_text: round_text(total),
        over?: is_number(value) and value > assigns.suggested and value <= assigns.most
      )

    ~H"""
    <div id={@id}>
      <div class="relative">
        <div
          class="relative h-2 overflow-hidden rounded-full bg-deep ring-1 ring-inset ring-line-soft"
          role="img"
          aria-label={"The VM takes #{@value || 0} of #{@total_text} #{@unit}; MWT suggests #{@suggested}"}
        >
          <div
            class="absolute inset-y-0 right-0 bg-[repeating-linear-gradient(135deg,var(--color-line)_0_2px,transparent_2px_5px)] opacity-70"
            style={"left: #{@beyond}%"}
            title="This machine keeps this much, whatever you choose"
          >
          </div>
          <div
            class={[
              "absolute inset-y-0 left-0 rounded-full transition-[width] duration-300",
              if(@over?, do: "bg-warn", else: "bg-accent")
            ]}
            style={"width: #{@taken}%"}
          >
          </div>
        </div>
        <div
          class="absolute -inset-y-1 w-[3px] rounded-full bg-ink ring-2 ring-panel"
          style={"left: calc(#{@mark}% - 1.5px)"}
          title={"Suggested: #{@suggested}"}
        >
        </div>
      </div>
      <div class="mt-1 flex items-center gap-3 text-[10px] text-faint">
        <span class="tabular-nums">
          VM <span class="text-muted">{@value || "–"}</span>
          · this machine keeps <span id={"#{@id}-left"} class="text-muted">{@left || "–"}</span>
          of {@total_text} {@unit}
        </span>
        <span class="flex-1"></span>
        <span :if={@over?} id={"#{@id}-over"} class="flex items-center gap-1 text-warn-strong">
          <.icon name="hero-exclamation-triangle-micro" class="size-3" /> {@over}
        </span>
        <span :if={not @over?} class="flex items-center gap-1">
          <span class="inline-block h-2.5 w-[3px] rounded-full bg-ink"></span> suggested {@suggested}
        </span>
      </div>
    </div>
    """
  end

  defp applies_label(:recreate), do: "On recreate"
  defp applies_label(:next_start), do: "Next start"
  defp applies_label(:now), do: "At once"

  defp applies_text(:recreate), do: "A change applies when the VM is recreated."
  defp applies_text(:next_start), do: "A change applies when the VM next starts."
  defp applies_text(:now), do: "A change applies to the next request."

  defp number(value) when is_integer(value), do: value

  defp number(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {int, ""} -> int
      _ -> nil
    end
  end

  defp number(_value), do: nil

  defp percent_of(part, whole), do: Float.round(min(max(part / whole, 0.0), 1.0) * 100, 2)

  defp round_text(value) when is_integer(value), do: Integer.to_string(value)

  defp round_text(value) do
    rounded = Float.round(value * 1.0, 1)
    if rounded == Float.round(rounded), do: Integer.to_string(trunc(rounded)), else: "#{rounded}"
  end

  defp plural(1, one, _many), do: "1 #{one}"
  defp plural(n, _one, many), do: "#{n} #{many}"

  defp slug(text), do: text |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "-")

  attr :form, :any, required: true
  attr :errors, :map, required: true
  attr :settings, :any, required: true
  attr :nested_host, :any, required: true
  attr :host, :map, required: true

  # Two cards of the Runtime tab's form: the switches, then what you write
  # for agents.
  defp features(assigns) do
    ~H"""
    <.card id="settings-features" title="Features" body_class="divide-y divide-line-soft">
      <:help>
        What the VM and its agents may do. Each says when a change applies; nothing changes until Apply.
      </:help>
      <.feature_row
        id="settings-timeline-recording"
        title="Timeline recording"
        applies={:now}
        error={@errors[:timeline_recording]}
      >
        <:help>
          The default for agent threads: set a different choice for one thread in Projects.
        </:help>
        <:control>
          <.form_switch
            id="timeline-recording"
            field={@form[:timeline_recording]}
            labelledby="settings-timeline-recording-label"
          />
        </:control>
        Agents keep a timeline of your prompts and their progress, shown in Projects.
      </.feature_row>
      <.optmem_feature form={@form} error={@errors[:optmem]} />
      <.nested_virt_feature
        form={@form}
        settings={@settings}
        host={@nested_host}
        error={@errors[:nested_virt]}
      />
    </.card>

    <.card id="settings-for-agents" title="For agents" body_class="divide-y divide-line-soft">
      <:help>
        What MWT gives agents beside its own instructions: how you like to work with them, and what to know about this machine before they ask to run a command on it.
      </:help>
      <.way_of_working_feature form={@form} error={@errors[:way_of_working]} />
      <.host_feature host={@host} form={@form} errors={@errors} />
    </.card>
    """
  end

  attr :changes, :list, required: true

  # The end of the Runtime tab: what waits for Apply, and Apply, which
  # first shows when each change applies. It stays in view while a change
  # waits.
  defp runtime_bar(assigns) do
    ~H"""
    <div
      id="runtime-bar"
      class={[
        "flex flex-wrap items-center gap-x-4 gap-y-2 rounded-xl border px-4 py-2.5 transition-colors",
        if(@changes == [],
          do: "border-line-soft bg-panel",
          else:
            "sticky bottom-3 z-10 border-warn/40 bg-panel/95 shadow-lg shadow-black/25 backdrop-blur"
        )
      ]}
    >
      <p
        id="runtime-state"
        class={[
          "flex min-w-0 flex-1 items-center gap-1.5 text-[11px]",
          if(@changes == [], do: "text-faint", else: "text-warn-strong")
        ]}
      >
        <span class={[
          "size-1.5 shrink-0 rounded-full",
          if(@changes == [], do: "bg-faint/60", else: "bg-warn")
        ]}></span>
        <span :if={@changes == []}>Nothing to apply</span>
        <span :if={@changes != []} class="min-w-0 truncate">
          To apply: <span class="text-ink">{Enum.map_join(@changes, ", ", & &1.label)}</span>
        </span>
      </p>
      <.button id="runtime-apply" type="submit" variant="primary" disabled={@changes == []}>
        Apply…
      </.button>
    </div>
    """
  end

  attr :changes, :list, required: true
  attr :vm, :any, required: true
  attr :settings, :any, required: true

  # What Apply would change, by when each change reaches the VM: at once,
  # at its next start, or when it is recreated; before there is a VM, both
  # of those when it is created. Nothing is saved until you confirm.
  defp runtime_review(assigns) do
    by_group = Enum.group_by(assigns.changes, &review_group(&1.applies, assigns.vm))

    groups =
      for group <- [:now, :next_start, :recreate, :create],
          Map.has_key?(by_group, group),
          do: {group, Map.fetch!(by_group, group)}

    assigns =
      assign(assigns,
        groups: groups,
        enabling_nested?:
          Enum.any?(assigns.changes, &(&1.field == :nested_virt)) and
            not assigns.settings.nested_virt
      )

    ~H"""
    <div
      id="runtime-review"
      phx-hook="Modal"
      class="fixed inset-0 z-50 flex items-center justify-center p-6"
      role="dialog"
      aria-modal="true"
      aria-labelledby="runtime-review-title"
      phx-window-keydown="cancel_runtime_review"
      phx-key="Escape"
    >
      <div class="absolute inset-0 bg-black/50" phx-click="cancel_runtime_review"></div>
      <div class="relative flex max-h-full w-full max-w-lg flex-col overflow-hidden rounded-xl border border-line bg-panel shadow-2xl shadow-black/30 dark:shadow-black/60">
        <div class="border-b border-line-soft px-5 py-4">
          <p id="runtime-review-title" class="text-[15px] font-semibold text-ink">
            Apply {plural(length(@changes), "change", "changes")}
          </p>
          <p class="mt-1 text-xs leading-5 text-muted">
            Apply saves them all now; each reaches the VM as its group says.
          </p>
        </div>
        <div class="min-h-0 flex-1 space-y-4 overflow-y-auto px-5 py-4">
          <section
            :for={{applies, changes} <- @groups}
            id={"runtime-review-#{applies}"}
            class="space-y-1.5"
          >
            <header class="flex items-start gap-2">
              <span class={[
                "mt-px flex size-5 shrink-0 items-center justify-center rounded-md border",
                review_tone(applies)
              ]}>
                <.icon name={review_icon(applies)} class="size-3" />
              </span>
              <div class="min-w-0">
                <p class="text-xs font-semibold text-ink">{review_title(applies, @vm)}</p>
                <p class="text-[11px] leading-4 text-muted">{review_text(applies, @vm)}</p>
              </div>
            </header>
            <ul class="ml-7 divide-y divide-line-soft/60 rounded-lg border border-line-soft bg-deep/30">
              <li
                :for={change <- changes}
                id={"runtime-review-#{change.field}"}
                class="flex items-baseline gap-3 px-3 py-1.5 text-[11px]"
              >
                <span class="min-w-0 flex-1 truncate text-ink">{change.label}</span>
                <span class="shrink-0 tabular-nums text-muted">{change.text}</span>
              </li>
            </ul>
            <p
              :if={applies in [:recreate, :create] and @enabling_nested?}
              id="runtime-review-nested-warning"
              class="ml-7 flex items-start gap-1.5 rounded-lg border border-warn/30 bg-warn-soft/20 px-3 py-2 text-[11px] leading-4 text-ink"
            >
              <.icon
                name="hero-exclamation-triangle-micro"
                class="mt-px size-3.5 shrink-0 text-warn"
              />
              {nested_virt_warning()}
            </p>
          </section>
        </div>
        <div class="flex items-center justify-end gap-2 border-t border-line-soft bg-deep/30 px-5 py-3">
          <.button type="button" id="runtime-review-cancel" phx-click="cancel_runtime_review">
            Cancel
          </.button>
          <.button
            type="button"
            id="runtime-review-apply"
            variant="primary"
            phx-click="apply_runtime"
            phx-mounted={JS.focus()}
          >
            Apply
          </.button>
        </div>
      </div>
    </div>
    """
  end

  defp review_group(:now, _vm), do: :now
  defp review_group(_applies, %{exists?: false}), do: :create
  defp review_group(applies, _vm), do: applies

  defp review_icon(:now), do: "hero-bolt-micro"
  defp review_icon(:next_start), do: "hero-arrow-path-micro"
  defp review_icon(_group), do: "hero-cube-transparent-micro"

  defp review_tone(:now), do: "border-ok/40 bg-ok-soft/30 text-ok-strong"
  defp review_tone(_group), do: "border-warn/40 bg-warn-soft/30 text-warn-strong"

  defp review_title(:now, _vm), do: "At once"
  defp review_title(:next_start, %{status: :running}), do: "After a restart"
  defp review_title(:next_start, _vm), do: "At the VM's next start"
  defp review_title(:recreate, _vm), do: "After a recreate"
  defp review_title(:create, _vm), do: "When the VM is created"

  defp review_text(:now, _vm), do: "Agents and requests get these from now on."

  defp review_text(:next_start, %{status: :running}),
    do: "The VM runs with the old ones until you stop and start it."

  defp review_text(:next_start, _vm), do: "The VM is stopped: they apply when you start it."

  defp review_text(:recreate, _vm),
    do:
      "Recreating starts a fresh root filesystem from the image; you choose what happens to its Home and Cache."

  defp review_text(:create, _vm), do: "There is no VM yet: it starts with these."

  # Every setting of the Runtime tab's form, in the order the page shows
  # them: the form it is in, its name in a list, when a change applies, and
  # how a change reads (a unit, a switch, or a text).
  @runtime_settings [
    {:vm, :cpus, "CPUs", :recreate, "CPUs"},
    {:vm, :memory_gib, "Memory", :recreate, "GiB"},
    {:vm, :disk_gib, "Root disk", :recreate, "GiB"},
    {:vm, :home_gib, "Home disk", :next_start, "GiB"},
    {:vm, :cache_gib, "Cache disk", :next_start, "GiB"},
    {:vm, :work_gib, "Work disk", :next_start, "GiB"},
    {:vm, :hold_seconds, "Approval wait", :now, "s"},
    {:vm, :log_body_kib, "Log, of each body", :now, "KiB"},
    {:features, :timeline_recording, "Timeline recording", :now, :switch},
    {:features, :optmem, "Agent memory", :next_start, :switch},
    {:features, :nested_virt, "VMs inside the VM", :recreate, :switch},
    {:features, :way_of_working, "Your way of working", :next_start, :text},
    {:features, :host_notes, "Your notes", :now, :text},
    {:features, :confine_reads, "Folders confined commands may read", :now, :text}
  ]

  @doc """
  What the Runtime tab's form holds other than what is applied, in the
  order the page shows it: each change's field, its name, when it applies
  (`:now`, `:next_start` or `:recreate`) and how it reads ("4 → 8 CPUs",
  "Off → On", "Edited").

  The size fields are compared with the settings, the features with the
  values the form was drawn from. A browser sends a text's line breaks as
  CRLF, which is no change.
  """
  @spec runtime_changes(Phoenix.HTML.Form.t(), Phoenix.HTML.Form.t(), struct()) :: [map()]
  def runtime_changes(vm_form, features_form, settings) do
    base =
      case Jason.decode(features_form.params["_base"] || "") do
        {:ok, %{} = base} -> base
        _ -> %{}
      end

    for {form, field, label, applies, kind} <- @runtime_settings,
        {from, to} <- [runtime_values(form, field, vm_form, features_form, settings, base)],
        from != nil and lf(from) != lf(to),
        do: %{field: field, label: label, applies: applies, text: change_text(from, to, kind)}
  end

  defp runtime_values(:vm, field, vm_form, _features_form, settings, _base),
    do: {to_string(Map.fetch!(settings, field)), to_string(vm_form[field].value)}

  defp runtime_values(:features, field, _vm_form, features_form, _settings, base) do
    key = Atom.to_string(field)
    {base[key], features_form.params[key]}
  end

  defp change_text(from, to, :switch), do: "#{on_off(from)} → #{on_off(to)}"

  defp change_text(from, to, :text) do
    cond do
      String.trim(from) == "" -> "Written"
      String.trim(to || "") == "" -> "Emptied"
      true -> "Edited"
    end
  end

  defp change_text(from, to, unit), do: "#{from} → #{to} #{unit}"

  defp on_off("true"), do: "On"
  defp on_off(_value), do: "Off"

  defp lf(value) when is_binary(value), do: String.replace(value, "\r\n", "\n")
  defp lf(value), do: value

  attr :id, :string, required: true
  attr :field, Phoenix.HTML.FormField, required: true
  attr :labelledby, :string, required: true

  # A switch in a form: a checkbox, so Apply sends it with the rest, drawn
  # as `MWTClientWeb.UIComponents.switch/1` is.
  defp form_switch(assigns) do
    ~H"""
    <label class="relative inline-flex shrink-0 cursor-pointer items-center">
      <input type="hidden" name={@field.name} value="false" />
      <input
        type="checkbox"
        role="switch"
        id={@id}
        name={@field.name}
        value="true"
        checked={@field.value in [true, "true"]}
        aria-labelledby={@labelledby}
        class="peer sr-only"
      />
      <span class="h-5 w-9 rounded-full border border-line bg-deep transition-colors duration-200 hover:border-muted peer-checked:border-ok/60 peer-checked:bg-ok/80 peer-focus-visible:outline-2 peer-focus-visible:outline-offset-2 peer-focus-visible:outline-accent"></span>
      <span class="pointer-events-none absolute left-[3px] top-1/2 size-3.5 -translate-y-1/2 rounded-full bg-muted shadow-sm transition-transform duration-200 peer-checked:translate-x-4 peer-checked:bg-white"></span>
    </label>
    """
  end

  attr :form, :any, required: true
  attr :error, :string, default: nil

  # Agents' memory, OptMem: MWT's own copy, at the commit it pins.
  defp optmem_feature(assigns) do
    pin = MWTClient.Sandbox.Memory.pin()

    assigns =
      assign(assigns,
        commit_url: "#{pin["REPOSITORY"]}/commit/#{pin["REVISION"]}",
        commit: String.slice(pin["REVISION"], 0, 7)
      )

    ~H"""
    <.feature_row id="settings-optmem" title="Agent memory" applies={:next_start} error={@error}>
      <:tag>
        <span class="font-mono text-[10px] font-normal text-faint">
          OptMem
          <a
            id="settings-optmem-commit"
            href={@commit_url}
            target="_blank"
            rel="noopener noreferrer"
            class="text-accent hover:underline"
          >{@commit}</a>
        </span>
      </:tag>
      <:help>
        MWT's own copy of OptMem, at that commit, whatever this machine has. Off, the VM gets no memo and agents aren't told of it; what they noted stays, on its disk and in ~/mwt-vm/optmem.
      </:help>
      <:control>
        <.form_switch id="optmem" field={@form[:optmem]} labelledby="settings-optmem-label" />
      </:control>
      <span id="settings-optmem-text">
        Agents keep a memory across tasks with <code class="font-mono text-ink">~/.optmem/memo</code>.
      </span>
    </.feature_row>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :applies, :atom, required: true, values: [:recreate, :next_start, :now]
  attr :error, :string, default: nil
  slot :tag, doc: "beside the name, as a disk's path is in Size and timing"
  slot :help
  slot :control, required: true
  slot :inner_block, required: true

  # A feature on one row, as a setting is in Size and timing: its name, a
  # "?", when a change applies, its switch, and a line on what it does.
  defp feature_row(assigns) do
    ~H"""
    <section id={@id} class="flex items-start gap-4 px-4 py-3">
      <div class="min-w-0 flex-1">
        <h3 class="flex flex-wrap items-center gap-1.5 text-xs font-medium text-ink">
          <span id={"#{@id}-label"}>{@title}</span>
          {render_slot(@tag)}
          <.help :if={@help != []} id={"#{@id}-help"} label={"About #{@title}"}>
            {render_slot(@help)}
          </.help>
          <.applies_chip applies={@applies} />
        </h3>
        <div class="mt-1 text-[11px] leading-4 text-muted">{render_slot(@inner_block)}</div>
        <p :if={@error} id={"#{@id}-error"} class="mt-1 text-[11px] text-bad">{@error}</p>
      </div>
      <div class="pt-px">{render_slot(@control)}</div>
    </section>
    """
  end

  attr :applies, :atom, required: true, values: [:recreate, :next_start, :now]

  defp applies_chip(assigns) do
    ~H"""
    <span
      class="rounded border border-line-soft px-1.5 py-px text-[9px] font-medium uppercase tracking-wide text-faint"
      title={applies_text(@applies)}
    >
      {applies_label(@applies)}
    </span>
    """
  end

  attr :form, :any, required: true
  attr :settings, :any, required: true
  attr :host, :any, required: true
  attr :error, :string, default: nil

  defp nested_virt_feature(assigns) do
    ~H"""
    <.feature_row
      id="settings-nested-virt"
      title="VMs inside the VM"
      applies={:recreate}
      error={@error}
    >
      <:help>
        It exposes the host virtualization interface to processes inside the VM. The change applies when the VM is recreated.
      </:help>
      <:control>
        <.form_switch
          :if={@settings.nested_virt or @host == :allowed}
          id="nested-virt"
          field={@form[:nested_virt]}
          labelledby="settings-nested-virt-label"
        />
      </:control>
      The VM runs VMs of its own: QEMU, an Android emulator, MWT's own VM tests.
      <span :if={@host == :allowed} id="nested-virt-host" class="text-ok-strong">
        {nested_virt_text(@host)}
      </span>
      <span
        :if={@host != :allowed}
        id="nested-virt-host"
        class="mt-2 block rounded-lg border border-warn/30 bg-warn-soft/20 px-3 py-2 text-ink"
      >
        {nested_virt_text(@host)}
        <code
          :if={match?({:off, _}, @host)}
          id="nested-virt-enable"
          class="mt-1.5 block select-all font-mono"
        >
          {NestedVirt.enable_line(elem(@host, 1))}
        </code>
      </span>
    </.feature_row>
    """
  end

  @doc "What this machine allows, in a sentence, for `MWTClient.Sandbox.NestedVirt.host/1`."
  @spec nested_virt_text(NestedVirt.host()) :: String.t()
  def nested_virt_text(:allowed), do: "This machine allows it."

  def nested_virt_text({:off, module}),
    do:
      "This machine's KVM (#{module}) was loaded without nesting. To allow it, put this line in a file in /etc/modprobe.d and reload #{module}, or restart."

  def nested_virt_text(:unavailable),
    do:
      "This machine's CPU offers no hardware virtualization to MWT, so the VM can't be given it."

  defp nested_virt_warning do
    "Every process in the VM will reach more of this machine's kernel: the code that " <>
      "emulates the CPU's virtualization, where several escapes from VMs were found."
  end

  attr :host, :map, required: true
  attr :form, :any, required: true
  attr :errors, :map, required: true

  # This machine as agents see it: your notes and the folders a confined
  # command reads, side by side, under what MWT found here itself.
  defp host_feature(assigns) do
    ~H"""
    <section id="settings-host" class="space-y-3 px-4 py-3">
      <.text_header id="settings-host" title="This machine" applies={:now}>
        <:help>
          What an agent reads before it asks to run a command here: your notes, this machine's system and the tools found on it.
        </:help>
        <:action>
          <button
            type="button"
            id="host-probe"
            phx-click="probe_host"
            disabled={@host.probing?}
            class="cursor-pointer text-[11px] text-accent hover:underline disabled:cursor-default disabled:opacity-50"
          >
            Look for tools again
          </button>
        </:action>
      </.text_header>
      <p id="host-tools" class="text-[11px] leading-4 text-muted">
        Agents also read {@host.facts.os}, {@host.facts.arch}, {@host.facts.shell}, and
        <%= cond do %>
          <% @host.probing? -> %>
            the tools found (looking…).
          <% is_nil(@host.tools) -> %>
            the tools found (not checked yet).
          <% true -> %>
            {length(@host.tools)} tools found.
        <% end %>
      </p>
      <div class="grid gap-3 lg:grid-cols-2">
        <div class="space-y-1.5">
          <label for="host-notes" class="flex items-center gap-1.5 text-[11px] font-medium text-ink">
            Your notes
            <.help id="host-notes-help" label="About your notes">
              Anything an agent should know before it asks to run a command here: how the VPN comes up, which Kubernetes contexts exist, what not to touch. Up to 4,000 characters; agents read them at once.
            </.help>
          </label>
          <.input
            field={@form[:host_notes]}
            id="host-notes"
            type="textarea"
            rows="4"
            placeholder="e.g. The work VPN comes up with openvpn3 session-start --config work. Kubernetes contexts: staging, prod."
            class={[
              input_classes(),
              "leading-5",
              if(@errors[:host_notes] || @errors[:confine_reads], do: "border-bad/70")
            ]}
          />
        </div>
        <div class="space-y-1.5">
          <label for="host-reads" class="flex items-center gap-1.5 text-[11px] font-medium text-ink">
            Folders confined commands may read
            <.help id="host-reads-help" label="About these folders">
              A confined action runs in a bubble with an empty home: these folders of yours are the only ones it sees, read-only, each with what it links to. Where your tools live. One a line; leave it empty for those your login shell's PATH runs tools from.
            </.help>
          </label>
          <.input
            field={@form[:confine_reads]}
            id="host-reads"
            type="textarea"
            rows="4"
            placeholder="From your PATH: ~/.local/bin, ~/.local/share/mise/shims, …"
            class={[input_classes(), "font-mono text-xs leading-5"]}
          />
        </div>
      </div>
      <p
        :if={@errors[:host_notes] || @errors[:confine_reads]}
        id="host-notes-error"
        class="text-[11px] text-bad"
      >
        {@errors[:host_notes] || @errors[:confine_reads]}
      </p>
      <details id="host-preview" class="group/preview">
        <summary class="flex cursor-pointer list-none items-center gap-1 text-[11px] text-accent hover:underline [&::-webkit-details-marker]:hidden">
          <.icon
            name="hero-chevron-right-micro"
            class="size-3 transition-transform group-open/preview:rotate-90"
          /> What agents read
        </summary>
        <pre
          id="host-text"
          class="mt-2 max-h-80 overflow-auto whitespace-pre-wrap rounded-lg border border-line-soft bg-deep/50 p-2.5 font-mono text-[10px] leading-4 text-ink"
        >{@host.text}</pre>
      </details>
    </section>
    """
  end

  attr :form, :any, required: true
  attr :error, :string, default: nil

  defp way_of_working_feature(assigns) do
    ~H"""
    <section id="settings-way-of-working" class="space-y-2 px-4 py-3">
      <.text_header id="settings-way-of-working" title="Your way of working" applies={:next_start}>
        <:help>
          How you like to work with agents, in your words. Every agent in the VM reads it beside MWT's instructions. Empty, they read only MWT's.
        </:help>
        <:action>
          <button
            type="button"
            id="way-of-working-example"
            phx-click="way_of_working_example"
            data-confirm="Put MWT's example in the field, in place of what is there? It takes effect after Apply and the next VM start."
            class="cursor-pointer text-[11px] text-accent hover:underline"
          >
            Start from MWT's example
          </button>
        </:action>
      </.text_header>
      <.input
        field={@form[:way_of_working]}
        id="way-of-working-text"
        type="textarea"
        phx-hook=".WayOfWorkingText"
        rows="10"
        aria-labelledby="settings-way-of-working-label"
        placeholder="Empty, agents read only MWT's instructions. Write how you like to work with them, or start from MWT's example."
        class={[input_classes(), "font-mono text-xs leading-5", @error && "border-bad/70"]}
      />
      <p :if={@error} id="way-of-working-error" class="text-[11px] text-bad">
        {@error}
      </p>
    </section>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".WayOfWorkingText">
      // A focused field keeps its browser value during ordinary patches.
      export default {
        mounted() {
          this.handleEvent("way_of_working_fill", ({text}) => {
            this.el.value = text
            this.el.scrollTop = 0
          })
        }
      }
    </script>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :applies, :atom, required: true, values: [:recreate, :next_start, :now]
  slot :help
  slot :action

  # The head of a text agents read: its name, a "?", when a change applies,
  # and what helps fill it, on the right.
  defp text_header(assigns) do
    ~H"""
    <header class="flex flex-wrap items-center gap-x-3 gap-y-1">
      <h3 class="flex min-w-0 flex-1 items-center gap-1.5 text-xs font-medium text-ink">
        <span id={"#{@id}-label"}>{@title}</span>
        <.help :if={@help != []} id={"#{@id}-help"} label={"About #{@title}"}>
          {render_slot(@help)}
        </.help>
        <.applies_chip applies={@applies} />
      </h3>
      {render_slot(@action)}
    </header>
    """
  end

  # The picker opens where the latest shared folder sits, or in your home.
  defp pick_from([]), do: System.user_home() || ""
  defp pick_from(shares), do: shares |> List.last() |> Map.fetch!(:path) |> Path.dirname()

  ## Build

  defp image_tab(assigns) do
    current = Enum.find(assigns.builds, &(&1.ref == assigns.image.tag))
    log? = assigns.image.building? or assigns.image.log != [] or assigns.image.error != nil

    assigns =
      assign(assigns,
        current: current,
        parts: Image.parts(assigns.settings.image_layer),
        log?: log?,
        pane: assigns.image_pane || if(log?, do: :log, else: :full),
        upgraded?: LayerVersions.upgraded?(assigns.settings, assigns.layer_versions),
        different_default?: assigns.settings.image_layer != Image.default_layer(),
        edited?: current != nil and current.layer != assigns.settings.image_layer
      )

    ~H"""
    <.card id="settings-image" title="The VM's image" class="mb-5" body_class="">
      <:help>
        Three parts, built with podman on this machine and handed to microsandbox: MWT's base (Ubuntu, with what MWT itself runs in the VM), your layer (the VM's tools, yours to edit) and MWT's final layer, which points the VM at /mnt/mwt and /cache, checks that what MWT runs is still there, and lists the checksum of every file for the image check. The build runs here, in a rootless podman container, which isolates less than the VM: install scripts in your layer run there.
      </:help>
      <:actions>
        <span
          id="image-state"
          class={[
            "rounded-full border px-2 py-0.5 text-[10px] font-medium",
            cond do
              @image.building? -> "border-warn/40 bg-warn-soft/40 text-warn-strong"
              @image[:error] -> "border-bad/40 bg-bad-soft/40 text-bad"
              @image.loaded? -> "border-ok/30 bg-ok-soft/40 text-ok-strong"
              true -> "border-line text-muted"
            end
          ]}
          title={@image[:error]}
        >
          <%= cond do %>
            <% @image.building? -> %>
              Building…
            <% @image[:error] && @image.loaded? -> %>
              Last build failed
            <% @image[:error] -> %>
              Build failed
            <% @image.loaded? -> %>
              Built
            <% true -> %>
              Not built
          <% end %>
        </span>
        <.button
          :if={@image.loaded?}
          id="image-build-fresh"
          variant="secondary"
          phx-click="build_image"
          phx-value-cache="false"
          disabled={@image.building? or not @tools.podman}
          title="Builds every step again and pulls the base afresh, for a build that may hold something damaged or stale"
        >
          Rebuild without cache
        </.button>
        <.button
          id="image-build"
          variant={if(@image.loaded?, do: "secondary", else: "primary")}
          phx-click="build_image"
          disabled={@image.building? or not @tools.podman}
        >
          <.icon name="hero-wrench-screwdriver-micro" class="size-3.5" />
          {if @image.loaded?, do: "Rebuild", else: "Build"}
        </.button>
      </:actions>

      <div
        id="image-setup-guide"
        class="flex flex-wrap items-center gap-x-4 gap-y-2 border-b border-line-soft px-4 py-2.5"
      >
        <p class="flex-1 text-[11px] leading-5 text-muted">
          Save your layer, build it, then recreate the VM to use it.
        </p>
        <.form
          for={@name_form}
          id="image-name-form"
          phx-change="image_name_changed"
          phx-submit="save_image_name"
          class="flex items-center gap-2"
        >
          <label for="image-name" class="text-[11px] font-medium text-muted">Name</label>
          <input
            type="text"
            id="image-name"
            phx-debounce="300"
            name={@name_form[:name].name}
            value={@name_form[:name].value}
            spellcheck="false"
            autocomplete="off"
            class={[
              "w-52 rounded-md border bg-deep px-2 py-1 font-mono text-xs text-ink outline-none focus:border-accent/60",
              if(@name_error, do: "border-bad/70", else: "border-line")
            ]}
          />
          <.help id="image-name-help" label="About the image name">
            Each build is tagged with its date and number, like
            <span class="font-mono">{@settings.image_name}:{Date.to_iso8601(Date.utc_today())}.1</span>
          </.help>
          <.button type="submit" id="image-name-save">Save</.button>
        </.form>
        <p :if={@name_error} id="image-name-error" class="w-full text-right text-[11px] text-bad">
          {@name_error}
        </p>
      </div>

      <p
        :if={@upgraded?}
        id="layer-upgraded"
        class="flex items-start gap-2 border-b border-accent/30 bg-accent-soft/20 px-4 py-2 text-[11px] leading-5 text-ink"
      >
        <.icon name="hero-information-circle-micro" class="mt-0.5 size-3.5 shrink-0 text-accent" />
        <span class="flex-1">
          MWT now keeps the base of the image, Ubuntu with what MWT runs in the VM, so your layer has no FROM. Your whole Containerfile is the newest version here, and you're on MWT's default layer: bring over what you added, then save and build.
        </span>
      </p>

      <p
        :if={@different_default? and not @upgraded?}
        id="layer-default-differs"
        class="flex items-center gap-2 border-b border-line-soft bg-accent-soft/20 px-4 py-2 text-[11px] text-ink"
      >
        <.icon name="hero-information-circle-micro" class="size-3.5 shrink-0 text-accent" />
        <span class="flex-1">
          Your layer differs from MWT's current default. To adopt it, choose "Start from MWT's default", review, save and build.
        </span>
      </p>

      <p
        :if={@edited?}
        id="layer-edited"
        class="flex items-center gap-2 border-b border-warn/30 bg-warn-soft/25 px-4 py-2 text-[11px] text-ink"
      >
        <.icon name="hero-pencil-square-micro" class="size-3.5 text-warn" />
        Your layer changed since the current build. Build to use it.
      </p>

      <p
        :if={not @tools.podman}
        class="flex items-center gap-2 border-b border-bad/30 bg-bad-soft/20 px-4 py-2 text-[11px] text-bad"
      >
        <.icon name="hero-x-circle-micro" class="size-3.5 shrink-0" />
        podman is not installed, so the image can't be built.
      </p>

      <div class="grid gap-0 lg:grid-cols-[minmax(0,1.2fr)_minmax(0,1fr)]">
        <.form
          for={@layer_form}
          id="layer-form"
          phx-change="layer_changed"
          phx-submit="save_layer"
          class="flex min-w-0 flex-col border-line-soft lg:border-r"
        >
          <div class="flex items-center gap-2 border-b border-line-soft px-4 py-2">
            <p class="flex flex-1 items-center gap-1.5 text-[10px] font-semibold uppercase tracking-wide text-muted">
              Your layer
              <.help id="layer-help" label="About your layer">
                Containerfile instructions after MWT's base: no FROM. Each save keeps the layer it replaced, under Versions.
              </.help>
            </p>
            <.versions_button id="layer-versions-button" open={@layer_versions_open} />
            <button
              type="button"
              id="layer-reset"
              phx-click="reset_layer"
              data-confirm="Put MWT's default in the field, in place of what is there? Nothing is saved until you save it."
              class="cursor-pointer rounded px-1.5 py-0.5 text-[10px] text-faint transition-colors hover:bg-hover hover:text-ink"
            >
              Start from MWT's default
            </button>
          </div>
          <textarea
            name={@layer_form[:image_layer].name}
            id="image-layer"
            phx-debounce="400"
            spellcheck="false"
            rows="18"
            class="min-h-80 w-full flex-1 resize-y border-0 bg-deep px-4 py-3 font-mono text-[11px] leading-5 text-ink outline-none focus:ring-2 focus:ring-inset focus:ring-accent/25"
          >{@layer_form[:image_layer].value}</textarea>
          <div class="flex items-center gap-2 border-t border-line-soft px-4 py-2">
            <p :if={@layer_error} id="layer-error" class="flex-1 text-[11px] text-bad">
              {@layer_error}
            </p>
            <p
              :if={is_nil(@layer_error)}
              class="flex-1 truncate font-mono text-[10px] text-faint"
              title={@image.tag}
            >
              {@image.tag || "not built yet"}
            </p>
            <.button type="submit" id="layer-save">Save</.button>
          </div>
        </.form>

        <.versions_panel
          :if={@layer_versions_open}
          id="layer-versions"
          kind={:layer}
          class="min-w-0 max-h-[36rem]"
          versions={@layer_versions}
          selected={@layer_version}
          current={%{text: @settings.image_layer}}
          empty="No earlier versions yet. One is kept before every save and every restore."
        />

        <div :if={not @layer_versions_open} class="flex min-w-0 flex-col">
          <div class="flex items-center gap-1 border-b border-line-soft px-2 py-1.5">
            <button
              type="button"
              id="image-pane-full"
              phx-click="image_pane"
              phx-value-pane="full"
              aria-pressed={to_string(@pane == :full)}
              class={[
                "cursor-pointer rounded px-2 py-0.5 text-[10px] font-semibold uppercase tracking-wide transition-colors",
                if(@pane == :full, do: "bg-active text-ink", else: "text-muted hover:text-ink")
              ]}
            >
              What podman builds
            </button>
            <button
              :if={@log?}
              type="button"
              id="image-pane-log"
              phx-click="image_pane"
              phx-value-pane="log"
              aria-pressed={to_string(@pane == :log)}
              class={[
                "flex cursor-pointer items-center gap-1.5 rounded px-2 py-0.5 text-[10px] font-semibold uppercase tracking-wide transition-colors",
                if(@pane == :log, do: "bg-active text-ink", else: "text-muted hover:text-ink")
              ]}
            >
              Build log
              <.icon
                :if={@image.building?}
                name="hero-arrow-path-micro"
                class="size-3 animate-spin text-warn"
              />
            </button>
            <span class="flex-1"></span>
            <button
              :if={@pane == :full}
              id="image-full-copy"
              type="button"
              phx-hook="CopyText"
              phx-update="ignore"
              data-copy-target="image-full"
              class="cursor-pointer rounded px-2 py-0.5 text-[10px] text-accent transition-colors hover:bg-accent-soft"
            >Copy</button>
          </div>

          <%= if @pane == :log do %>
            <p
              :if={@image.error}
              id="image-error"
              class="border-b border-bad/30 bg-bad-soft/20 px-4 py-2 text-[11px] text-bad"
            >
              {@image.error}
            </p>
            <pre
              id="build-log"
              class="max-h-[36rem] min-h-48 flex-1 overflow-auto bg-deep/60 px-4 py-3 font-mono text-[10px] leading-4 text-muted"
              phx-no-curly-interpolation
            ><%= @image.log |> Enum.take(160) |> Enum.reverse() |> Enum.join("\n") %></pre>
          <% else %>
            <pre
              id="image-full"
              class="max-h-[36rem] min-h-48 flex-1 overflow-auto bg-deep/40 px-4 py-3 font-mono text-[10px] leading-4"
              phx-no-curly-interpolation
            ><%= for {{part, text}, index} <- Enum.with_index(@parts) do %><span id={"image-full-#{part}"} class={if(part == :yours, do: "text-ink", else: "text-faint")}><%= text %><%= if index < length(@parts) - 1, do: "\n\n", else: "\n" %></span><% end %></pre>
          <% end %>
        </div>
      </div>
    </.card>

    <.card id="settings-builds" title="Builds kept" body_class="">
      <:help>
        The current one and the two before it, as the VM image builds rule on the Storage page says, and the one the VM was created from. Going back means using a build, not the recipe: rebuilding the same layer later gives other versions. Each keeps the Containerfile podman built.
      </:help>
      <ul class="divide-y divide-line-soft">
        <li :if={@builds == []} id="builds-empty">
          <.empty icon="hero-archive-box">No build yet. Build the image above.</.empty>
        </li>
        <li
          :for={build <- @builds}
          id={"build-" <> String.replace(build.tag, ".", "-")}
          class="px-4 py-2.5"
        >
          <div class="flex flex-wrap items-center gap-3">
            <.icon
              name="hero-archive-box"
              class={[
                "size-4 shrink-0",
                if(build.ref == @image.tag, do: "text-accent", else: "text-faint")
              ]}
            />
            <span class="font-mono text-xs text-ink">{build.tag}</span>
            <span
              :if={build.ref == @image.tag}
              class="rounded-full border border-accent/30 bg-accent/10 px-1.5 py-px text-[9px] font-semibold uppercase tracking-wide text-accent"
            >
              current
            </span>
            <span
              :if={build.ref == @created_ref and @vm.exists?}
              class="rounded-full border border-ok/30 bg-ok-soft/40 px-1.5 py-px text-[9px] font-semibold uppercase tracking-wide text-ok-strong"
            >
              the VM runs it
            </span>
            <span class="text-[11px] text-muted">
              {Calendar.strftime(build.built_at, "%b %-d, %H:%M")} UTC
            </span>
            <span :if={build.size} class="text-[11px] text-faint">{gigabytes(build.size)}</span>
            <span class="flex-1"></span>
            <.button
              :if={build.ref != @image.tag}
              id={"build-use-" <> String.replace(build.tag, ".", "-")}
              phx-click="use_build"
              phx-value-ref={build.ref}
              disabled={@image.building?}
            >
              Make current
            </.button>
            <.button
              :if={build.ref != @image.tag and not (build.ref == @created_ref and @vm.exists?)}
              id={"build-delete-" <> String.replace(build.tag, ".", "-")}
              variant="danger"
              phx-click="delete_build"
              phx-value-ref={build.ref}
              data-confirm={"Delete #{build.ref} from microsandbox and podman?"}
              disabled={@image.building?}
            >
              Delete
            </.button>
          </div>
          <details :if={build.containerfile != ""} class="group mt-1.5 pl-7">
            <summary class="cursor-pointer list-none text-[10px] text-faint transition-colors hover:text-ink [&::-webkit-details-marker]:hidden">
              <.icon
                name="hero-chevron-right-micro"
                class="size-3 transition-transform group-open:rotate-90"
              /> Containerfile
            </summary>
            <pre
              id={"build-containerfile-" <> String.replace(build.tag, ".", "-")}
              class="mt-1.5 max-h-72 overflow-auto rounded-md bg-deep/60 px-3 py-2 font-mono text-[10px] leading-4 text-muted"
              phx-no-curly-interpolation
            ><%= String.trim(build.containerfile) %></pre>
          </details>
          <details :if={build.versions != ""} class="group mt-1.5 pl-7">
            <summary class="cursor-pointer list-none text-[10px] text-faint transition-colors hover:text-ink [&::-webkit-details-marker]:hidden">
              <.icon
                name="hero-chevron-right-micro"
                class="size-3 transition-transform group-open:rotate-90"
              /> What's in it
            </summary>
            <pre
              class="mt-1.5 max-h-56 overflow-auto rounded-md bg-deep/60 px-3 py-2 font-mono text-[10px] leading-4 text-muted"
              phx-no-curly-interpolation
            ><%= String.trim(build.versions) %></pre>
          </details>
        </li>
      </ul>
    </.card>
    """
  end

  defp gigabytes(bytes), do: "#{Float.round(bytes / 1_000_000_000, 2)} GB"
end
