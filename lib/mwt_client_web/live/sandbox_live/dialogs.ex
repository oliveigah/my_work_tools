defmodule MWTClientWeb.SandboxLive.Dialogs do
  @moduledoc """
  The dialog about what the VM keeps, `create/1`: before the VM is created
  or recreated, what happens to its Home and Cache, and whether its memory
  stays, starts from yours, or starts empty.
  """
  use MWTClientWeb, :html

  attr :mode, :atom, required: true, doc: ":create or :recreate"
  attr :vm, :any, required: true
  attr :image, :map, required: true
  attr :snapshots, :list, required: true
  attr :memory, :map, required: true
  attr :created_ref, :string, default: nil

  def create(assigns) do
    assigns =
      assign(assigns,
        target_tag: tag(assigns.image.tag),
        running_tag: tag(assigns.created_ref)
      )

    ~H"""
    <div
      id="create-dialog"
      phx-hook="Modal"
      class="fixed inset-0 z-50 flex items-center justify-center p-6"
      role="dialog"
      aria-modal="true"
      aria-labelledby="create-dialog-title"
      phx-window-keydown="close_create"
      phx-key="Escape"
    >
      <div class="absolute inset-0 bg-black/50" phx-click="close_create"></div>
      <.form
        for={%{}}
        as={:create}
        id="create-form"
        phx-submit="confirm_create"
        class="relative flex max-h-full w-full max-w-lg flex-col overflow-hidden rounded-xl border border-line bg-panel shadow-2xl shadow-black/30 dark:shadow-black/60"
      >
        <div class="border-b border-line-soft px-5 py-4">
          <p id="create-dialog-title" class="text-[15px] font-semibold text-ink">
            {if @mode == :recreate, do: "Recreate the VM", else: "Create the VM"}
          </p>
          <p class="mt-1 text-xs leading-5 text-muted">
            A fresh root filesystem from
            <span class="font-mono text-ink">{@image.tag}</span><span :if={
              @mode == :recreate and not is_nil(@running_tag) and @running_tag != @target_tag
            }> (it runs {@running_tag} now)</span>.<span :if={
              @mode == :recreate and @vm.status == :running
            }> It stops first: every agent and program running in it ends.</span>
            Your shared folders stay; choose what happens to the rest.
          </p>
        </div>

        <div class="min-h-0 flex-1 space-y-5 overflow-y-auto px-5 py-4">
          <fieldset id="create-home">
            <legend class="text-xs font-semibold text-ink">Home, /root</legend>
            <p class="mt-0.5 text-[11px] leading-4 text-muted">
              Logins, shell history, Zed's server and agent settings.
              <span :if={@mode == :recreate}>A copy is taken first, whatever you pick.</span>
            </p>
            <div class="mt-2 space-y-1.5">
              <.choice
                id="create-home-keep"
                name="create[home]"
                value="keep"
                checked
                title="Keep it"
                text="Logged-in agents stay logged in."
              />
              <.choice
                :for={snapshot <- @snapshots}
                id={"create-home-#{snapshot.id}"}
                name="create[home]"
                value={"snapshot:" <> snapshot.id}
                title={"Go back to the copy from #{Calendar.strftime(snapshot.taken_at, "%b %-d, %H:%M")} UTC"}
                text={
                  if snapshot.tag,
                    do:
                      "Taken while the VM ran #{snapshot.tag}#{if snapshot.tag == @target_tag, do: ", the tag you're recreating from", else: ""}.",
                    else: "Taken before an earlier recreate."
                }
                badge={snapshot.tag == @target_tag && "matches"}
              />
              <.choice
                id="create-home-empty"
                name="create[home]"
                value="empty"
                title="Start empty"
                text="Anything an agent left in Home that runs code (hooks, MCP servers, shell files) is gone. You log the agents in again. The VM's memory is apart: start it empty too, below, for a full reset."
                tone="warn"
              />
            </div>
          </fieldset>

          <fieldset id="create-cache">
            <legend class="text-xs font-semibold text-ink">Cache, /cache</legend>
            <p class="mt-0.5 text-[11px] leading-4 text-muted">
              Tool versions installed in the VM and package caches. Only speed is lost by clearing it.
            </p>
            <div class="mt-2 grid grid-cols-2 gap-1.5">
              <.choice
                id="create-cache-keep"
                name="create[cache]"
                value="keep"
                checked
                title="Keep it"
              />
              <.choice
                id="create-cache-clear"
                name="create[cache]"
                value="clear"
                title="Clear it"
                tone="warn"
              />
            </div>
          </fieldset>

          <fieldset id="create-memory">
            <legend class="text-xs font-semibold text-ink">The VM's memory, ~/.optmem</legend>
            <p class="mt-0.5 text-[11px] leading-4 text-muted">
              What agents wake with, on a disk of its own. MWT keeps a copy of it in ~/mwt-vm, which a VM whose memory is empty takes at boot.
            </p>
            <div class="mt-2 space-y-1.5">
              <.choice
                id="create-memory-keep"
                name="create[memory]"
                value="keep"
                checked
                title="Keep it"
              />
              <.choice
                :if={@memory.host?}
                id="create-seed-memory"
                name="create[memory]"
                value="mine"
                title="Start it from a copy of mine"
                text="Replaces what the VM remembers: it is moved aside in the VM, and in MWT's copy in ~/mwt-vm, never deleted. Copies every memory you have, work ones included, into a VM whose traffic is open by default."
              />
              <.choice
                id="create-memory-empty"
                name="create[memory]"
                value="empty"
                title="Start it empty"
                text="Agents wake with no past, so nothing an agent wrote there is read again as what to do. What the VM remembers and MWT's copy are moved aside, never deleted, and neither comes back at boot."
                tone="warn"
              />
            </div>
          </fieldset>
        </div>

        <div class="flex items-center justify-end gap-2 border-t border-line-soft px-5 py-3">
          <.button type="button" id="create-cancel" phx-click="close_create">Cancel</.button>
          <.button type="submit" id="create-confirm" variant="primary">
            {if @mode == :recreate, do: "Recreate", else: "Create and start"}
          </.button>
        </div>
      </.form>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :value, :string, required: true
  attr :title, :string, required: true
  attr :text, :string, default: nil
  attr :checked, :boolean, default: false
  attr :tone, :string, default: nil
  attr :badge, :any, default: nil

  defp choice(assigns) do
    ~H"""
    <label
      for={@id}
      class={[
        "flex cursor-pointer items-start gap-2.5 rounded-lg border px-3 py-2 transition-colors",
        "border-line-soft hover:border-line has-[:checked]:bg-active",
        if(@tone == "warn",
          do: "has-[:checked]:border-warn/50",
          else: "has-[:checked]:border-accent/50"
        )
      ]}
    >
      <input
        type="radio"
        id={@id}
        name={@name}
        value={@value}
        checked={@checked}
        class="mt-0.5 size-3.5 accent-[var(--color-accent)]"
      />
      <span class="min-w-0 flex-1">
        <span class="flex items-center gap-2 text-xs font-medium text-ink">
          {@title}
          <span
            :if={@badge}
            class="rounded-full border border-accent/30 bg-accent/10 px-1.5 text-[9px] font-semibold uppercase tracking-wide text-accent"
          >
            {@badge}
          </span>
        </span>
        <span :if={@text} class="mt-0.5 block text-[11px] leading-4 text-muted">{@text}</span>
      </span>
    </label>
    """
  end

  defp tag(nil), do: nil
  defp tag(ref), do: ref |> String.split(":", parts: 2) |> List.last()
end
