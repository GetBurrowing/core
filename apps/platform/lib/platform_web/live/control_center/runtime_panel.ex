defmodule PlatformWeb.ControlCenter.RuntimePanel do
  @moduledoc """
  Function components for runtime management UI — federation connection
  panel, stat cards, and credential rows.
  """
  use Phoenix.Component

  alias Platform.Agents.{Agent, NativeAgents}
  alias Platform.Access.{Caps, Registry, RuntimeProfiles, Scope, Tools}
  alias Platform.Federation.ToolSurface
  alias Platform.Federation

  import PlatformWeb.ControlCenter.Helpers

  # ── Stat card ──────────────────────────────────────────────────────

  attr(:label, :string, required: true)
  attr(:value, :any, required: true)
  attr(:detail, :string, default: nil)

  def stat_card(assigns) do
    ~H"""
    <div class="rounded-2xl border border-edge bg-base-200/40 px-4 py-3">
      <p class="text-xs font-semibold uppercase tracking-widest text-base-content">{@label}</p>
      <p class="mt-2 text-2xl font-semibold text-base-content">{@value}</p>
      <p :if={@detail} class="mt-1 text-xs text-subtle">{@detail}</p>
    </div>
    """
  end

  # ── Credential row ─────────────────────────────────────────────────

  attr(:credential, :map, required: true)

  def credential_row(assigns) do
    ~H"""
    <div class="rounded-2xl border border-edge px-3 py-3 text-sm">
      <div class="flex flex-wrap items-center justify-between gap-2">
        <div class="min-w-0">
          <p class="truncate font-semibold text-base-content">
            {@credential.name || @credential.slug}
          </p>
          <p class="truncate font-mono text-[11px] text-subtle">{@credential.slug}</p>
        </div>
        <span class="rounded-full bg-base-200 px-2 py-1 text-[11px] uppercase tracking-widest text-subtle">
          {@credential.credential_type}
        </span>
      </div>
      <div class="mt-2 flex flex-wrap gap-x-3 gap-y-1 text-xs text-subtle">
        <span :if={@credential.provider}>provider {@credential.provider}</span>
        <span>scope {@credential.scope_type}</span>
        <span :if={@credential.expires_at}>expires {format_datetime(@credential.expires_at)}</span>
        <span :if={@credential.last_used_at}>
          last used {format_datetime(@credential.last_used_at)}
        </span>
      </div>
    </div>
    """
  end

  # ── Agent access status ────────────────────────────────────────────

  # One line, shown to every viewer, saying what a save actually left the
  # agent with (task 01a285ec stage 2). `tool_count` is computed by the caller
  # from `Platform.Access.Tools.effective_tools/1`. Four tools or fewer is shown
  # in the warning style whether the agent inherits or is restricted (task
  # 01a28ebc); an inheriting agent left with none says it is because its owner
  # holds nothing to pass on. `owner_empty?` is the caller's
  # `@owner_permissions == []`, never a fresh membership read.
  attr(:restrictions, :map, default: nil)
  attr(:tool_count, :integer, required: true)
  attr(:owner_empty?, :boolean, default: false)

  defp agent_access_status(assigns) do
    assigns = assign(assigns, :low?, assigns.tool_count <= 4)

    ~H"""
    <p
      class={[
        "mt-2 flex flex-wrap items-center gap-2 text-xs",
        @low? && "text-warning",
        !@low? && "text-subtle"
      ]}
      data-role="agent-access-status"
      data-tool-count={@tool_count}
      data-restricted={to_string(not is_nil(@restrictions))}
    >
      <%= if is_nil(@restrictions) do %>
        <span>Inherits owner's access · {tool_label(@tool_count)}</span>
        <span :if={@tool_count == 0 and @owner_empty?} data-role="agent-access-reason">
          · Owner has no access to inherit
        </span>
      <% else %>
        <span
          class={["badge badge-sm", @low? && "badge-warning", !@low? && "badge-neutral"]}
          data-role="agent-access-restricted"
        >
          Restricted
        </span>
        <span data-role="agent-access-tool-count">{tool_label(@tool_count)}</span>
        <span class="break-all" data-role="agent-access-allowed">
          · Allowed: {allowed_label(@restrictions)}
        </span>
      <% end %>
    </p>
    """
  end

  defp tool_label(1), do: "1 tool"
  defp tool_label(n), do: "#{n} tools"

  defp allowed_label(restrictions) when map_size(restrictions) == 0, do: "nothing"

  defp allowed_label(restrictions),
    do: restrictions |> Map.keys() |> Enum.sort() |> Enum.join(", ")

  # ── Federation connection panel ────────────────────────────────────

  attr(:agent, Agent, required: true)
  attr(:federation_runtime, :any, default: nil)
  attr(:regenerated_token, :string, default: nil)
  attr(:federation_online?, :boolean, default: false)
  attr(:can_manage?, :boolean, default: false)
  attr(:managed?, :boolean, default: false)
  attr(:can_grant?, :boolean, default: false)
  # Not rendered here (the panel lives at the LiveView root, see
  # `grant_panel/1`); passed so the rows re-render when a grant closes it.
  attr(:grant_panel, :map, default: nil)
  # Owner control (task 01a1f42d stage 4): the viewer, and the pending
  # confirm (`%{agent_id, id, name}` or nil) the LiveView holds.
  attr(:current_user_id, :string, default: nil)
  attr(:owner_transfer, :map, default: nil)

  def federation_connection_panel(assigns) do
    runtime = assigns.federation_runtime || Federation.get_runtime(assigns.agent.runtime_id)
    profile = runtime && RuntimeProfiles.get(runtime)
    modules = if runtime, do: RuntimeProfiles.tool_profile(runtime, profile), else: []
    listing = if runtime, do: RuntimeProfiles.tool_listing(runtime, profile), else: :full
    restrictions = if runtime, do: RuntimeProfiles.restrictions(runtime, profile), else: nil
    # The same owner cap Scope.for_runtime/2 enforces (task 01a285ec), so the
    # grid never offers what the runtime could not use, nor hides what it can.
    owner_scope = if runtime, do: Scope.runtime_owner_scope(runtime), else: nil

    owner_permissions =
      if owner_scope,
        do:
          Enum.filter(
            Registry.permission_names(),
            &Platform.Access.holds_anywhere?(owner_scope, &1)
          ),
        else: []

    module_choices = modules ++ (ToolSurface.all_bundles() -- modules)

    # What the runtime can actually call after any restriction (task 01a285ec
    # stage 2): the enforcer's own list, counted once here and never recomputed.
    tool_count = if runtime, do: length(Tools.effective_tools(runtime)), else: 0

    # The owner cap, read from the same runtime Scope ToolAuthorization uses
    # (task 01a1a2e4-9265 stage 2). Never recomputed here.
    caps = if runtime, do: Caps.for_runtime(runtime), else: %{}
    owner = if runtime, do: Caps.owner(runtime), else: %{user: nil, org_id: nil}

    assigns =
      assigns
      |> assign(:fed_runtime, runtime)
      |> assign(:tool_modules, modules)
      |> assign(:tool_listing, listing)
      |> assign(:module_choices, module_choices)
      |> assign(:restrictions, restrictions)
      |> assign(:owner_permissions, owner_permissions)
      |> assign(:tool_count, tool_count)
      |> assign(:caps, caps)
      |> assign(:owner_name, owner_name(owner))
      |> assign_owner_control()

    ~H"""
    <div :if={@fed_runtime} class="mt-4 space-y-3">
      <div class="rounded-2xl border border-edge bg-base-200/40 p-4 text-sm">
        <div class="flex items-center justify-between gap-3">
          <span>Connection</span>
          <span class={[
            "inline-flex items-center gap-1.5 rounded-full px-2.5 py-1 text-[11px] font-semibold uppercase tracking-widest",
            @federation_online? && "bg-success/15 text-success",
            !@federation_online? && "bg-base-content/10 text-subtle"
          ]}>
            <span class={[
              "inline-block h-2 w-2 rounded-full",
              @federation_online? && "bg-success",
              !@federation_online? && "bg-base-content/25"
            ]} />
            {if @federation_online?, do: "Connected", else: "Disconnected"}
          </span>
        </div>
        <div class="mt-2 flex items-center justify-between gap-3">
          <span>Runtime ID</span>
          <code class="font-mono text-xs">{@fed_runtime.runtime_id}</code>
        </div>
        <div class="mt-2 flex items-center justify-between gap-3">
          <span>Status</span>
          <span class={
            if @fed_runtime.status == "suspended",
              do: "rounded-full bg-warning/15 px-3 py-1 text-xs font-semibold text-warning",
              else: runtime_badge_class(String.to_existing_atom(@fed_runtime.status))
          }>
            {humanize_value(@fed_runtime.status)}
          </span>
        </div>
        <div class="mt-2 flex items-center justify-between gap-3">
          <span>Trust level</span>
          <span class="rounded-full bg-base-200 px-2 py-0.5 text-xs">
            {humanize_value(@fed_runtime.trust_level)}
          </span>
        </div>
        <div class="mt-2 flex items-center justify-between gap-3">
          <span>Transport</span>
          <span class="text-xs">{@fed_runtime.transport}</span>
        </div>
        <div :if={@fed_runtime.last_connected_at} class="mt-2 flex items-center justify-between gap-3">
          <span>Last connected</span>
          <span class="text-xs">{format_datetime(@fed_runtime.last_connected_at)}</span>
        </div>
      </div>

      <.owner_card
        :if={@managed?}
        agent={@agent}
        owner_name={@owner_name}
        current_owner_id={@fed_runtime.owner_user_id}
        can_transfer?={@can_transfer_owner?}
        eligible_owners={@eligible_owners}
        pending={@owner_transfer_pending}
      />

      <%!-- First-run note (task 01a10322 stage 4): the Pending slot, info fill
           with info-content, above the bundles it explains. Copy verbatim
           from canvas 01a10325-8f2d-7001-b858-b92639451ceb. --%>
      <div
        :if={first_agent_grant?(@fed_runtime)}
        id="first-agent-note"
        class="flex items-start gap-2 rounded-box bg-info px-4 py-3 text-sm text-info-content"
      >
        <span class="hero-information-circle mt-0.5 size-4 shrink-0" aria-hidden="true" />
        <span>
          {@agent.name} is the first agent on this install, so its tool profile starts with the configured modules. Access stays capped at its owner.
        </span>
      </div>

      <div
        class="rounded-2xl border border-edge bg-base-200/40 p-4 text-sm"
        data-role="agent-tool-profile"
      >
        <h3 class="font-semibold">Tool profile</h3>
        <p class="mt-1 text-xs text-subtle">
          Loads only these modules. Never grants access.
        </p>
        <form :if={@can_manage?} phx-submit="save_tool_profile" class="mt-3 space-y-3">
          <div class="grid grid-cols-1 gap-2 sm:grid-cols-2">
            <div :for={module <- @module_choices} class="min-w-0 space-y-1">
              <label
                class="flex items-center gap-2 text-xs"
                data-role={if module in ToolSurface.all_bundles(), do: nil, else: "orphan-bundle"}
              >
                <input
                  :if={module not in ToolSurface.all_bundles()}
                  type="hidden"
                  name="modules[]"
                  value={module}
                />
                <input
                  type="checkbox"
                  name="modules[]"
                  value={module}
                  checked={module in @tool_modules}
                  disabled={module not in ToolSurface.all_bundles()}
                  class="checkbox checkbox-xs"
                />
                <span class="break-all font-mono">{module}</span>
                <span :if={module not in ToolSurface.all_bundles()}>(module not installed)</span>
              </label>
              <.bundle_status
                :if={module in @tool_modules}
                module={module}
                capped={Map.get(@caps, module, [])}
                owner_name={@owner_name}
                can_grant?={@can_grant?}
              />
            </div>
          </div>
          <fieldset class="space-y-1" data-role="tool-listing">
            <legend class="text-xs font-semibold">Tool listing</legend>
            <div class="flex flex-wrap gap-x-4 gap-y-1">
              <label class="flex items-center gap-2 text-xs">
                <input
                  type="radio"
                  name="tool_listing"
                  value="full"
                  checked={@tool_listing == :full}
                  class="radio radio-xs"
                /> Full
              </label>
              <label class="flex items-center gap-2 text-xs">
                <input
                  type="radio"
                  name="tool_listing"
                  value="compact"
                  checked={@tool_listing == :compact}
                  class="radio radio-xs"
                /> Compact (code mode)
              </label>
            </div>
            <p class="text-xs text-subtle">
              Compact lists only the code-mode tools; every other tool stays callable through them.
            </p>
          </fieldset>
          <button type="submit" class="btn btn-primary btn-sm">Save tool profile</button>
        </form>
        <div :if={!@can_manage?} class="mt-2 grid grid-cols-1 gap-2 sm:grid-cols-2">
          <div :for={module <- @tool_modules} class="min-w-0 space-y-1">
            <code class="rounded bg-base-100 px-2 py-1 text-xs">{module}</code>
            <.bundle_status
              module={module}
              capped={Map.get(@caps, module, [])}
              owner_name={@owner_name}
              can_grant?={@can_grant?}
            />
          </div>
        </div>
      </div>

      <div class="rounded-2xl border border-edge bg-base-200/40 p-4 text-sm">
        <h3 class="font-semibold">Restrict this agent</h3>
        <.agent_access_status
          restrictions={@restrictions}
          tool_count={@tool_count}
          owner_empty?={@owner_permissions == []}
        />
        <form :if={@can_manage?} phx-submit="save_agent_restrictions" class="mt-3 space-y-3">
          <input type="hidden" name="inherit" value="false" />
          <input
            id="agent-inherit-access"
            type="checkbox"
            name="inherit"
            value="true"
            checked={is_nil(@restrictions)}
            class="checkbox checkbox-xs peer"
            data-role="agent-restrict-toggle"
          />
          <label for="agent-inherit-access" class="ml-2 text-xs">Inherit owner's access</label>
          <div class="grid grid-cols-1 gap-2 peer-checked:hidden sm:grid-cols-2">
            <p
              :if={@owner_permissions == []}
              class="text-xs text-subtle"
              data-role="agent-restrict-empty"
            >
              There are no permissions to choose from: this agent's owner holds none it could pass on.
            </p>
            <label :for={permission <- @owner_permissions} class="flex items-center gap-2 text-xs">
              <input
                type="checkbox"
                name="permissions[]"
                value={permission}
                checked={is_nil(@restrictions) or Map.has_key?(@restrictions, permission)}
                data-role="agent-restrict-permission"
                class="checkbox checkbox-xs"
              />
              <span class="break-all font-mono">{permission}</span>
            </label>
          </div>
          <button type="submit" class="btn btn-primary btn-sm">Save restriction</button>
        </form>
      </div>

      <%!-- Regenerated token display --%>
      <div
        :if={@regenerated_token && !@managed?}
        class="rounded-2xl border border-warning/40 bg-warning/10 p-4 space-y-2"
      >
        <p class="text-sm font-semibold text-warning-content">
          <span class="hero-exclamation-triangle mr-1 inline-block h-4 w-4 align-text-bottom" />
          New token generated. Save it now.
        </p>
        <div class="flex items-center gap-2">
          <code class="flex-1 break-all rounded-lg bg-warning/10 px-3 py-2 font-mono text-xs">
            {@regenerated_token}
          </code>
          <button
            type="button"
            id="copy-regen-token"
            phx-hook="CopyToClipboard"
            data-clipboard-text={@regenerated_token}
            class="btn btn-ghost btn-sm"
          >
            Copy
          </button>
        </div>
        <button type="button" phx-click="dismiss_regenerated_token" class="btn btn-ghost btn-xs">
          Dismiss
        </button>
      </div>

      <div class="flex flex-wrap gap-2">
        <button
          :if={@can_manage? and @fed_runtime.status == "active"}
          type="button"
          phx-click="suspend_federated_runtime"
          data-confirm="Suspend this runtime? This blocks runtime authentication until you unsuspend it."
          class="btn btn-ghost btn-sm"
        >
          Suspend
        </button>
        <button
          :if={@can_manage? and @fed_runtime.status == "suspended"}
          type="button"
          phx-click="unsuspend_federated_runtime"
          class="btn btn-primary btn-sm"
        >
          Unsuspend
        </button>
        <button
          :if={@can_manage? and @fed_runtime.status != "revoked"}
          type="button"
          phx-click="revoke_federated_runtime"
          class="btn btn-ghost btn-sm text-error"
        >
          Revoke
        </button>
        <button
          :if={@can_manage? and @fed_runtime.status != "revoked" and !@managed?}
          type="button"
          phx-click="regenerate_federated_token"
          class="btn btn-ghost btn-sm"
        >
          Regenerate Token
        </button>
      </div>
    </div>

    <div
      :if={is_nil(@fed_runtime)}
      class="mt-4 rounded-2xl border border-dashed border-edge px-4 py-5 text-sm text-subtle"
    >
      Runtime record not found.
    </div>
    """
  end

  # ── Bundle status line (task 01a1a2e4-9265 stage 2) ──────────────────
  #
  # Under a bundle that is ON: one warning line per permission the owner cap
  # removes (canvas 01a1a2e4-ef8e), or the info hint when nothing is capped.
  # The toggle itself is never changed. The owner name and the label never
  # truncate; only the mono key does.

  attr(:module, :string, required: true)
  attr(:capped, :list, required: true)
  attr(:owner_name, :string, default: nil)
  attr(:can_grant?, :boolean, default: false)

  defp bundle_status(assigns) do
    ~H"""
    <div :if={@capped != []} class="space-y-1">
      <div
        :for={cap <- @capped}
        data-role="bundle-capped-line"
        data-bundle={@module}
        data-permission={cap.permission}
        class="flex min-w-0 items-start gap-1.5 text-[13px] leading-5 text-base-content"
      >
        <span
          class="hero-exclamation-triangle mt-0.5 size-4 shrink-0 text-warning"
          aria-hidden="true"
        />
        <span class="flex min-w-0 flex-1 flex-wrap items-baseline gap-x-1.5">
          <span :if={@owner_name}>
            On, but capped: {@owner_name} doesn't have "{cap.label}"
          </span>
          <span :if={!@owner_name}>On, but capped by this agent's default member access</span>
          <span
            data-role="capped-permission-key"
            class="min-w-0 max-w-full truncate font-mono text-xs text-subtle"
          >
            {cap.permission}
          </span>
        </span>
      </div>
      <div :if={@owner_name && @can_grant?} class="pl-[22px]">
        <button
          :for={cap <- @capped}
          type="button"
          data-role="bundle-grant-button"
          data-bundle={@module}
          phx-click="open_grant_panel"
          phx-value-bundle={@module}
          phx-value-permission={cap.permission}
          class="btn btn-primary btn-sm"
        >
          Grant…
        </button>
      </div>
      <p
        :if={@owner_name && !@can_grant?}
        data-role="bundle-ask-admin"
        data-bundle={@module}
        class="pl-[22px] text-xs text-subtle"
      >
        Ask an org admin to grant this
      </p>
    </div>
    <p
      :if={@capped == []}
      data-role="bundle-inherited-hint"
      data-bundle={@module}
      class="flex items-center gap-1.5 text-xs text-info"
    >
      <span class="hero-information-circle size-4 shrink-0" aria-hidden="true" /> Inherited from owner
    </p>
    """
  end

  # ── Grant panel (task 01a1a2e4-9265 stage 3) ───────────────────────────
  #
  # A right side panel at lg and up, a bottom sheet below lg only. Rendered
  # at the ControlCenterLive root, outside the tool-profile form (no nested
  # forms) and outside the detail pane, whose containing block would
  # otherwise clip a `fixed` panel. Every event is
  # authorized server-side (ControlCenterLive :access_admin, then RoleAdmin).

  attr(:panel, :map, required: true)
  attr(:sheet_refusal, :string, default: nil)

  def grant_panel(assigns) do
    ~H"""
    <div
      id="grant-panel"
      data-role="grant-panel"
      class="fixed inset-0 z-[60] bg-black/40 lg:pointer-events-none lg:bg-transparent"
    >
      <button
        type="button"
        class="absolute inset-0 h-full w-full cursor-default lg:hidden"
        phx-click="close_grant_panel"
        aria-label="Close"
      />
      <div
        role="dialog"
        aria-labelledby="grant-panel-title"
        class={[
          "absolute inset-x-0 bottom-0 w-full max-h-[75vh] overflow-y-auto rounded-t-2xl bg-base-200 p-5 pb-[calc(1.25rem+env(safe-area-inset-bottom))]",
          "lg:pointer-events-auto lg:inset-y-0 lg:left-auto lg:right-0 lg:max-h-none lg:max-w-md lg:rounded-none lg:border-l lg:border-edge lg:shadow-xl"
        ]}
      >
        <form
          id="grant-form"
          phx-change="grant_path_change"
          phx-submit="grant_capped_permission"
          class="space-y-4 text-sm"
        >
          <PlatformWeb.ControlCenter.SheetRefusal.alert message={@sheet_refusal} />
          <input type="hidden" name="bundle" value={@panel.bundle} />
          <input type="hidden" name="permission" value={@panel.permission} />
          <h3 id="grant-panel-title" class="font-semibold text-base-content">
            Give {@panel.owner_name} and this agent:
          </h3>
          <p class="text-[13px] text-subtle">
            "{@panel.label}" <span class="font-mono text-xs">{@panel.permission}</span>
          </p>

          <div class="space-y-2">
            <label class="flex items-center gap-2">
              <input
                type="radio"
                name="path"
                value="existing"
                data-role="grant-path-existing"
                checked={@panel.path == "existing"}
                disabled={@panel.roles == []}
                class="radio radio-sm"
              />
              <span>Existing role</span>
            </label>
            <select
              :if={@panel.roles != []}
              name="role_key"
              data-role="grant-existing-role"
              disabled={@panel.path != "existing"}
              class="select select-sm w-full"
            >
              <option
                :for={role <- @panel.roles}
                value={role.key}
                selected={role.key == @panel.role_key}
              >
                {role.name}
              </option>
            </select>
            <p :if={@panel.roles == []} class="pl-6 text-xs text-subtle">
              No existing role has this permission
            </p>
          </div>

          <div class="space-y-2">
            <label class="flex items-center gap-2">
              <input
                type="radio"
                name="path"
                value="new"
                data-role="grant-path-new"
                checked={@panel.path == "new"}
                class="radio radio-sm"
              />
              <span>New role</span>
            </label>
            <div :if={@panel.path == "new"} class="space-y-2 pl-6">
              <input
                type="text"
                name="name"
                value={@panel.new_name}
                placeholder="Role name"
                data-role="grant-new-name"
                class="input input-sm w-full"
              />
              <input type="hidden" name="permissions[]" value="" />
              <label
                :for={opt <- @panel.offered}
                class="flex items-start gap-2"
                data-role="grant-new-permission"
              >
                <input
                  type="checkbox"
                  name="permissions[]"
                  value={opt.permission}
                  checked={opt.permission in @panel.new_permissions}
                  class="checkbox checkbox-sm mt-0.5"
                />
                <span class="min-w-0">
                  <span class="block">{opt.label}</span>
                  <span class="block truncate font-mono text-xs text-subtle">{opt.permission}</span>
                </span>
              </label>
            </div>
          </div>

          <fieldset class="space-y-2">
            <legend class="text-xs font-semibold text-subtle">Applies to:</legend>
            <input type="hidden" name="owner" value="false" />
            <label class="flex items-center gap-2">
              <input
                type="checkbox"
                name="owner"
                value="true"
                checked={@panel.owner?}
                data-role="grant-applies-owner"
                class="checkbox checkbox-sm"
              />
              <span>{@panel.owner_name} (owner)</span>
            </label>
            <input type="hidden" name="agent" value="false" />
            <label class="flex items-center gap-2">
              <input
                type="checkbox"
                name="agent"
                value="true"
                checked={@panel.agent?}
                data-role="grant-applies-agent"
                class="checkbox checkbox-sm"
              />
              <span>{@panel.agent_name} (agent)</span>
            </label>
          </fieldset>

          <p :if={@panel.error} data-role="grant-error" class="text-[13px] text-error" role="alert">
            {@panel.error}
          </p>

          <div class="flex items-center gap-2">
            <button type="submit" data-role="grant-submit" class="btn btn-primary btn-sm">
              Grant
            </button>
            <button type="button" phx-click="close_grant_panel" class="btn btn-ghost btn-sm">
              Cancel
            </button>
          </div>
        </form>
      </div>
    </div>
    """
  end

  # ── Owner (task 01a1f42d stage 4) ─────────────────────────────────

  # Who owns an install-managed agent, and, for the owner or an install admin
  # only, the control that hands it to someone else. The control is two steps:
  # pick a person, then confirm. Both events re-check through
  # `NativeAgents.transfer_owner/4` (see `RuntimeEvents`), so hiding the
  # control is an affordance, not the guard.
  attr(:agent, Agent, required: true)
  attr(:owner_name, :string, default: nil)
  attr(:current_owner_id, :string, default: nil)
  attr(:can_transfer?, :boolean, default: false)
  attr(:eligible_owners, :list, default: [])
  attr(:pending, :map, default: nil)

  defp owner_card(assigns) do
    ~H"""
    <div
      id="agent-owner"
      class="rounded-2xl border border-edge bg-base-200/40 p-4 text-sm"
      data-role="agent-owner"
    >
      <div class="flex items-center justify-between gap-3">
        <span>Owner</span>
        <span data-role="agent-owner-name" class="min-w-0 truncate font-semibold">
          {@owner_name || "Nobody"}
        </span>
      </div>
      <p :if={@can_transfer?} class="mt-1 text-xs text-subtle">
        The owner and admins can manage this agent. Its access is capped at the owner's.
      </p>

      <form
        :if={@can_transfer? and is_nil(@pending)}
        id="owner-transfer-form"
        phx-submit="owner_transfer_review"
        class="mt-3 flex flex-col gap-2 sm:flex-row sm:items-center"
      >
        <label for="owner-transfer-select" class="sr-only">New owner</label>
        <select
          id="owner-transfer-select"
          name="new_owner_id"
          class="select select-sm select-bordered w-full min-w-0 sm:flex-1"
        >
          <option
            :for={user <- @eligible_owners}
            value={user.id}
            selected={user.id == @current_owner_id}
          >
            {user_label(user)}
          </option>
        </select>
        <button type="submit" class="btn btn-sm" data-role="owner-transfer-review">
          Change owner
        </button>
      </form>

      <div
        :if={@can_transfer? and @pending}
        id="owner-transfer-confirm"
        class="mt-3 rounded-box border border-warning/40 bg-warning/10 p-3"
      >
        <p>
          Make <span class="font-semibold">{@pending.name}</span> the owner of {@agent.name}?
        </p>
        <div class="mt-3 flex flex-wrap gap-2">
          <button
            type="button"
            class="btn btn-sm btn-primary"
            phx-click="owner_transfer_confirm"
            phx-value-new_owner_id={@pending.id}
            data-role="owner-transfer-confirm"
          >
            Make owner
          </button>
          <button
            type="button"
            class="btn btn-sm btn-ghost"
            phx-click="owner_transfer_cancel"
            data-role="owner-transfer-cancel"
          >
            Cancel
          </button>
        </div>
      </div>
    </div>
    """
  end

  defp assign_owner_control(%{managed?: true} = assigns) do
    can_transfer? = NativeAgents.can_transfer_owner?(assigns.current_user_id, assigns.agent)

    pending =
      case assigns.owner_transfer do
        %{agent_id: agent_id} = pending when agent_id == assigns.agent.id -> pending
        _ -> nil
      end

    assigns
    |> assign(:can_transfer_owner?, can_transfer?)
    |> assign(:eligible_owners, if(can_transfer?, do: NativeAgents.eligible_owners(), else: []))
    |> assign(:owner_transfer_pending, pending)
  end

  defp assign_owner_control(assigns) do
    assigns
    |> assign(:can_transfer_owner?, false)
    |> assign(:eligible_owners, [])
    |> assign(:owner_transfer_pending, nil)
  end

  @doc "How a user is named in the owner control: name, or email when unnamed."
  def user_label(%{name: name}) when is_binary(name) and name != "", do: name
  def user_label(%{email: email}) when is_binary(email), do: email
  def user_label(_user), do: "Unnamed user"

  defp owner_name(%{user: %{name: name}}) when is_binary(name) and name != "", do: name
  defp owner_name(%{user: %{email: email}}) when is_binary(email), do: email
  defp owner_name(_owner), do: nil

  defp first_agent_grant?(%{metadata: %{"first_agent_grant" => true}}), do: true
  defp first_agent_grant?(_runtime), do: false
end
