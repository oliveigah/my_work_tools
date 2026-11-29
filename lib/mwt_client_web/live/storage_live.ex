defmodule MWTClientWeb.StorageLive do
  @moduledoc """
  Storage: what MWT keeps for the signed-in identity, what it takes on
  this machine, and for how long.

    * **Your work** - notes, diagrams, flash cards and the small state
      the apps keep whole: counted and measured, never removed by a rule.
    * **Kept for a while** - every kind with a retention rule of its own
      (`MWTClient.Storage.Retention`): what it holds and its rule; opening
      one changes the rule, puts it back to its default, or clears the kind.
    * **Databases** - the two databases, the space free inside them, and
      what to do with them: compact, back up, check, apply the rules now.
    * **The VM** - its disks, the copies of Home, the rules for those and
      for image builds, and giving back the space the VM deleted.
    * **Logs** - MWT's log, the app's rather than the identity's
      (`MWTClient.LogFile`): where it is, what it takes, what it records and
      for how long, its latest problems, and clearing it.

  Measuring reads every page of both databases (`MWTClient.Storage.Usage`),
  so it runs in the background, as do the actions that take a while.
  """
  use MWTClientWeb, :live_view

  require Logger

  alias MWTClient.Accounts
  alias MWTClient.LogFile
  alias MWTClient.Sandbox
  alias MWTClient.Storage.Backups
  alias MWTClient.Storage.Janitor
  alias MWTClient.Storage.Maintenance
  alias MWTClient.Storage.Retention
  alias MWTClient.Storage.Usage

  @made [
    {"notes", "Notes", "hero-document-text"},
    {"diagrams", "Diagrams", "hero-square-3-stack-3d"},
    {"flashcards", "Flash cards", "hero-rectangle-stack"},
    {"handoffs", "Handoffs", "hero-inbox-arrow-down"},
    {"documents", "Saved state", "hero-cog-6-tooth"}
  ]

  @vm_kinds ~w(vm_snapshots vm_images)

  @levels [
    {"warning", "Problems only", "Warnings and errors, nothing else."},
    {"info", "Normal",
     "Also what MWT does: sign-ins, the VM starting and stopping, handoffs, updates, backups. The default."},
    {"debug", "Detailed",
     "Also MWT's own detail: each git command, sandbox task and msb run. To chase a bug: the log grows faster."}
  ]

  @problems 12

  @impl true
  def mount(_params, _session, socket) do
    username = socket.assigns.current_scope.user.username

    {:ok,
     socket
     |> assign(:page_title, "Storage")
     |> assign(:username, username)
     |> assign(:made, @made)
     |> assign(:kinds, Enum.reject(Retention.kinds(), &(&1.key in @vm_kinds)))
     |> assign(:vm_kinds, Enum.filter(Retention.kinds(), &(&1.key in @vm_kinds)))
     |> assign(:rules, Retention.rules(username))
     |> assign(:editing, nil)
     |> assign(:rule_form, nil)
     |> assign(:confirm, nil)
     |> assign(:working, nil)
     |> assign(:result, nil)
     |> assign(:usage, nil)
     |> assign(:space, nil)
     |> assign(:data_dir, Accounts.dir(username))
     |> assign(:last_backup, username |> Backups.list() |> List.first())
     |> assign(:log, nil)
     |> assign(:log_open, nil)
     |> assign(:show_problems, false)
     |> log_settings(LogFile.settings())
     |> measure()
     |> look_at_vm()
     |> read_log()}
  end

  @impl true
  def handle_event("edit_rule", %{"key" => key}, socket) do
    rule = Map.fetch!(socket.assigns.rules, key)
    params = Map.new(rule, fn {field, value} -> {Atom.to_string(field), form_value(value)} end)

    {:noreply,
     assign(socket,
       editing: key,
       confirm: nil,
       rule_form: to_form(params, as: :rule, id: "rule-form-#{key}")
     )}
  end

  def handle_event("cancel_rule", _params, socket),
    do: {:noreply, assign(socket, editing: nil, rule_form: nil, confirm: nil)}

  def handle_event("save_rule", %{"key" => key, "rule" => params}, socket) do
    case Retention.put(socket.assigns.username, key, params) do
      {:ok, rule} ->
        Logger.info("retention rule for #{key} set to #{Retention.describe(rule)}",
          system: :storage
        )

        {:noreply,
         socket
         |> assign(editing: nil, rule_form: nil)
         |> assign(:rules, Retention.rules(socket.assigns.username))
         |> put_flash(:info, "#{Retention.kind(key).label}: rule saved.")}

      {:error, errors} ->
        form =
          to_form(params,
            as: :rule,
            id: "rule-form-#{key}",
            errors: for({field, message} <- errors, do: {field, {message, []}}),
            action: :validate
          )

        {:noreply, assign(socket, :rule_form, form)}
    end
  end

  def handle_event("reset_rule", %{"key" => key}, socket) do
    :ok = Retention.reset(socket.assigns.username, key)
    Logger.info("retention rule for #{key} back to its default", system: :storage)

    {:noreply,
     socket
     |> assign(editing: nil, rule_form: nil)
     |> assign(:rules, Retention.rules(socket.assigns.username))
     |> put_flash(:info, "#{Retention.kind(key).label}: back to its default.")}
  end

  def handle_event("clear", %{"key" => key}, socket) when is_binary(key),
    do: {:noreply, assign(socket, :confirm, {:clear, key})}

  def handle_event("delete_snapshot", %{"id" => id}, socket),
    do: {:noreply, assign(socket, :confirm, {:snapshot, id})}

  def handle_event("clear_log", _params, socket), do: {:noreply, assign(socket, :confirm, :log)}

  def handle_event("cancel_confirm", _params, socket),
    do: {:noreply, assign(socket, :confirm, nil)}

  def handle_event("confirm", _params, %{assigns: %{confirm: {:clear, key}}} = socket) do
    true = key in Maintenance.clearable()
    :ok = Maintenance.clear(socket.assigns.username, key)
    Logger.info("#{key} cleared by hand", system: :storage)

    {:noreply,
     socket
     |> assign(confirm: nil, editing: nil, rule_form: nil)
     |> put_flash(:info, "#{Retention.kind(key).label}: cleared.")
     |> measure()}
  end

  def handle_event("confirm", _params, %{assigns: %{confirm: {:snapshot, id}}} = socket) do
    socket = assign(socket, :confirm, nil)

    case Sandbox.delete_snapshot(socket.assigns.username, id) do
      :ok -> {:noreply, socket |> put_flash(:info, "Copy of Home deleted.") |> look_at_vm()}
      {:error, :not_found} -> {:noreply, look_at_vm(socket)}
    end
  end

  def handle_event("confirm", _params, %{assigns: %{confirm: :log}} = socket) do
    :ok = LogFile.clear()

    {:noreply,
     socket
     |> assign(confirm: nil, log_open: nil)
     |> put_flash(:info, "The log is cleared.")
     |> read_log()}
  end

  def handle_event("confirm", _params, socket), do: {:noreply, assign(socket, :confirm, nil)}

  def handle_event("run", %{"action" => action}, %{assigns: %{working: nil}} = socket)
      when action in ~w(compact backup check sweep) do
    username = socket.assigns.username

    {:noreply,
     socket
     |> assign(:working, action)
     |> assign(:result, nil)
     |> start_async(:action, fn ->
       started = System.monotonic_time(:millisecond)
       result = run(action, username)
       {action, result, System.monotonic_time(:millisecond) - started}
     end)}
  end

  def handle_event("run", _params, socket), do: {:noreply, socket}

  def handle_event("reclaim", _params, socket) do
    case Sandbox.reclaim_space(socket.assigns.username) do
      :ok ->
        {:noreply, socket |> put_flash(:info, "Reclaiming the VM's disk space…") |> look_at_vm()}

      {:error, :running} ->
        {:noreply, put_flash(socket, :error, "Stop the VM first: its disks are in use.")}

      {:error, :busy} ->
        {:noreply, put_flash(socket, :error, "The VM is busy. Try again once it is done.")}

      {:error, {:needs, tools}} ->
        {:noreply,
         put_flash(socket, :error, "Install #{Enum.join(tools, ", ")} (e2fsprogs) first.")}
    end
  end

  def handle_event("change_log", %{"log" => params}, socket),
    do: {:noreply, assign(socket, :log_form, to_form(params, as: :log, id: "log-form"))}

  def handle_event("save_log", %{"log" => params}, socket) do
    case LogFile.put_settings(params) do
      {:ok, settings} ->
        {:noreply,
         socket
         |> log_settings(settings)
         |> put_flash(:info, "Log settings saved.")
         |> read_log()}

      {:error, errors} ->
        form =
          to_form(params,
            as: :log,
            id: "log-form",
            errors: for({field, message} <- errors, do: {field, {message, []}}),
            action: :validate
          )

        {:noreply, assign(socket, :log_form, form)}
    end
  end

  def handle_event("reset_log", _params, socket) do
    :ok = LogFile.reset_settings()

    {:noreply,
     socket
     |> log_settings(LogFile.settings())
     |> put_flash(:info, "Log settings back to their defaults.")
     |> read_log()}
  end

  def handle_event("toggle_problems", _params, socket),
    do: {:noreply, update(socket, :show_problems, &(not &1))}

  def handle_event("log_entry", %{"index" => index}, socket) do
    index = String.to_integer(index)
    {:noreply, update(socket, :log_open, &if(&1 == index, do: nil, else: index))}
  end

  def handle_event("refresh_log", _params, socket),
    do: {:noreply, socket |> assign(:log_open, nil) |> read_log()}

  @impl true
  def handle_async(:usage, {:ok, usage}, socket), do: {:noreply, assign(socket, :usage, usage)}

  def handle_async(:usage, {:exit, reason}, socket) do
    LogFile.async_exited(socket.view, "measuring", reason)
    {:noreply, assign(socket, :usage, {:error, inspect(reason)})}
  end

  def handle_async(:space, {:ok, space}, socket) do
    # While the VM's disks are being reclaimed, look again shortly.
    if space[:busy], do: Process.send_after(self(), :look_at_vm, 2_000)
    {:noreply, assign(socket, :space, space)}
  end

  def handle_async(:space, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, :space, :none)}

  def handle_async(:log, {:ok, log}, socket), do: {:noreply, assign(socket, :log, log)}

  def handle_async(:log, {:exit, reason}, socket) do
    LogFile.async_exited(socket.view, "reading the log", reason)
    {:noreply, assign(socket, :log, :unreadable)}
  end

  def handle_async(:action, {:ok, {action, result, ms}}, socket) do
    log_action(action, result, ms)

    {:noreply,
     socket
     |> assign(working: nil, result: {action, result})
     |> assign(:last_backup, socket.assigns.username |> Backups.list() |> List.first())
     |> measure()}
  end

  def handle_async(:action, {:exit, reason}, socket) do
    LogFile.async_exited(socket.view, "a storage action", reason)

    {:noreply,
     socket
     |> assign(:working, nil)
     |> put_flash(:error, "That didn't finish: #{inspect(reason)}")}
  end

  @impl true
  def handle_info(:look_at_vm, socket), do: {:noreply, look_at_vm(socket)}

  defp measure(socket) do
    username = socket.assigns.username
    start_async(socket, :usage, fn -> Usage.summary(username) end)
  end

  defp look_at_vm(socket) do
    username = socket.assigns.username

    start_async(socket, :space, fn ->
      try do
        Sandbox.space(username)
      catch
        :exit, _locked -> :none
      end
    end)
  end

  defp read_log(socket) do
    start_async(socket, :log, fn ->
      %{path: LogFile.path(), usage: LogFile.usage(), problems: LogFile.problems(@problems)}
    end)
  end

  defp log_settings(socket, settings) do
    params = %{
      "level" => settings.level,
      "days" => form_value(settings.days),
      "mb" => form_value(settings.mb)
    }

    socket
    |> assign(:log_settings, settings)
    |> assign(:log_form, to_form(params, as: :log, id: "log-form"))
  end

  defp run("compact", username), do: Maintenance.compact(username)
  defp run("backup", username), do: Backups.create(username)
  defp run("check", username), do: Maintenance.check(username)
  defp run("sweep", username), do: Janitor.sweep(username)

  # What the page says of each action, in the log too, with how long it took.
  defp log_action(action, result, ms) do
    level =
      case {action, result} do
        {"backup", {:error, _}} -> :error
        {"check", checks} when is_list(checks) or is_map(checks) -> check_level(checks)
        _done -> :info
      end

    Logger.log(level, "storage #{action} (#{ms} ms): #{result_text({action, result})}",
      system: :storage
    )
  end

  defp check_level(checks),
    do: if(Enum.all?(checks, fn {_name, check} -> check == :ok end), do: :info, else: :error)

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      notices={@notices}
      update={@update}
      sandbox_waiting={@sandbox_waiting}
      notifications={@notifications}
      places={@places}
    >
      <div class="flex min-h-0 flex-1 justify-center overflow-y-auto px-6 py-8">
        <div class="w-full max-w-3xl">
          <header class="mb-8 flex items-end gap-6">
            <div class="min-w-0 flex-1">
              <h1 class="text-xl font-semibold tracking-tight">Storage</h1>
              <p class="mt-1 text-[13px] leading-relaxed text-muted">
                What MWT keeps for {@username} on this machine, and for how long. All of it is encrypted with a key only your password opens.
              </p>
            </div>
            <div id="storage-total" class="shrink-0 text-right">
              <p class="text-xl font-semibold tabular-nums">
                {if is_map(@usage), do: bytes(total(@usage)), else: "…"}
              </p>
              <p class="text-[11px] text-faint">on this machine, the VM aside</p>
            </div>
          </header>

          <div class="flex flex-col gap-10">
            <.section
              id="storage-made"
              title="Your work"
              note="No rule ever removes these: delete them where you made them. Handoffs are archived a month after they land or close."
            >
              <div class="grid grid-cols-2 gap-px overflow-hidden rounded-xl border border-line bg-line-soft sm:grid-cols-5">
                <div :for={{key, label, icon} <- @made} id={"made-#{key}"} class="bg-panel px-4 py-3">
                  <p class="flex items-center gap-1.5 text-[11px] text-muted">
                    <.icon name={icon} class="size-3.5 text-faint" /> {label}
                  </p>
                  <p class="mt-1.5 text-[15px] font-semibold tabular-nums">
                    {measured(@usage, key, :items)}
                  </p>
                  <p class="text-[11px] text-faint tabular-nums">{measured(@usage, key, :bytes)}</p>
                </div>
              </div>
            </.section>

            <.section
              id="storage-kept"
              title="Kept for a while"
              note="Each kind has a rule of its own, applied a minute after you sign in and every hour. What a rule removes leaves room inside the databases for what comes next; Compact gives it back to the disk."
            >
              <div
                :if={is_map(@usage) and @usage.not_imported != %{}}
                id="storage-not-imported"
                class="mb-3 rounded-xl border border-warn/40 bg-warn-soft/30 px-4 py-3 text-[12px]"
              >
                <p class="font-medium text-warn-strong">
                  Some records from before couldn't be imported
                </p>
                <p :for={{file, failed} <- @usage.not_imported} class="mt-1 text-[11px] text-muted">
                  {failed.count} of {file}: kept, sealed with your password, in <span class="font-mono">legacy/{failed.kept}</span>. The first failed with: {String.slice(
                    failed.why,
                    0,
                    160
                  )}
                </p>
              </div>
              <ul class="divide-y divide-line-soft rounded-xl border border-line bg-panel">
                <.kind_row
                  :for={kind <- @kinds}
                  kind={kind}
                  rule={@rules[kind.key]}
                  usage={@usage}
                  editing={@editing}
                  rule_form={@rule_form}
                  confirm={@confirm}
                  clearable
                />
              </ul>
            </.section>

            <.section
              id="storage-files"
              title="Databases"
              note="Everything above lives in two encrypted files, with backups beside them."
            >
              <div class="rounded-xl border border-line bg-panel">
                <div class="divide-y divide-line-soft">
                  <div
                    :for={{name, label} <- [library: "library.db", journal: "journal.db"]}
                    id={"file-#{name}"}
                    class="flex items-baseline gap-4 px-4 py-3"
                  >
                    <span class="w-24 shrink-0 font-mono text-[12px]">{label}</span>
                    <span class="min-w-0 flex-1 truncate text-[11px] text-faint">
                      {file_free(@usage, name)}
                    </span>
                    <span class="text-[13px] font-medium tabular-nums">{file_bytes(@usage, name)}</span>
                  </div>
                </div>
                <div class="flex flex-wrap items-center gap-2 border-t border-line-soft px-4 py-3">
                  <.button
                    :for={
                      {action, label, icon} <- [
                        {"backup", "Back up now", "hero-archive-box-arrow-down"},
                        {"compact", "Compact", "hero-arrows-pointing-in"},
                        {"check", "Check", "hero-shield-check"},
                        {"sweep", "Apply the rules now", "hero-sparkles"}
                      ]
                    }
                    id={"run-#{action}"}
                    phx-click="run"
                    phx-value-action={action}
                    disabled={@working != nil}
                  >
                    <.icon
                      name={if(@working == action, do: "hero-arrow-path", else: icon)}
                      class={["size-3.5", @working == action && "motion-safe:animate-spin"]}
                    />
                    {label}
                  </.button>
                </div>
                <.result :if={@result} result={@result} />
                <dl class="grid gap-x-4 gap-y-1 border-t border-line-soft px-4 py-3 text-[11px] sm:grid-cols-[auto_1fr]">
                  <dt class="text-faint">Folder</dt>
                  <dd id="storage-dir" class="select-all break-all font-mono text-muted">
                    {@data_dir}
                  </dd>
                  <dt class="text-faint">Last backup</dt>
                  <dd id="storage-last-backup" class="text-muted">
                    {if @last_backup, do: date(@last_backup.at), else: "None yet"}
                  </dd>
                </dl>
              </div>
            </.section>

            <.section
              id="storage-vm"
              title="The VM"
              note="The agent sandbox's disks, the copies of Home kept before a recreate, and image builds."
            >
              <div class="rounded-xl border border-line bg-panel">
                <%= case @space do %>
                  <% nil -> %>
                    <p class="px-4 py-3 text-[12px] text-muted">Looking at the VM's disks…</p>
                  <% :none -> %>
                    <p id="vm-none" class="px-4 py-3 text-[12px] text-muted">
                      The agent sandbox isn't running.
                    </p>
                  <% space -> %>
                    <.vm_space space={space} confirm={@confirm} />
                <% end %>
                <ul class="divide-y divide-line-soft border-t border-line-soft">
                  <.kind_row
                    :for={kind <- @vm_kinds}
                    kind={kind}
                    rule={@rules[kind.key]}
                    usage={nil}
                    editing={@editing}
                    rule_form={@rule_form}
                    confirm={@confirm}
                    clearable={false}
                  />
                </ul>
              </div>
            </.section>

            <.section
              id="storage-logs"
              title="Logs"
              note="MWT's log, for every identity on this machine: what MWT did and what went wrong, to find out why afterwards. It never holds what you keep, nor what the VM reaches."
            >
              <.logs
                log={@log}
                form={@log_form}
                settings={@log_settings}
                confirm={@confirm}
                show_problems={@show_problems}
                open={@log_open}
              />
            </.section>
          </div>
        </div>
      </div>
    </Layouts.app>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :note, :string, default: nil
  slot :inner_block, required: true

  defp section(assigns) do
    ~H"""
    <section id={@id} class="scroll-mt-6">
      <div class="mb-3">
        <h2 class="text-[13px] font-semibold">{@title}</h2>
        <p :if={@note} class="mt-0.5 text-[12px] leading-relaxed text-muted">{@note}</p>
      </div>
      {render_slot(@inner_block)}
    </section>
    """
  end

  attr :kind, :map, required: true
  attr :rule, :map, required: true
  attr :usage, :any, required: true
  attr :editing, :string, default: nil
  attr :rule_form, :any, default: nil
  attr :confirm, :any, default: nil
  attr :clearable, :boolean, default: false

  defp kind_row(assigns) do
    assigns =
      assigns
      |> assign(:changed?, assigns.rule != assigns.kind.default)
      |> assign(:open?, assigns.editing == assigns.kind.key)

    ~H"""
    <li id={"kind-#{@kind.key}"}>
      <div class={[
        "flex items-center gap-4 px-4 py-3 transition-colors",
        if(@open?, do: "bg-hover/40", else: "hover:bg-hover/30")
      ]}>
        <div class="min-w-0 flex-1">
          <p class="flex items-center gap-2 text-[13px] font-medium" title={@kind.about}>
            {@kind.label}
            <span
              :if={@changed?}
              id={"kind-#{@kind.key}-changed"}
              class="rounded-full border border-accent/30 bg-accent-soft/40 px-1.5 text-[10px] font-medium text-accent-strong"
            >
              Changed
            </span>
          </p>
          <p id={"kind-#{@kind.key}-rule"} class="mt-0.5 text-[12px] text-muted">
            {Retention.describe(@rule, off(@kind))}
          </p>
        </div>
        <div :if={@usage != nil} class="shrink-0 text-right text-[12px] tabular-nums">
          <p class="text-ink">{measured(@usage, @kind.key, :items)}</p>
          <p class="text-[11px] text-faint">{measured(@usage, @kind.key, :bytes)}</p>
        </div>
        <.button
          :if={not @open?}
          variant="ghost"
          id={"edit-#{@kind.key}"}
          phx-click="edit_rule"
          phx-value-key={@kind.key}
          aria-label={"Change the rule for #{@kind.label}"}
          class="shrink-0 px-2"
        >
          <.icon name="hero-adjustments-horizontal" class="size-4" />
        </.button>
        <.button
          :if={@open?}
          variant="ghost"
          phx-click="cancel_rule"
          aria-label="Close"
          class="shrink-0 px-2"
        >
          <.icon name="hero-x-mark" class="size-4" />
        </.button>
      </div>

      <div :if={@open? and @rule_form} class="border-t border-line-soft bg-deep/30 px-4 py-4">
        <p class="mb-3 text-[12px] text-muted">{@kind.about}</p>
        <.form for={@rule_form} id={"rule-form-#{@kind.key}"} phx-submit="save_rule">
          <input type="hidden" name="key" value={@kind.key} />
          <div class="grid gap-3 sm:grid-cols-2">
            <.limit
              :for={field <- @kind.fields}
              field={field}
              form={@rule_form}
              default={@kind.default}
            />
          </div>
          <div class="mt-4 flex flex-wrap items-center gap-2">
            <.button variant="primary" type="submit" id={"save-#{@kind.key}"}>Save</.button>
            <.button type="button" phx-click="cancel_rule">Cancel</.button>
            <.button
              :if={@changed?}
              type="button"
              variant="ghost"
              id={"reset-#{@kind.key}"}
              phx-click="reset_rule"
              phx-value-key={@kind.key}
            >
              Back to the default
            </.button>
            <span class="flex-1"></span>
            <span :if={@usage != nil} class="text-[11px] text-faint">
              {measured(@usage, @kind.key, :oldest)}
            </span>
            <.button
              :if={@clearable and @confirm != {:clear, @kind.key}}
              type="button"
              variant="ghost"
              id={"clear-#{@kind.key}"}
              phx-click="clear"
              phx-value-key={@kind.key}
              class="text-bad hover:bg-bad-soft/40 hover:text-bad"
            >
              <.icon name="hero-trash" class="size-3.5" /> Remove all now
            </.button>
          </div>
        </.form>

        <div
          :if={@confirm == {:clear, @kind.key}}
          id={"confirm-clear-#{@kind.key}"}
          class="mt-3 flex flex-wrap items-center gap-2 rounded-lg border border-bad/30 bg-bad-soft/30 px-3 py-2 text-[12px]"
        >
          <span class="flex-1">
            Remove every one of {String.downcase(@kind.label)}? This can't be undone.
          </span>
          <.button variant="danger" id={"confirm-clear-#{@kind.key}-yes"} phx-click="confirm">
            Remove them
          </.button>
          <.button variant="ghost" phx-click="cancel_confirm">Keep them</.button>
        </div>
      </div>
    </li>
    """
  end

  attr :field, :atom, required: true
  attr :form, :any, required: true
  attr :default, :map, required: true

  defp limit(%{field: :monthly} = assigns) do
    ~H"""
    <div class="sm:col-span-2">
      <.input
        field={@form[:monthly]}
        type="checkbox"
        label="Past the daily ones, keep one a month (else none)"
      />
    </div>
    """
  end

  defp limit(assigns) do
    assigns = assign(assigns, :about, limit_about(assigns.field))

    ~H"""
    <div>
      <.input
        field={@form[@field]}
        type="number"
        min="1"
        label={@about.label}
        placeholder="off"
      />
      <p class="mt-1 text-[10px] text-faint">
        {@about.hint} Default: {limit_default(@default[@field], @about.unit)}.
      </p>
    </div>
    """
  end

  attr :result, :any, required: true

  defp result(assigns) do
    ~H"""
    <div
      id="storage-result"
      class="border-t border-line-soft bg-deep/30 px-4 py-2.5 text-[12px] text-muted"
    >
      {result_text(@result)}
    </div>
    """
  end

  attr :space, :map, required: true
  attr :confirm, :any, default: nil

  defp vm_space(assigns) do
    ~H"""
    <div id="vm-space">
      <div :if={@space.disks != []} class="divide-y divide-line-soft">
        <div
          :for={disk <- @space.disks}
          id={"vm-disk-#{disk.name}"}
          class="flex items-baseline gap-4 px-4 py-3"
        >
          <span class="flex-1 text-[13px] capitalize">{disk.name}</span>
          <span class="text-[13px] font-medium tabular-nums">{bytes(disk.used)}</span>
          <span class="w-24 text-right text-[11px] text-faint tabular-nums">
            of {bytes(disk.size)}
          </span>
        </div>
      </div>
      <p :if={@space.disks == []} class="px-4 py-3 text-[12px] text-muted">
        The VM has no disks yet.
      </p>

      <div class="flex flex-wrap items-center gap-3 border-t border-line-soft px-4 py-3">
        <.button
          id="reclaim"
          phx-click="reclaim"
          disabled={@space.status != :stopped or @space.busy != nil or @space.disks == []}
        >
          <.icon name="hero-arrow-uturn-down" class="size-3.5" /> Reclaim disk space
        </.button>
        <span class="min-w-0 flex-1 text-[11px] text-muted">
          <%= cond do %>
            <% @space.busy -> %>
              {@space.busy}
            <% @space.status != :stopped -> %>
              Stop the VM first: this checks each disk and gives back what the VM deleted.
            <% true -> %>
              Checks each disk and gives back the room the VM's deleted files still hold.
          <% end %>
        </span>
        <span :if={@space.reclaimed} id="vm-reclaimed" class="text-[11px] text-faint">
          Last time: {reclaimed_text(@space.reclaimed)}
        </span>
      </div>

      <div :if={@space.snapshots != []} class="border-t border-line-soft">
        <p class="px-4 pt-3 text-[11px] font-medium text-muted">Copies of Home</p>
        <ul class="divide-y divide-line-soft">
          <li
            :for={snapshot <- @space.snapshots}
            id={"snapshot-#{snapshot.id}"}
            class="flex items-center gap-3 px-4 py-2 text-[12px]"
          >
            <span class="flex-1 truncate font-mono text-[11px]">{snapshot.tag || snapshot.id}</span>
            <span class="text-[11px] text-faint">{date(snapshot.taken_at)}</span>
            <span class="w-20 text-right text-[11px] tabular-nums text-muted">
              {bytes(snapshot.used)}
            </span>
            <%= if @confirm == {:snapshot, snapshot.id} do %>
              <.button variant="danger" id={"confirm-snapshot-#{snapshot.id}"} phx-click="confirm">
                Delete it
              </.button>
              <.button variant="ghost" phx-click="cancel_confirm">Keep</.button>
            <% else %>
              <.button
                variant="ghost"
                id={"delete-snapshot-#{snapshot.id}"}
                phx-click="delete_snapshot"
                phx-value-id={snapshot.id}
                aria-label="Delete this copy"
                class="px-2 hover:text-bad"
              >
                <.icon name="hero-trash" class="size-3.5" />
              </.button>
            <% end %>
          </li>
        </ul>
      </div>
    </div>
    """
  end

  attr :log, :any, required: true
  attr :form, :any, required: true
  attr :settings, :map, required: true
  attr :confirm, :any, default: nil
  attr :show_problems, :boolean, required: true
  attr :open, :any, default: nil

  defp logs(assigns) do
    assigns =
      assigns
      |> assign(:level, level(assigns.form[:level].value))
      |> assign(:changed?, assigns.settings != LogFile.defaults())

    ~H"""
    <div id="storage-logs-panel" class="rounded-xl border border-line bg-panel">
      <div class="flex flex-wrap items-center gap-4 px-4 py-3">
        <div class="min-w-0 flex-1">
          <p id="log-path" class="select-all truncate font-mono text-[12px]">
            {if is_map(@log), do: @log.path, else: LogFile.path()}
          </p>
          <p id="log-usage" class="mt-0.5 text-[11px] text-faint">{log_usage(@log)}</p>
        </div>
        <.button
          :if={@confirm != :log}
          variant="ghost"
          id="log-clear"
          phx-click="clear_log"
          class="text-muted hover:text-bad"
        >
          <.icon name="hero-trash" class="size-3.5" /> Clear
        </.button>
      </div>

      <div
        :if={@confirm == :log}
        id="confirm-log-clear"
        class="mx-4 mb-3 flex flex-wrap items-center gap-2 rounded-lg border border-bad/30 bg-bad-soft/30 px-3 py-2 text-[12px]"
      >
        <span class="flex-1">Remove the whole log, archives and all? This can't be undone.</span>
        <.button variant="danger" id="confirm-log-clear-yes" phx-click="confirm">Clear it</.button>
        <.button variant="ghost" phx-click="cancel_confirm">Keep it</.button>
      </div>

      <.form
        for={@form}
        id="log-form"
        phx-change="change_log"
        phx-submit="save_log"
        class="border-t border-line-soft px-4 py-4"
      >
        <div class="grid gap-3 sm:grid-cols-[1.5fr_1fr_1fr]">
          <.input
            field={@form[:level]}
            type="select"
            label="Records"
            options={for {value, label, _about} <- levels(), do: {label, value}}
          />
          <.input
            field={@form[:days]}
            type="number"
            min="1"
            label="Keep for (days)"
            placeholder="no limit"
          />
          <.input field={@form[:mb]} type="number" min="5" label="At most (MB)" />
        </div>
        <p id="log-level-about" class="mt-2 text-[11px] text-faint">
          {@level} Older archives go first; the file being written starts anew each day it is kept for.
        </p>
        <div class="mt-4 flex flex-wrap items-center gap-2">
          <.button variant="primary" type="submit" id="log-save">Save</.button>
          <.button
            :if={@changed?}
            type="button"
            variant="ghost"
            id="log-reset"
            phx-click="reset_log"
          >
            Back to the defaults
          </.button>
        </div>
      </.form>

      <div class="border-t border-line-soft">
        <div class="flex items-center gap-2 px-4 py-2.5">
          <button
            type="button"
            id="log-problems-toggle"
            phx-click="toggle_problems"
            class="flex flex-1 cursor-pointer items-center gap-2 text-left text-[12px] text-muted transition-colors hover:text-ink"
          >
            <.icon
              name="hero-chevron-right-mini"
              class={["size-4 transition-transform", @show_problems && "rotate-90"]}
            /> Latest problems
            <span
              :if={is_map(@log) and @log.problems != []}
              class="rounded-full bg-warn-soft/50 px-1.5 text-[10px] font-medium text-warn-strong tabular-nums"
            >
              {length(@log.problems)}
            </span>
          </button>
          <.button
            :if={@show_problems}
            variant="ghost"
            id="log-refresh"
            phx-click="refresh_log"
            aria-label="Read the log again"
            class="px-2"
          >
            <.icon name="hero-arrow-path" class="size-3.5" />
          </.button>
        </div>
        <div :if={@show_problems} id="log-problems" class="px-4 pb-3">
          <%= cond do %>
            <% not is_map(@log) -> %>
              <p class="text-[12px] text-muted">Reading the log…</p>
            <% @log.problems == [] -> %>
              <p id="log-no-problems" class="text-[12px] text-muted">
                No warnings or errors in the file being written.
              </p>
            <% true -> %>
              <ul class="divide-y divide-line-soft rounded-lg border border-line-soft bg-deep/30">
                <li
                  :for={{entry, index} <- Enum.with_index(@log.problems)}
                  id={"log-problem-#{index}"}
                >
                  <button
                    type="button"
                    phx-click="log_entry"
                    phx-value-index={index}
                    class="flex w-full cursor-pointer items-baseline gap-3 px-3 py-2 text-left transition-colors hover:bg-hover/40"
                  >
                    <span class="shrink-0 font-mono text-[11px] text-faint tabular-nums">
                      {Calendar.strftime(entry.at, "%b %-d %H:%M:%S")}
                    </span>
                    <span class={[
                      "shrink-0 text-[10px] font-semibold uppercase tracking-wide",
                      if(entry.level == "warning", do: "text-warn-strong", else: "text-bad")
                    ]}>
                      {entry.level}
                    </span>
                    <span class="min-w-0 flex-1 truncate text-[12px]">{entry.message}</span>
                    <span :if={entry.metadata["system"]} class="shrink-0 text-[11px] text-faint">
                      {entry.metadata["system"]}
                    </span>
                  </button>
                  <pre
                    :if={@open == index}
                    class="overflow-x-auto border-t border-line-soft px-3 py-2 font-mono text-[11px] leading-relaxed whitespace-pre-wrap text-muted"
                  >{Enum.join([entry.message | entry.more], "\n")}</pre>
                </li>
              </ul>
              <p class="mt-2 text-[10px] text-faint">Times in UTC, as in the log.</p>
          <% end %>
        </div>
      </div>
    </div>
    """
  end

  defp levels, do: @levels

  defp level(value) do
    case List.keyfind(@levels, value, 0) do
      {_value, _label, about} -> about
      nil -> ""
    end
  end

  defp log_usage(nil), do: "Measuring…"
  defp log_usage(:unreadable), do: "Couldn't read it."

  defp log_usage(%{usage: usage}) do
    files = if usage.files == 1, do: "1 file", else: "#{usage.files} files"
    since = if usage.since, do: " · since #{date(usage.since)}", else: ""
    "#{bytes(usage.bytes)} in #{files}#{since}"
  end

  defp off(kind), do: Map.get(kind, :off, "kept until you remove it")

  defp limit_about(:days), do: %{label: "Keep for (days)", hint: "Older ones go.", unit: :days}
  defp limit_about(:gb), do: %{label: "At most (GB)", hint: "The oldest go first.", unit: :gb}
  defp limit_about(:count), do: %{label: "Keep the newest", hint: "Older ones go.", unit: :count}

  defp limit_about(:every_days),
    do: %{label: "Every version for (days)", hint: "Then thinned.", unit: :days}

  defp limit_about(:daily_days),
    do: %{label: "One a day until (days)", hint: "Then one a month, or none.", unit: :days}

  defp limit_about(:most),
    do: %{label: "At most, per item", hint: "The oldest go first.", unit: :count}

  defp limit_default(nil, _unit), do: "off"
  defp limit_default(value, :days), do: "#{value} days"
  defp limit_default(value, :gb), do: "#{value} GB"
  defp limit_default(value, :count), do: "#{value}"

  defp form_value(nil), do: ""
  defp form_value(value) when is_boolean(value), do: to_string(value)
  defp form_value(value), do: Integer.to_string(value)

  defp measured(nil, _key, field) when field in [:items, :bytes, :oldest], do: "…"
  defp measured({:error, _reason}, _key, _field), do: "?"

  defp measured(usage, key, :items),
    do: usage.kinds |> Map.fetch!(key) |> Map.fetch!(:items) |> count()

  defp measured(usage, key, :bytes),
    do: usage.kinds |> Map.fetch!(key) |> Map.fetch!(:bytes) |> bytes()

  defp measured(usage, key, :oldest) do
    case Map.fetch!(usage.kinds, key).oldest do
      nil -> ""
      at -> "Oldest from " <> date(at)
    end
  end

  defp file_bytes(usage, name) when is_map(usage), do: bytes(usage.files[name].bytes)
  defp file_bytes(_usage, _name), do: "…"

  defp file_free(usage, name) when is_map(usage) do
    file = usage.files[name]
    "#{bytes(file.free)} free inside · write-ahead log #{bytes(file.wal)}"
  end

  defp file_free(_usage, _name), do: ""

  defp total(usage) do
    files = usage.files |> Map.values() |> Enum.map(& &1.bytes) |> Enum.sum()
    files + usage.kinds["backups"].bytes + usage.kinds["legacy"].bytes
  end

  defp result_text({"compact", sizes}) do
    Enum.map_join(sizes, " · ", fn {name, {before, now}} ->
      "#{name}.db #{bytes(before)} → #{bytes(now)}"
    end)
  end

  defp result_text({"backup", {:ok, backup}}),
    do: "Backed up as #{backup.name} (#{bytes(backup.bytes)})."

  defp result_text({"backup", {:error, message}}), do: "The backup failed: #{message}"

  defp result_text({"check", checks}) do
    Enum.map_join(checks, " · ", fn
      {name, :ok} -> "#{name}.db is sound"
      {name, {:error, problems}} -> "#{name}.db: #{Enum.join(Enum.take(problems, 3), "; ")}"
    end)
  end

  defp result_text({"sweep", removed}) do
    case Enum.filter(removed, fn {_key, count} -> count > 0 end) do
      [] ->
        "Nothing was past its rule."

      gone ->
        Enum.map_join(gone, " · ", fn {key, count} ->
          "#{Retention.kind(key).label}: #{count} removed"
        end)
    end
  end

  defp reclaimed_text(results) do
    freed = results |> Enum.map(fn {_disk, r} -> max(r.before - r.after, 0) end) |> Enum.sum()
    "#{bytes(freed)} given back"
  end

  defp count(0), do: "None"
  defp count(1), do: "1 item"
  defp count(n), do: "#{n} items"

  defp bytes(nil), do: "—"
  defp bytes(n) when n < 1024, do: "#{n} B"
  defp bytes(n) when n < 1024 * 1024, do: "#{Float.round(n / 1024, 1)} KB"
  defp bytes(n) when n < 1024 * 1024 * 1024, do: "#{Float.round(n / (1024 * 1024), 1)} MB"
  defp bytes(n), do: "#{Float.round(n / (1024 * 1024 * 1024), 2)} GB"

  defp date(%DateTime{} = at), do: Calendar.strftime(at, "%b %-d, %Y")
end
