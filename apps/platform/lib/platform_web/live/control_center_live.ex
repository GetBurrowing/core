defmodule PlatformWeb.ControlCenterLive do
  use PlatformWeb, :live_view

  alias Ecto.Adapters.SQL.Sandbox

  alias Platform.Agents.{
    Agent,
    AgentServer,
    Burrow,
    Character,
    Config,
    StartState,
    MemoryContext
  }

  alias Platform.AgentHost
  alias Platform.ExternalAgents
  alias Platform.Agents.NativeAgents
  alias Platform.Agents.NativeLogin
  alias Platform.Federation
  alias Platform.Federation.RuntimePresence
  alias Platform.Hosting.{AgentUsage, CloudLink, CreditPurchases, GatewayRoute}
  alias Platform.Repo

  alias PlatformWeb.ControlCenter.AgentAvatarUpload
  alias PlatformWeb.ControlCenter.CharacterBuilder
  alias PlatformWeb.ControlCenter.CharacterWays
  alias PlatformWeb.ControlCenter.MeteredPicker
  alias PlatformWeb.ControlCenter.AgentCard
  alias PlatformWeb.ControlCenter.AgentCrudEvents
  alias PlatformWeb.ControlCenter.AgentData
  alias PlatformWeb.ControlCenter.AgentDetail
  alias PlatformWeb.ControlCenter.GrantEvents
  alias PlatformWeb.ControlCenter.MemoryEvents
  alias PlatformWeb.ControlCenter.NativeAgentEvents
  alias PlatformWeb.ControlCenter.NativeLogin, as: NativeLoginPanel
  alias PlatformWeb.ControlCenter.NativeFiles
  alias PlatformWeb.AgentConfig.{Session, SessionStrip}
  alias PlatformWeb.ControlCenter.NativeStatus
  alias PlatformWeb.ControlCenter.Onboarding
  alias PlatformWeb.ControlCenter.OnboardingEvents
  alias PlatformWeb.ControlCenter.RolesPanel
  alias PlatformWeb.ControlCenter.RuntimeEvents
  alias PlatformWeb.ControlCenter.UnattachedRuntimes
  alias PlatformWeb.ControlCenter.VaultEvents
  alias PlatformWeb.ControlCenter.WorkspaceEvents
  alias PlatformWeb.CreditsBuying

  import PlatformWeb.ControlCenter.Helpers

  @impl true
  def mount(params, session, socket) do
    current_user_id = session["current_user_id"]

    # Live rows and header for native agents (task 01a10322 stage 4): every
    # observed-state change the agent host reports re-renders them.
    if connected?(socket), do: AgentHost.subscribe()

    {:ok,
     socket
     |> assign(:page_title, "Agents")
     |> assign(:current_user_id, current_user_id)
     # Only the create permission here: :access_scope stays the one the
     # on_mount hook assigned until the first event. Overwriting it at mount
     # stops the first event from changing it, and the runtime panel then
     # keeps its pre-save render (control_center_live_test, tool listing).
     |> assign_create_permission(Platform.Access.Scope.for_user(%{id: current_user_id}))
     # Unattached runtimes (task 01a1b84c stage 2): admins only; a member's
     # list stays [] so the sidebar link and the pane never render for them.
     |> assign(:unattached_runtimes, [])
     |> assign(:unattached_owners, %{})
     |> assign(:agent_host_connected?, AgentHost.connected?())
     |> assign(:restarting_agent_id, nil)
     |> assign(:manageable_agent_ids, MapSet.new())
     # Task 01a285ef stage 3: per character agent that has not answered yet,
     # what this viewer may do about it (`start_rows/1`); the agent ids this
     # view hears `StartState.topic/1` for, and holds a limit timer for.
     |> assign(:start_rows, %{})
     |> assign(:start_subs, MapSet.new())
     |> assign(:start_timers, MapSet.new())
     |> assign(:native_header, nil)
     |> assign(:metered_picker, nil)
     |> assign(:agents, [])
     |> assign(:selected_agent, nil)
     |> assign(:runtime, %{status: :unknown, running?: false, pid: nil, active_session_ids: []})
     |> assign(:overview_counts, %{workspace_files: 0, memories: 0, sessions: 0, vault: 0})
     |> assign(:model_chain_result, {:error, :no_agent_selected})
     |> assign(:workspace_files, [])
     |> assign(:selected_workspace_file, nil)
     |> assign(:selected_file_key, nil)
     |> assign(
       :workspace_form,
       to_form(%{"file_key" => "", "content" => ""}, as: :workspace_file)
     )
     |> NativeAgentEvents.reset()
     |> assign(:session, nil)
     |> assign(:config_entry?, false)
     |> assign(:memory_filters, AgentData.default_memory_filters())
     |> assign(
       :memory_filter_form,
       to_form(AgentData.default_memory_filters(), as: :memory_filters)
     )
     |> assign(:recent_memories, [])
     |> assign(:recent_sessions, [])
     |> assign(:agent_credentials, [])
     |> assign(:platform_credentials, [])
     |> assign(:all_platform_credentials, [])
     |> assign(:show_credential_form, false)
     |> assign(:credential_form, VaultEvents.blank_form())
     |> assign(:config_form, to_form(%{}, as: :config))
     |> assign(
       :create_agent_form,
       to_form(AgentData.default_create_agent_params(), as: :create_agent)
     )
     |> assign(:show_create_agent, false)
     |> assign(:pending_delete_slug, nil)
     |> assign(:pending_delete_runtimes, [])
     |> assign(:memory_form, to_form(AgentData.default_memory_entry(), as: :memory_entry))
     |> assign(:agent_status, :unknown)
     |> assign(:selected_agent_directory_entry, nil)
     # Character builder (task 01a1b6ad stage 2): nil, or how it was opened.
     |> assign(:builder, nil)
     # The way chooser and connect screens of a saved character (task
     # 01a285ef stage 2): nil, or %{phase: :choose | :pick_model |
     # :federated, agent: agent, ...}.
     |> assign(:character_connect, nil)
     # Buying Burrow credits on the way to an agent (task 01a29583 stage 6): the card
     # in the chooser, and news of credits for both the builder and the chooser.
     |> assign(:returned?, params["credits"] == "returned")
     |> assign(:asked_cloud?, false)
     |> assign(:hosting_news, 0)
     |> CreditsBuying.init(params, "/control")
     |> hear_hosting()
     # Onboarding flow assigns
     |> assign(:show_onboarding_chooser, false)
     |> assign(:onboarding_flow, nil)
     |> assign(:selected_template, nil)
     |> assign(:template_form, to_form(%{"name" => ""}, as: :template))
     |> assign(
       :federate_form,
       to_form(%{"runtime_id" => "", "display_name" => "", "agent_name" => ""}, as: :federate)
     )
     |> assign(:federate_result, nil)
     |> assign(:federate_conflict, nil)
     |> assign(:federate_join, nil)
     |> assign(:import_agents, [])
     |> assign(:import_selected, MapSet.new())
     |> assign(:external_agent_form, AgentData.build_external_agent_form())
     |> assign(:probe_result, nil)
     |> assign(:regenerated_token, nil)
     |> assign(:owner_transfer, nil)
     |> assign(:show_add_space_modal, false)
     |> assign(:available_spaces, [])
     |> assign(:available_meeting_spaces, [])
     # A policy refusal raised while a sheet is open (task 01a1ae4b stage 2).
     |> assign(:sheet_refusal, nil)
     # Roles panel assigns (M7 stage 5)
     |> assign(:active_tab, :roles)
     # Below lg the main panel is hidden while no agent is selected, so the
     # Roles panel needs its own way in on a phone (task 01a1e670 stage 3).
     |> assign(:mobile_roles_open?, false)
     |> assign(:show_role_advanced, false)
     |> assign_roles_panel()
     # Avatar upload (task 01a00122 stage 2). `max_entries: 1` also buys the
     # replace semantics for free: `UploadConfig.maybe_replace_sole_entry/2`
     # cancels the previous entry when a second file is picked, so the form
     # never holds two candidate avatars. See `AgentAvatarUpload` for why
     # `accept` is not the type control.
     |> allow_upload(AgentAvatarUpload.upload_name(),
       accept: AgentAvatarUpload.accept(),
       max_entries: 1,
       max_file_size: AgentAvatarUpload.max_file_size()
     )}
  end

  @impl true
  def handle_params(params, _url, socket) do
    agents = AgentData.list_agents()
    selected_slug = AgentData.resolve_selected_agent_slug(params["agent_slug"], agents)
    selected_agent = selected_slug && AgentData.ensure_selected_agent(selected_slug, agents)
    # Re-fetch after ensure_agent may have created/upserted the agent record
    agents = if selected_agent, do: AgentData.list_agents(), else: agents
    selected_agent = selected_agent && Repo.get(Agent, selected_agent.id)

    selected_entry =
      selected_agent && AgentData.find_agent_directory_entry(agents, selected_agent.slug)

    socket =
      socket
      |> close_add_space_modal_on_switch(selected_agent)
      |> assign(:agents, agents)
      |> assign(:selected_agent, selected_agent)
      |> assign(:selected_agent_directory_entry, selected_entry)
      # The unattached-runtimes pane (task 01a1b84c) replaces the Roles view.
      |> assign(
        :mobile_roles_open?,
        socket.assigns.mobile_roles_open? and is_nil(selected_agent) and
          socket.assigns.live_action != :unattached_runtimes
      )
      |> assign_builder_from_params(params)
      |> assign_unattached_runtimes()
      |> assign_start_rows()

    socket =
      if selected_agent do
        assign_agent_panel(socket, selected_agent,
          selected_file_key: params["file"] || socket.assigns[:selected_file_key],
          reset_forms?: agent_changed?(socket, selected_agent)
        )
      else
        assign_empty_panel(socket)
      end

    {:noreply, socket |> maybe_open_connect(params) |> ask_cloud_on_arrival()}
  end

  # Credits may have been bought or switched on since the last poll. Asked once when
  # the page arrives, whatever it opens, and again whenever the builder or the
  # chooser opens after that (`ask_cloud/1`). The news comes as `:hosting_entitlement`.
  defp ask_cloud_on_arrival(%{assigns: %{asked_cloud?: false}} = socket) do
    if connected?(socket),
      do: socket |> assign(:asked_cloud?, true) |> ask_cloud(),
      else: socket
  end

  defp ask_cloud_on_arrival(socket), do: socket

  defp ask_cloud(%{assigns: %{asked_cloud?: true}} = socket) do
    if AgentUsage.hosting_state() != :self_hosted, do: CloudLink.refresh_async()
    socket
  end

  defp ask_cloud(socket), do: socket

  # `CreditsBuying` hears the news for an install admin; for anyone else, here.
  defp hear_hosting(socket) do
    if connected?(socket) and is_nil(socket.assigns.buying) and
         AgentUsage.hosting_state() != :self_hosted,
       do: GatewayRoute.subscribe()

    socket
  end

  # `?connect=1` (task 01a285ef stage 3): Connect and Choose another way, from
  # the Agents list row or the agent's DM, open stage 2's way chooser
  # (B-choose), the one chooser. Only for a character agent waiting on a way
  # and only for whoever may connect it (the `:manage_selected` rule, as the
  # detail's Connect); anyone else lands on the agent with nothing opened.
  defp maybe_open_connect(socket, %{"connect" => "1"}) do
    agent = socket.assigns.selected_agent
    scope = Platform.Access.Scope.for_user(%{id: socket.assigns.current_user_id})

    if is_nil(socket.assigns.character_connect) and match?(%Agent{}, agent) and
         StartState.of(agent) in [:unconnected, :startfail] and may_connect?(scope, agent, socket),
       do: socket |> ask_cloud() |> open_connect(agent),
       else: socket
  end

  defp maybe_open_connect(socket, _params), do: socket

  defp may_connect?(scope, agent, socket) do
    Platform.Access.Agents.manage?(scope, agent) and
      (not NativeAgents.managed?(agent) or
         NativeAgents.can_manage?(socket.assigns.current_user_id, agent))
  end

  # ── Agent host (native agents, task 01a10322 stage 4) ─────────────

  @impl true
  def handle_info({:agent_host_status, _event}, socket) do
    {:noreply, refresh_native(socket)}
  end

  # A character agent's start state moved (task 01a285ef stage 3): a runtime
  # joined, someone pressed Retry or connected it, or its start limit passed.
  def handle_info({:agent_start_changed, _agent_id}, socket) do
    {:noreply, refresh_native(socket)}
  end

  def handle_info({:agent_start_limit, agent_id}, socket) do
    socket = assign(socket, :start_timers, MapSet.delete(socket.assigns.start_timers, agent_id))
    {:noreply, refresh_native(socket)}
  end

  # ── Character builder (task 01a1b6ad stage 2) ─────────────────────

  def handle_info({:character_builder, :closed}, socket) do
    {:noreply, close_builder(socket)}
  end

  def handle_info({:character_builder, :advanced}, socket) do
    {:noreply, socket} =
      OnboardingEvents.handle("open_onboarding_chooser", %{}, close_builder(socket))

    {:noreply, socket}
  end

  # Task 01a285ef stage 2: no "is alive" flash. Arriving on the next
  # screen, under the character strip, is the confirmation: the Claude
  # sign-in, the federate result, or (metered, already started) the agent.
  # The install way starts the agent too, before the sign-in screen: the
  # host creates the agent's user on agent.start, and the Claude sign-in
  # runs as that user, so a never-started agent cannot sign in.
  def handle_info({:character_builder, {:created, %Agent{} = agent, info}}, socket) do
    socket = assign(socket, :builder, nil)

    case info do
      %{way: "install"} ->
        _ = AgentHost.start_agent(agent)
        {:noreply, push_navigate(socket, to: ~p"/control/#{agent.slug}/claude-login")}

      %{way: "federate", runtime: runtime, token: token} ->
        {:noreply,
         socket
         |> assign(:character_connect, federated(agent, runtime, token))
         |> push_patch(to: ~p"/control/#{agent.slug}")}

      %{way: "metered"} ->
        _ = AgentHost.start_agent(agent)
        {:noreply, push_patch(socket, to: ~p"/control/#{agent.slug}")}

      # Saved first, then off to buy. The chooser is what the purchase leads back to,
      # and the browser's Back too: its address takes the builder's place in the
      # history before the page leaves. With a payment under way, or credits just on,
      # there is nothing to buy: the chooser says how it stands.
      %{way: "credits"} ->
        path = CharacterWays.chooser_path(agent)
        view = CreditPurchases.view()

        unless CreditPurchases.settling?(view.state) or view.credits_on?,
          do: send(self(), {:buy_credits, path})

        {:noreply, push_patch(socket, to: path, replace: true)}

      _none ->
        {:noreply, push_patch(socket, to: ~p"/control/#{agent.slug}")}
    end
  end

  def handle_info({:buy_credits, path}, socket),
    do: {:noreply, redirect(socket, to: CreditsBuying.buy_href(path))}

  # Credits are on, but the key that agents use them with didn't come in time.
  def handle_info({:credits_key_late, ref}, socket) do
    case socket.assigns.character_connect do
      %{phase: :choose, pending: ^ref} = c ->
        {:noreply, assign(socket, :character_connect, %{c | pending: :late})}

      _ ->
        {:noreply, socket}
    end
  end

  # Credits, the payment or an invoice changed: what an open builder or chooser
  # offers is read again; what was typed and chosen stays.
  def handle_info(:hosting_entitlement, socket) do
    if is_nil(socket.assigns.buying), do: GatewayRoute.reset_cache()
    scope = Platform.Access.Scope.for_user(%{id: socket.assigns.current_user_id})

    {:noreply,
     socket
     |> assign_create_permission(scope)
     |> assign_start_rows()
     |> update(:hosting_news, &(&1 + 1))
     |> NativeAgentEvents.refresh_metered_picker()
     |> refresh_connect()}
  end

  def handle_info({:character_builder, {:error, reason}}, socket) do
    {:noreply,
     put_flash(
       socket,
       :error,
       "Could not bring it to life (#{inspect(reason)}). Nothing was saved."
     )}
  end

  def handle_info(msg, socket) do
    case Session.handle_info(msg, socket) do
      :unhandled -> {:noreply, socket}
      reply -> reply
    end
  end

  @impl true
  def handle_async(:session_restart, result, socket), do: Session.handle_async(result, socket)

  def handle_async(:character_models, result, socket) do
    case {socket.assigns.character_connect, result} do
      {%{phase: :pick_model, picker: old} = c, {:ok, %{} = picker}} ->
        {:noreply,
         assign(socket, :character_connect, %{c | picker: MeteredPicker.reread(picker, old)})}

      # Read again under a list that is there: it stays.
      {%{phase: :pick_model, picker: %{status: :ready}}, _failed} ->
        {:noreply, socket}

      {%{phase: :pick_model, picker: %{} = picker} = c, _failed} ->
        {:noreply, assign(socket, :character_connect, %{c | picker: %{picker | status: :failed}})}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_async(:metered_picker, result, socket),
    do: NativeAgentEvents.handle_async(:metered_picker, result, socket)

  @doc """
  Re-read the directory and every native-agent view (rows, the managed
  header, who may manage what) after an agent-host event or a control.
  """
  def refresh_native(socket) do
    agents = AgentData.list_agents()
    selected = socket.assigns[:selected_agent]

    socket
    |> assign(:agents, agents)
    |> assign(
      :selected_agent_directory_entry,
      selected && AgentData.find_agent_directory_entry(agents, selected.slug)
    )
    |> assign_native()
    |> assign_start_rows()
  end

  @doc """
  What this viewer may do about each character agent that has not answered
  yet (task 01a285ef stage 3): `%{agent_id => %{can_connect?, noway?,
  admin?, only_way?}}`. `can_connect?` is `Access.Agents.manage?/2`; the
  ways are `CharacterWays.options/2` for that agent, the same ones B-choose
  offers (its owner keeps them under "Admins only", stage 4). Also
  subscribes to each one's `StartState.topic/1` and sets one timer per
  starting agent for its limit.
  """
  def start_rows(socket) do
    scope = Platform.Access.Scope.for_user(%{id: socket.assigns.current_user_id})

    waiting =
      for %{agent: %Agent{} = agent, start_state: state} <- socket.assigns.agents,
          StartState.blocks_composer?(state),
          do: {agent, state}

    Map.new(waiting, fn {agent, state} ->
      can? = state in [:unconnected, :startfail] and may_connect?(scope, agent, socket)
      opts = CharacterWays.options(scope, agent, socket.assigns[:store_app])

      {agent.id,
       %{
         can_connect?: can?,
         noway?: can? and opts.ways == [] and is_nil(opts.stopped),
         admin?: can? and Platform.Access.Agents.may_create_ownerless?(scope),
         only_way?: length(opts.ways) <= 1 and is_nil(opts.stopped)
       }}
    end)
  end

  defp assign_start_rows(socket) do
    socket = assign(socket, :start_rows, start_rows(socket))

    if connected?(socket) do
      Enum.reduce(socket.assigns.agents, socket, &watch_start/2)
    else
      socket
    end
  end

  defp watch_start(%{agent: %Agent{id: id} = agent, start_state: state}, socket)
       when state in [:unconnected, :starting, :startfail] do
    socket =
      if MapSet.member?(socket.assigns.start_subs, id) do
        socket
      else
        StartState.subscribe(id)
        assign(socket, :start_subs, MapSet.put(socket.assigns.start_subs, id))
      end

    if state == :starting and not MapSet.member?(socket.assigns.start_timers, id) do
      Process.send_after(self(), {:agent_start_limit, id}, StartState.remaining_ms(agent) + 50)
      assign(socket, :start_timers, MapSet.put(socket.assigns.start_timers, id))
    else
      socket
    end
  end

  defp watch_start(_entry, socket), do: socket

  defp assign_native(socket) do
    agents = socket.assigns.agents
    user_id = socket.assigns.current_user_id

    manageable =
      for %{managed?: true, agent: %Agent{} = agent} <- agents,
          NativeAgents.can_manage?(user_id, agent),
          into: MapSet.new(),
          do: agent.id

    socket
    |> assign(:agent_host_connected?, AgentHost.connected?())
    |> assign(:manageable_agent_ids, manageable)
    |> clear_finished_restart()
    |> then(&assign(&1, :native_header, native_header(&1)))
  end

  # "Restarting" holds from the click until the host reports the agent in any
  # state other than starting.
  defp clear_finished_restart(%{assigns: %{restarting_agent_id: nil}} = socket), do: socket

  defp clear_finished_restart(%{assigns: %{restarting_agent_id: id}} = socket) do
    case AgentHost.status(id) do
      %{state: :starting} -> socket
      nil -> socket
      _settled -> assign(socket, :restarting_agent_id, nil)
    end
  end

  defp native_header(
         %{assigns: %{selected_agent_directory_entry: %{managed?: true} = entry}} = socket
       ) do
    view = NativeStatus.row(entry)
    restarting? = socket.assigns.restarting_agent_id == entry.agent.id
    connected? = socket.assigns.agent_host_connected?
    key_set? = NativeLogin.api_key_set?(entry.agent)
    login_mode = NativeLogin.login_mode()

    %{
      view: view,
      harness: entry.harness,
      host: AgentHost.host(),
      observed_at: entry.observed && entry.observed.observed_at,
      # Why it needs a login, when the host said (task: show the login step).
      login_reason: NativeStatus.login_reason(entry.observed),
      # An openai_compatible agent's sandbox / endpoint condition (task 01a2337d).
      condition: Platform.AgentHost.Condition.of(entry.observed),
      restarting?: restarting?,
      can_manage?: MapSet.member?(socket.assigns.manageable_agent_ids, entry.agent.id),
      # Agent files (stage 5): is the process up, which saved files has it
      # not picked up, and has the host said what it applied at all.
      live?: NativeAgents.live?(entry.observed),
      pending_keys:
        NativeAgents.pending_file_keys(socket.assigns[:workspace_files] || [], entry.observed),
      applied_known?: is_map(entry.observed && entry.observed.files_applied),
      buttons: NativeStatus.header_buttons(view, connected?, restarting?),
      # Login (stage 6): is an API key saved, and which step to show.
      key_set?: key_set?,
      # Who pays: the question the start environment is built by (task 01a29eec).
      credits?: NativeLogin.metered?(entry.agent),
      login_mode: login_mode,
      login_step: NativeLogin.step(entry.observed, key_set?, login_mode)
    }
  end

  defp native_header(_socket), do: nil

  # "Recent output" is kept with the agent it was read for, so switching
  # agents never shows another agent's pane.
  defp recent_output_for({agent_id, output}, %Agent{id: agent_id}), do: output
  defp recent_output_for(_output, _agent), do: nil

  # ── Roles panel events (M7 stage 5) ───────────────────────────────
  # Source-level guard tests compare every handle_control_event name with this map.
  # Unknown events fail closed before any delegated handler runs.
  @event_policy %{
    "switch_control_tab" => :ui,
    "toggle_role_advanced" => :ui,
    "toggle_mobile_roles" => :ui,
    "assign_role" => :responsibility,
    "clear_role_assignment" => :responsibility,
    "set_responsibility_override" => :responsibility,
    "clear_responsibility_override" => :responsibility,
    "feedback_intake_retry" => :feedback_admin,
    "start_runtime" => :manage_selected,
    "stop_runtime" => :manage_selected,
    "refresh_runtime" => :manage_selected,
    "validate_config" => :manage_selected,
    "save_config" => :manage_selected,
    "remove_avatar" => :manage_selected,
    "cancel_avatar_upload" => :manage_selected,
    "toggle_credential_form" => :vault,
    "create_credential" => :vault,
    "create_agent" => {:create, :custom},
    "toggle_create_agent" => {:create, :custom},
    "request_delete_agent" => :manage_selected,
    "cancel_delete_agent" => :manage_selected,
    "delete_agent" => :manage_selected,
    "select_workspace_file" => :ui,
    "new_workspace_file" => :manage_selected,
    "save_workspace_file" => :manage_selected,
    "filter_memories" => :ui,
    "append_memory" => :manage_selected,
    "open_onboarding_chooser" => :ui,
    "close_onboarding" => :ui,
    "choose_onboarding" => :ui,
    "select_template" => :ui,
    "back_to_templates" => :ui,
    "create_from_template" => {:create, :template},
    "submit_federate" => {:create, :federate},
    "federate_done" => :ui,
    # Task 01a23366 stage 5: the org select recomputes the channel count.
    "federate_change" => :ui,
    "toggle_import_agent" => {:create, :import},
    "submit_import" => {:create, :import},
    # Field validation only (slug re-derivation, form round-trip; no DB or
    # network), so it is :ui: refusing it fired a refusal on every keystroke
    # (task 01a1ae4b). The create itself is submit_external, still gated.
    "external_agent_change" => :ui,
    "submit_external" => {:create, :external},
    "set_vault_mode" => :vault,
    "suspend_federated_runtime" => :manage_selected,
    "unsuspend_federated_runtime" => :manage_selected,
    "revoke_federated_runtime" => :manage_selected,
    # Unattached runtimes (task 01a1b84c): no selected agent, so the gate is
    # admin (agents.manage_all anywhere); the handler re-checks the row.
    "revoke_unattached_runtime" => :unattached_runtimes,
    "regenerate_federated_token" => :manage_selected,
    "dismiss_regenerated_token" => :ui,
    "save_tool_profile" => :manage_selected,
    "save_agent_restrictions" => :manage_selected,
    # Owner control (task 01a1f42d stage 4). :ui because the authority is
    # `NativeAgents.transfer_owner/4` itself (owner or install admin), which
    # `RuntimeEvents` calls; :manage_selected would add a second, different
    # rule in front of it.
    "owner_transfer_review" => :ui,
    "owner_transfer_confirm" => :ui,
    "owner_transfer_cancel" => :ui,
    "set_accepts_chat" => :manage_selected,
    # Grant panel (task 01a1a2e4-9265 stage 3): org admin of the selected
    # agent's owner org, never :manage_selected (a member owner manages
    # their own agent but must not grant themselves a role).
    "open_grant_panel" => :access_admin,
    "close_grant_panel" => :ui,
    "grant_path_change" => :access_admin,
    "grant_capped_permission" => :access_admin,
    "show_add_space_modal" => :manage_selected,
    "hide_add_space_modal" => :ui,
    "add_agent_to_space" => :manage_selected,
    # The way chooser of a saved character (task 01a285ef stage 2). Opening
    # and picking read only. Connecting gives an agent that already exists
    # a runtime: that is connecting, not adding, so its gate is
    # `Access.Agents.may_connect?/2` on the agent being connected (stage 4;
    # its owner may under "Admins only"), and `Character.connect/3` (through
    # `Federation.provision_agent_runtime/3`) checks the same.
    "character_connect_open" => :manage_selected,
    "character_connect_pick" => :ui,
    "character_connect_back" => :ui,
    "character_connect_close" => :ui,
    "character_connect_submit" => :connect_character,
    "character_connect_model" => :connect_character,
    "character_connect_model_pick" => :ui,
    "character_connect_retry" => :ui,
    # Retry on a character agent that didn't start (task 01a285ef stage 3).
    # `StartState.retry/2` is the gate (`Access.Agents.manage?/2` on the
    # agent the param names), so a forged retry changes nothing.
    "agent_start_retry" => :ui,
    "native_start" => :ui,
    "native_stop" => :ui,
    "native_restart" => :ui,
    "submit_native" => {:create, :native},
    # The metered Model picker (task 01a22e24 stage 4): reads only; the
    # create itself is submit_native.
    "metered_retry" => :ui,
    "metered_own_login" => :ui,
    # Provider groups (task 01a22e45 stage 4): expand one group, and keep
    # the chosen model and name across that re-render. Reads only.
    "metered_show_all" => :ui,
    "metered_change" => :ui,
    "native_api_key_save" => :ui,
    "native_api_key_remove" => :ui,
    "native_recent_output" => :ui,
    "session_restart" => :ui,
    "session_restart_confirm" => :ui,
    "session_restart_cancel" => :ui
  }

  @create_refused_message "You don't have permission to add agents to this org."
  @unattached_refused_message "Only admins can revoke unattached runtimes."

  @impl true
  def handle_event(name, params, socket) do
    scope = Platform.Access.Scope.for_user(%{id: socket.assigns.current_user_id})
    socket = assign_access_scope(socket, scope)

    permitted? =
      case Map.get(@event_policy, name) do
        :ui ->
          true

        :vault ->
          true

        :manage_selected ->
          agent = socket.assigns[:selected_agent]

          Platform.Access.Agents.manage?(scope, agent) and
            (not NativeAgents.managed?(agent) or
               NativeAgents.can_manage?(socket.assigns.current_user_id, agent))

        # Every create event names its path; the path's one gate lives in
        # `Platform.Access.Agents.may_create?/2` (owned paths: may_add?/1,
        # ownerless paths: may_create_ownerless?/1).
        {:create, path} ->
          Platform.Access.Agents.may_create?(scope, path)

        :connect_character ->
          case socket.assigns[:character_connect] do
            %{agent: %Agent{} = agent} -> Platform.Access.Agents.may_connect?(scope, agent)
            _ -> false
          end

        :access_admin ->
          GrantEvents.can_grant?(scope, socket.assigns[:selected_agent])

        :unattached_runtimes ->
          Platform.Access.Agents.may_create_ownerless?(scope)

        :responsibility ->
          Platform.Access.Agents.may_federate?(scope)

        # The override form's own check, on no particular agent: holders of
        # agents.manage_all only (task 01a1e670 stage 3).
        :feedback_admin ->
          Platform.Access.Agents.may_release?(scope, nil)

        nil ->
          require Logger
          Logger.warning("[ControlCenterLive] refused unknown event #{inspect(name)}")
          false
      end

    if permitted? do
      handle_control_event(name, params, assign(socket, :sheet_refusal, nil))
    else
      message =
        case Map.get(@event_policy, name) do
          :access_admin ->
            GrantEvents.forbidden_message()

          {:create, path} ->
            create_refused_message(scope, path)

          :unattached_runtimes ->
            @unattached_refused_message

          _ownership ->
            if NativeAgents.managed?(socket.assigns[:selected_agent]),
              do: NativeAgentEvents.refused_message(),
              else: "You can only manage your own agents."
        end

      {:noreply, refuse(socket, message)}
    end
  end

  # A refused create names why: an actor without the agents module gets the
  # generic line; an owned path refused by the install's "Admins only"
  # setting gets the revoked line; an ownerless path names its option.
  defp create_refused_message(scope, path) do
    cond do
      not Platform.Access.Agents.may_federate?(scope) ->
        @create_refused_message

      path in Platform.Access.Agents.owned_create_paths() ->
        Platform.Access.Agents.add_revoked_message()

      true ->
        Platform.Access.Agents.ownerless_locked_message(path)
    end
  end

  # Every policy refusal goes through here (task 01a1ae4b stage 2). The
  # sheets on this page (the onboarding overlay, the Add-to-Space modal and
  # the grant panel) are full-screen overlays above the layout's flash toast,
  # so a flash raised while one is open would land behind it, unread. While a
  # sheet is open the message goes to `:sheet_refusal`, which the sheet
  # renders at the top of its body; the form assigns are left alone, so what
  # was typed stays. With no sheet open it is the page flash, as before.
  defp refuse(socket, message) do
    connect = socket.assigns[:character_connect]

    cond do
      is_map(connect) ->
        assign(socket, :character_connect, Map.put(connect, :refusal, message))

      true ->
        refuse_page(socket, message)
    end
  end

  defp refuse_page(socket, message) do
    if sheet_open?(socket.assigns) do
      assign(socket, :sheet_refusal, message)
    else
      put_flash(socket, :error, message)
    end
  end

  defp sheet_open?(assigns) do
    assigns[:show_onboarding_chooser] == true or assigns[:show_add_space_modal] == true or
      not is_nil(assigns[:grant_panel])
  end

  # ── Roles panel events (M7 stage 5) ───────────────────────────────

  defp handle_control_event("switch_control_tab", %{"tab" => tab}, socket) do
    {:noreply, assign(socket, :active_tab, normalize_tab(tab))}
  end

  defp handle_control_event("toggle_mobile_roles", _params, socket) do
    {:noreply, assign(socket, :mobile_roles_open?, !socket.assigns.mobile_roles_open?)}
  end

  defp handle_control_event("toggle_role_advanced", _params, socket) do
    {:noreply, assign(socket, :show_role_advanced, !socket.assigns.show_role_advanced)}
  end

  # Escape-hatch clause: the inline picker's sentinel value opens the
  # External Agent onboarding flow with the role_key pre-bound so the
  # form's role <select> renders that role pre-selected and the submit
  # handler picks it up (stage 6 wiring, reused here).
  defp handle_control_event(
         "assign_role",
         %{"role_key" => _role_key, "agent_id" => "__new_external__"},
         %{assigns: %{can_create_ownerless?: false}} = socket
       ) do
    # A member cannot create an ownerless agent (task 01a1ae4b): the picker
    # does not offer this sentinel to them, and a forged one lands on the
    # chooser, where the create paths are shown disabled with the reason.
    {:noreply,
     socket
     |> assign(:show_onboarding_chooser, true)
     |> assign(:onboarding_flow, nil)
     |> assign(:probe_result, nil)}
  end

  defp handle_control_event(
         "assign_role",
         %{"role_key" => role_key, "agent_id" => "__new_external__"},
         socket
       ) do
    overrides = %{"role_key" => role_key}

    {:noreply,
     socket
     |> assign(:show_onboarding_chooser, true)
     |> assign(:onboarding_flow, :external)
     |> assign(:external_agent_form, AgentData.build_external_agent_form(overrides))
     |> assign(:probe_result, nil)}
  end

  # No-op: picker's "Choose an agent…" placeholder emits an empty
  # agent_id when the row first renders / on re-select of the default.
  defp handle_control_event("assign_role", %{"role_key" => _key, "agent_id" => ""}, socket) do
    {:noreply, socket}
  end

  # Normal clause: `agent_id` is a real UUID → pin the agent to the role.
  # `assign_role/2` is documented as no-replace (see roles.ex:142) — a
  # unique-constraint failure on `role_key` surfaces as a changeset
  # error and we translate it to a "clear first" flash.
  defp handle_control_event(
         "assign_role",
         %{"role_key" => role_key, "agent_id" => agent_id},
         socket
       )
       when is_binary(agent_id) and agent_id != "" do
    case Platform.Roles.assign_role(role_key, agent_id, actor: socket.assigns.access_scope) do
      {:ok, _assignment} ->
        {:noreply,
         socket
         |> assign_roles_panel()
         |> put_flash(:info, "Filled #{role_key}.")}

      {:error, %Ecto.Changeset{}} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Role already filled — clear it before reassigning."
         )}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, "You can only manage your own agents.")}

      {:error, {:missing_tool, tool}} ->
        {:noreply, put_flash(socket, :error, missing_tool_flash(role_key, agent_id, tool))}
    end
  end

  defp handle_control_event("clear_role_assignment", %{"role_key" => role_key}, socket) do
    case Platform.Roles.unassign_role(role_key, actor: socket.assigns.access_scope) do
      :ok ->
        {:noreply,
         socket
         |> assign_roles_panel()
         |> put_flash(:info, "Cleared assignment for #{role_key}.")}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, "You can only manage your own agents.")}
    end
  end

  defp handle_control_event(
         "set_responsibility_override",
         %{"responsibility_key" => key, "agent_id" => ""},
         socket
       ) do
    case Platform.Roles.clear_override(key, actor: socket.assigns.access_scope) do
      :ok ->
        {:noreply, assign_roles_panel(socket)}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, "You can only manage your own agents.")}
    end
  end

  defp handle_control_event(
         "set_responsibility_override",
         %{"responsibility_key" => key, "agent_id" => agent_id},
         socket
       )
       when is_binary(agent_id) and agent_id != "" do
    case Platform.Roles.set_override(key, agent_id, actor: socket.assigns.access_scope) do
      {:ok, _override} ->
        {:noreply,
         socket
         |> assign_roles_panel()
         |> put_flash(:info, "Override saved for #{key}.")}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, "You can only manage your own agents.")}

      {:error, changeset} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Could not set override: #{changeset_error_summary(changeset)}"
         )}
    end
  end

  # Task 01a1e670 stage 3: re-arm feedback intake records that stopped
  # retrying, then run one sweep off the LiveView process.
  defp handle_control_event("feedback_intake_retry", _params, socket) do
    rearmed = Platform.Feedback.Intake.reset_exhausted()

    Task.Supervisor.start_child(Platform.TaskSupervisor, fn ->
      try do
        Platform.Feedback.Intake.retry_pending()
      rescue
        # A test's sandbox owner can be gone by the time this runs.
        _ in DBConnection.OwnershipError -> :ok
      end
    end)

    {:noreply,
     socket
     |> assign_roles_panel()
     |> put_flash(:info, "Retrying #{rearmed} stopped feedback record(s).")}
  end

  defp handle_control_event("clear_responsibility_override", %{"key" => key}, socket) do
    case Platform.Roles.clear_override(key, actor: socket.assigns.access_scope) do
      :ok ->
        {:noreply,
         socket
         |> assign_roles_panel()
         |> put_flash(:info, "Cleared override for #{key}.")}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, "You can only manage your own agents.")}
    end
  end

  # ── Runtime events (kept here — tightly coupled to socket) ────────

  defp handle_control_event(
         "start_runtime",
         _params,
         %{assigns: %{selected_agent: %Agent{} = agent}} = socket
       ) do
    case AgentServer.start_agent(agent) do
      {:ok, pid} ->
        allow_runtime_sandbox(pid)

        {:noreply,
         socket
         |> put_flash(:info, "Started runtime for #{agent.name}.")
         |> reload_selected_agent()}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Could not start runtime: #{inspect(reason)}")}
    end
  end

  defp handle_control_event("start_runtime", _params, socket), do: {:noreply, socket}

  defp handle_control_event(
         "stop_runtime",
         _params,
         %{assigns: %{selected_agent: %Agent{} = agent}} = socket
       ) do
    case AgentServer.stop_agent(agent) do
      :ok ->
        {:noreply,
         socket
         |> put_flash(:info, "Stopped runtime for #{agent.name}.")
         |> reload_selected_agent()}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Could not stop runtime: #{inspect(reason)}")}
    end
  end

  defp handle_control_event("stop_runtime", _params, socket), do: {:noreply, socket}

  defp handle_control_event(
         "refresh_runtime",
         _params,
         %{assigns: %{selected_agent: %Agent{} = agent}} = socket
       ) do
    case AgentServer.whereis(agent.id) do
      pid when is_pid(pid) ->
        allow_runtime_sandbox(pid)

        case AgentServer.refresh(agent.id) do
          {:ok, _agent} ->
            {:noreply,
             socket
             |> put_flash(:info, "Refreshed runtime for #{agent.name}.")
             |> reload_selected_agent()}

          {:error, reason} ->
            {:noreply, put_flash(socket, :error, "Could not refresh runtime: #{inspect(reason)}")}
        end

      nil ->
        {:noreply, put_flash(socket, :error, "Runtime is not running.")}
    end
  end

  defp handle_control_event("refresh_runtime", _params, socket), do: {:noreply, socket}

  # ── Config save ───────────────────────────────────────────────────

  # `phx-change` on the config form is not decoration — `live_file_input`
  # only reports picked files through the enclosing form's change event, so
  # without this the avatar upload never registers an entry. Rebuilding the
  # form from the submitted params is what keeps the OTHER inputs from being
  # reverted to their assigned values on that re-render.
  defp handle_control_event(
         "validate_config",
         %{"config" => params},
         %{assigns: %{selected_agent: %Agent{} = agent}} = socket
       ) do
    {:noreply, assign(socket, :config_form, AgentData.build_config_form(agent, params))}
  end

  defp handle_control_event("validate_config", _params, socket), do: {:noreply, socket}

  defp handle_control_event(
         "save_config",
         %{"config" => params},
         %{assigns: %{selected_agent: %Agent{} = agent}} = socket
       ) do
    with_native_manager(socket, agent, fn -> save_config(socket, agent, params) end)
  end

  defp handle_control_event("save_config", _params, socket), do: {:noreply, socket}

  # Clears both columns and takes the blob with them, returning the agent to
  # the color-plus-initials fallback. Without this the fallback is
  # unreachable once an avatar is set, because an upload-only control has no
  # way to express "none".
  defp handle_control_event(
         "remove_avatar",
         params,
         %{assigns: %{selected_agent: %Agent{} = agent}} = socket
       ) do
    with_native_manager(socket, agent, fn -> remove_avatar(socket, agent, params) end)
  end

  defp handle_control_event("remove_avatar", _params, socket), do: {:noreply, socket}

  defp handle_control_event("cancel_avatar_upload", %{"ref" => ref}, socket) do
    {:noreply, cancel_upload(socket, AgentAvatarUpload.upload_name(), ref)}
  end

  defp handle_control_event("cancel_avatar_upload", _params, socket), do: {:noreply, socket}

  # ── Vault write events. Both re-check `@root_admin?` inside VaultEvents ──
  #
  # Delegated rather than inlined for the same reason every other panel's
  # events are: the gate, the scope decision and the reason the secret never
  # enters assigns are one argument, and they belong in one file.

  defp handle_control_event("toggle_credential_form", params, socket),
    do: VaultEvents.handle("toggle_credential_form", params, socket)

  defp handle_control_event("create_credential", params, socket),
    do: VaultEvents.handle("create_credential", params, socket)

  # ── Agent CRUD events (delegated) ────────────────────────────────

  defp handle_control_event("create_agent", params, socket),
    do: AgentCrudEvents.handle("create_agent", params, socket)

  defp handle_control_event("toggle_create_agent", params, socket),
    do: AgentCrudEvents.handle("toggle_create_agent", params, socket)

  defp handle_control_event("request_delete_agent", params, socket),
    do: AgentCrudEvents.handle("request_delete_agent", params, socket)

  defp handle_control_event("cancel_delete_agent", params, socket),
    do: AgentCrudEvents.handle("cancel_delete_agent", params, socket)

  defp handle_control_event("delete_agent", params, socket),
    do: AgentCrudEvents.handle("delete_agent", params, socket)

  # ── Workspace events (delegated) ─────────────────────────────────

  defp handle_control_event("select_workspace_file", params, socket),
    do: WorkspaceEvents.handle("select_workspace_file", params, socket)

  defp handle_control_event("new_workspace_file", params, socket),
    do: WorkspaceEvents.handle("new_workspace_file", params, socket)

  defp handle_control_event("save_workspace_file", params, socket),
    do: WorkspaceEvents.handle("save_workspace_file", params, socket)

  # ── Memory events (delegated) ────────────────────────────────────

  defp handle_control_event("filter_memories", params, socket),
    do: MemoryEvents.handle("filter_memories", params, socket)

  defp handle_control_event("append_memory", params, socket),
    do: MemoryEvents.handle("append_memory", params, socket)

  # ── Onboarding flow events (delegated) ────────────────────────────

  # The Add entry opens the character builder (task 01a1b6ad stage 2). The
  # old chooser is one tap further, behind the builder's Advanced link.
  defp handle_control_event("open_onboarding_chooser", _params, socket),
    do: {:noreply, open_builder(socket, %{url?: false})}

  defp handle_control_event("close_onboarding", params, socket),
    do: OnboardingEvents.handle("close_onboarding", params, socket)

  defp handle_control_event("choose_onboarding", params, socket),
    do: OnboardingEvents.handle("choose_onboarding", params, assign(socket, :builder, nil))

  defp handle_control_event("select_template", params, socket),
    do: OnboardingEvents.handle("select_template", params, socket)

  defp handle_control_event("back_to_templates", params, socket),
    do: OnboardingEvents.handle("back_to_templates", params, socket)

  defp handle_control_event("create_from_template", params, socket),
    do: OnboardingEvents.handle("create_from_template", params, socket)

  defp handle_control_event("submit_federate", params, socket),
    do: OnboardingEvents.handle("submit_federate", params, socket)

  defp handle_control_event("federate_change", params, socket),
    do: OnboardingEvents.handle("federate_change", params, socket)

  defp handle_control_event("federate_done", params, socket),
    do: OnboardingEvents.handle("federate_done", params, socket)

  defp handle_control_event("toggle_import_agent", params, socket),
    do: OnboardingEvents.handle("toggle_import_agent", params, socket)

  defp handle_control_event("submit_import", params, socket),
    do: OnboardingEvents.handle("submit_import", params, socket)

  defp handle_control_event("external_agent_change", params, socket),
    do: OnboardingEvents.handle("external_agent_change", params, socket)

  defp handle_control_event("submit_external", params, socket),
    do: OnboardingEvents.handle("submit_external", params, socket)

  defp handle_control_event("set_vault_mode", params, socket),
    do: OnboardingEvents.handle("set_vault_mode", params, socket)

  # ── Native agents (delegated, task 01a10322 stage 4) ──────────────

  # ── The way chooser of a saved character (task 01a285ef stage 2) ──

  defp handle_control_event("character_connect_open", _params, socket) do
    case socket.assigns.selected_agent do
      %Agent{} = agent -> {:noreply, socket |> ask_cloud() |> open_connect(agent)}
      _ -> {:noreply, socket}
    end
  end

  defp handle_control_event("character_connect_pick", %{"way" => way}, socket) do
    case socket.assigns.character_connect do
      %{phase: :choose, ways: ways} = c ->
        if way in ways,
          do: {:noreply, assign(socket, :character_connect, %{c | way: way})},
          else: {:noreply, socket}

      _ ->
        {:noreply, socket}
    end
  end

  defp handle_control_event("character_connect_pick", _params, socket), do: {:noreply, socket}

  defp handle_control_event("character_connect_back", _params, socket) do
    case socket.assigns.character_connect do
      %{phase: :pick_model} = c ->
        {:noreply, put_connect(socket, choose(socket, c.agent))}

      _ ->
        {:noreply, assign(socket, :character_connect, nil)}
    end
  end

  defp handle_control_event("character_connect_close", _params, socket) do
    case socket.assigns.character_connect do
      %{phase: :federated, agent: agent} ->
        {:noreply,
         socket
         |> assign(:character_connect, nil)
         |> push_patch(to: ~p"/control/#{agent.slug}")}

      _ ->
        {:noreply, assign(socket, :character_connect, nil)}
    end
  end

  defp handle_control_event("character_connect_submit", %{"way" => way}, socket) do
    case socket.assigns.character_connect do
      %{phase: :choose, ways: ways, agent: agent} = c ->
        cond do
          way not in ways ->
            {:noreply, socket}

          way == "metered" ->
            {:noreply, open_models(socket, c)}

          true ->
            connect_character(socket, agent, way, CharacterWays.to_way(way, nil))
        end

      _ ->
        {:noreply, socket}
    end
  end

  defp handle_control_event("character_connect_submit", _params, socket), do: {:noreply, socket}

  defp handle_control_event("character_connect_model", params, socket) do
    case socket.assigns.character_connect do
      %{phase: :pick_model, agent: agent, picker: %{status: :ready} = picker} ->
        model = params["model"] || picker.selected

        if MeteredPicker.blocked_reason(picker),
          do: {:noreply, socket},
          else:
            connect_character(socket, agent, "metered", CharacterWays.to_way("metered", model))

      _ ->
        {:noreply, socket}
    end
  end

  # The models couldn't be loaded, or the key for them didn't come: ask again.
  defp handle_control_event("character_connect_retry", _params, socket) do
    case socket.assigns.character_connect do
      %{phase: :pick_model, picker: %{status: :failed}} = c ->
        {:noreply, open_models(socket, %{c | retried?: true})}

      %{phase: :choose, pending: :late} = c ->
        CloudLink.refresh_after_purchase()
        {:noreply, put_connect(socket, %{c | pending: true, retried?: true})}

      _ ->
        {:noreply, socket}
    end
  end

  # Kept, so that a list read again keeps it too.
  defp handle_control_event("character_connect_model_pick", params, socket) do
    case socket.assigns.character_connect do
      %{phase: :pick_model, picker: %{} = picker} = c ->
        picker = MeteredPicker.change(picker, params)
        {:noreply, assign(socket, :character_connect, %{c | picker: picker})}

      _ ->
        {:noreply, socket}
    end
  end

  defp handle_control_event("agent_start_retry", %{"agent_id" => id}, socket)
       when is_binary(id) do
    scope = Platform.Access.Scope.for_user(%{id: socket.assigns.current_user_id})

    case Platform.UUID.valid?(id) && Repo.get(Agent, id) do
      %Agent{} = agent ->
        case StartState.retry(scope, agent) do
          :ok ->
            {:noreply, refresh_native(socket)}

          {:error, :unauthorized} ->
            {:noreply, refuse(socket, "Only someone who can connect #{agent.name} can retry it.")}

          {:error, _} ->
            {:noreply, refresh_native(socket)}
        end

      _none ->
        {:noreply, socket}
    end
  end

  defp handle_control_event("agent_start_retry", _params, socket), do: {:noreply, socket}

  defp handle_control_event("native_start", params, socket),
    do: NativeAgentEvents.handle("native_start", params, socket)

  defp handle_control_event("native_stop", params, socket),
    do: NativeAgentEvents.handle("native_stop", params, socket)

  defp handle_control_event("native_restart", params, socket),
    do: NativeAgentEvents.handle("native_restart", params, socket)

  defp handle_control_event("submit_native", params, socket),
    do: NativeAgentEvents.handle("submit_native", params, socket)

  defp handle_control_event("metered_retry", params, socket),
    do: NativeAgentEvents.handle("metered_retry", params, socket)

  defp handle_control_event("metered_own_login", params, socket),
    do: NativeAgentEvents.handle("metered_own_login", params, socket)

  defp handle_control_event("metered_show_all", params, socket),
    do: NativeAgentEvents.handle("metered_show_all", params, socket)

  defp handle_control_event("metered_change", params, socket),
    do: NativeAgentEvents.handle("metered_change", params, socket)

  defp handle_control_event("native_api_key_save", params, socket),
    do: NativeAgentEvents.handle("native_api_key_save", params, socket)

  defp handle_control_event("native_api_key_remove", params, socket),
    do: NativeAgentEvents.handle("native_api_key_remove", params, socket)

  defp handle_control_event("native_recent_output", params, socket),
    do: NativeAgentEvents.handle("native_recent_output", params, socket)

  # Restart session (task 01a17b1c stage 5). `:ui` in the policy because
  # ConfigFiles.restart/3 is the gate, and audits a refusal.
  defp handle_control_event("session_restart", params, socket),
    do: Session.handle_event("session_restart", params, socket)

  defp handle_control_event("session_restart_confirm", params, socket),
    do: Session.handle_event("session_restart_confirm", params, socket)

  defp handle_control_event("session_restart_cancel", params, socket),
    do: Session.handle_event("session_restart_cancel", params, socket)

  # ── Runtime management events (delegated) ─────────────────────────

  defp handle_control_event("suspend_federated_runtime", params, socket),
    do: RuntimeEvents.handle("suspend_federated_runtime", params, socket)

  defp handle_control_event("unsuspend_federated_runtime", params, socket),
    do: RuntimeEvents.handle("unsuspend_federated_runtime", params, socket)

  defp handle_control_event("revoke_federated_runtime", params, socket),
    do: RuntimeEvents.handle("revoke_federated_runtime", params, socket)

  defp handle_control_event("revoke_unattached_runtime", params, socket),
    do: RuntimeEvents.handle("revoke_unattached_runtime", params, socket)

  defp handle_control_event("regenerate_federated_token", params, socket),
    do: RuntimeEvents.handle("regenerate_federated_token", params, socket)

  defp handle_control_event("dismiss_regenerated_token", params, socket),
    do: RuntimeEvents.handle("dismiss_regenerated_token", params, socket)

  defp handle_control_event("save_tool_profile", params, socket),
    do: RuntimeEvents.handle("save_tool_profile", params, socket)

  defp handle_control_event("save_agent_restrictions", params, socket),
    do: RuntimeEvents.handle("save_agent_restrictions", params, socket)

  defp handle_control_event("owner_transfer_review", params, socket),
    do: RuntimeEvents.handle("owner_transfer_review", params, socket)

  defp handle_control_event("owner_transfer_confirm", params, socket),
    do: RuntimeEvents.handle("owner_transfer_confirm", params, socket)

  defp handle_control_event("owner_transfer_cancel", params, socket),
    do: RuntimeEvents.handle("owner_transfer_cancel", params, socket)

  defp handle_control_event(
         "set_accepts_chat",
         %{"agent_chat" => %{"accepts_chat" => value}},
         %{assigns: %{selected_agent: %Agent{} = agent}} = socket
       ) do
    with_native_manager(socket, agent, fn -> set_accepts_chat(socket, agent, value == "true") end)
  end

  defp handle_control_event("set_accepts_chat", _params, socket), do: {:noreply, socket}

  defp handle_control_event("open_grant_panel", params, socket),
    do: GrantEvents.handle("open_grant_panel", params, socket)

  defp handle_control_event("close_grant_panel", params, socket),
    do: GrantEvents.handle("close_grant_panel", params, socket)

  defp handle_control_event("grant_path_change", params, socket),
    do: GrantEvents.handle("grant_path_change", params, socket)

  defp handle_control_event("grant_capped_permission", params, socket),
    do: GrantEvents.handle("grant_capped_permission", params, socket)

  # ── Add agent to space ─────────────────────────────────────────────

  defp handle_control_event("show_add_space_modal", _params, socket) do
    spaces = Platform.Chat.list_spaces() |> Enum.filter(&(&1.kind != "dm"))
    {others, meetings} = Platform.Chat.MeetingSpaces.partition_for_picker(spaces)

    {:noreply,
     socket
     |> assign(:show_add_space_modal, true)
     |> assign(:available_spaces, others)
     |> assign(:available_meeting_spaces, meetings)}
  end

  defp handle_control_event("hide_add_space_modal", _params, socket) do
    {:noreply, assign(socket, :show_add_space_modal, false)}
  end

  defp handle_control_event(
         "add_agent_to_space",
         %{"space_id" => space_id, "role" => role},
         %{assigns: %{selected_agent: %Agent{} = agent}} = socket
       ) do
    attention_mode = if role == "principal", do: "all", else: "mention"

    case Platform.Chat.add_agent_participant(space_id, agent, attention_mode: attention_mode) do
      {:ok, _participant} ->
        case Platform.Chat.ensure_space_agent(space_id, agent.id, role: role) do
          {:ok, _space_agent} ->
            spaces = Federation.agent_spaces(agent)

            {:noreply,
             socket
             |> assign(:federation_spaces, spaces)
             |> assign(:show_add_space_modal, false)
             |> put_flash(:info, "Agent added to space.")}

          {:error, reason} ->
            {:noreply,
             put_flash(socket, :error, "Could not add agent to space roster: #{inspect(reason)}")}
        end

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Could not add agent to space: #{inspect(reason)}")}
    end
  end

  defp handle_control_event("add_agent_to_space", params, socket) do
    require Logger

    Logger.warning(
      "add_agent_to_space: unmatched — params=#{inspect(params)}, selected_agent=#{inspect(socket.assigns[:selected_agent])}"
    )

    {:noreply,
     put_flash(socket, :error, "Could not add agent to space: agent not selected or invalid.")}
  end

  # Any event this page does not handle is refused here, and only its NAME is
  # logged (task 01a10322 stage 6). Without this clause an unknown event
  # crashed the view, and the crash report printed the event's params
  # verbatim, `:filter_parameters` notwithstanding: a Claude login code sent
  # to a made-up "paste" event would have landed in the log. No event on this
  # page accepts a login code.
  defp handle_control_event(event, _params, socket) do
    require Logger
    Logger.warning("[ControlCenterLive] refused unknown event #{inspect(event)}")
    {:noreply, socket}
  end

  defp normalize_tab("roles"), do: :roles
  defp normalize_tab(_), do: :roles

  # ── Render ────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :role_templates, OnboardingEvents.role_templates())

    ~H"""
    <div class="flex h-full min-h-full flex-col overflow-hidden bg-base-100">
      <Onboarding.overlay
        show={@show_onboarding_chooser}
        onboarding_flow={@onboarding_flow}
        selected_template={@selected_template}
        template_form={@template_form}
        federate_form={@federate_form}
        federate_result={@federate_result}
        federate_conflict={@federate_conflict}
        federate_join={@federate_join}
        import_agents={@import_agents}
        import_selected={@import_selected}
        create_agent_form={@create_agent_form}
        external_agent_form={@external_agent_form}
        probe_result={@probe_result}
        role_templates={@role_templates}
        roles={@roles}
        role_assignments_by_key={@role_assignments_by_key}
        agent_host_connected?={@agent_host_connected?}
        can_create_ownerless?={@can_create_ownerless?}
        can_add_agents?={@can_add_agents?}
        sheet_refusal={@sheet_refusal}
        metered_picker={@metered_picker}
      />

      <CharacterWays.connect_modal
        :if={@character_connect}
        connect={@character_connect}
        buying={@buying}
      />

      <.live_component
        :if={@builder}
        module={CharacterBuilder}
        id="character-builder"
        current_user_id={@current_user_id}
        store_app={@store_app}
        news={@hosting_news}
        payment={@buying && @buying.state}
        agents={@agents}
        step={@builder.step}
        cls={@builder.cls}
        can_create?={@builder.can_create?}
      />

      <%!-- ── Main content ───────────────────────────────────────────── --%>
      <div class="flex min-h-0 flex-1 flex-col overflow-hidden lg:flex-row">
        <%!-- ── Sidebar / agent list (hidden when agent selected on mobile) --%>
        <aside
          id="agent-directory"
          class={[
            "flex min-h-0 w-full flex-col overflow-hidden border-edge bg-base-200/60 lg:w-80 lg:flex-shrink-0 lg:border-r",
            (@selected_agent || @mobile_roles_open?) && "hidden lg:flex"
          ]}
        >
          <div class="border-b border-edge px-4 py-4 sm:px-5">
            <div class="flex items-start justify-between gap-3">
              <div>
                <p class="text-xs font-semibold uppercase tracking-widest text-base-content">
                  Agents
                </p>
                <p class="mt-1 text-sm text-base-content">
                  Manage, federate, and monitor your agents.
                </p>
              </div>
              <div class="flex items-center gap-2">
                <button
                  id="mobile-roles-btn"
                  type="button"
                  phx-click="toggle_mobile_roles"
                  class="btn btn-ghost btn-sm gap-1 lg:hidden"
                >
                  <span class="hero-user-group h-4 w-4" /> Roles
                </button>
                <button
                  :if={@can_add_agents? and !@builder_noway?}
                  id="add-agent-btn-sidebar"
                  type="button"
                  phx-click="open_onboarding_chooser"
                  class="btn btn-primary btn-sm gap-1"
                >
                  <span class="hero-plus h-4 w-4" /> Add
                </button>
                <%!-- "Admins only" (Platform.Agents.AddPolicy): the locked
                     treatment, never a silent no-op. No phx-click, so a
                     tap sends nothing; the event policy stays the gate. --%>
                <button
                  :if={!@can_add_agents? or @builder_noway?}
                  id="add-agent-btn-sidebar"
                  type="button"
                  aria-disabled="true"
                  aria-describedby="add-agent-restricted-line"
                  data-locked="true"
                  class="btn btn-sm cursor-not-allowed gap-1 border border-edge bg-base-200 text-subtle"
                >
                  <span class="hero-lock-closed h-4 w-4 text-info" aria-hidden="true" /> Add
                </button>
              </div>
            </div>
            <p
              :if={!@can_add_agents? or @builder_noway?}
              id="add-agent-restricted-line"
              data-role="add-restricted-line"
              class="mt-2 min-w-0 text-[13px] leading-snug text-subtle"
            >
              {if @can_add_agents?,
                do: CharacterWays.noway_entry_line(),
                else: Platform.Access.Agents.add_restricted_message()}
            </p>
            <%!-- Task 01a1b84c stage 2: admin-only entry to the unattached
                 runtimes pane. The event policy stays the enforcement. --%>
            <.link
              :if={@can_create_ownerless?}
              id="unattached-runtimes-link"
              navigate={~p"/control/unattached-runtimes"}
              class={[
                "mt-3 inline-flex items-center gap-2 text-xs font-medium",
                @live_action == :unattached_runtimes && "text-primary",
                @live_action != :unattached_runtimes && "text-subtle hover:text-base-content"
              ]}
            >
              <span class="hero-link-slash h-4 w-4" /> Unattached runtimes
              <span
                :if={@unattached_runtimes != []}
                id="unattached-runtimes-count"
                class="badge badge-warning badge-sm"
              >
                {length(@unattached_runtimes)}
              </span>
            </.link>
          </div>

          <nav
            id="agent-list"
            class="min-h-0 flex-1 overflow-y-auto overscroll-contain px-3 py-3 sm:px-4 clears-tab-bar"
          >
            <AgentCard.card
              :for={agent <- @agents}
              agent={agent}
              selected_slug={@selected_agent && @selected_agent.slug}
              can_manage?={
                agent[:managed?] == true and
                  MapSet.member?(@manageable_agent_ids, agent.agent.id)
              }
              start={agent[:agent] && Map.get(@start_rows, agent.agent.id)}
            />

            <%!-- ── Empty state ─────────────────────────────────── --%>
            <div
              :if={@agents == []}
              class="flex flex-col items-center gap-6 px-4 py-10 text-center"
            >
              <div>
                <span class="hero-rectangle-stack mx-auto h-12 w-12 text-subtle" />
                <p class="mt-3 text-lg font-semibold text-base-content">Add your first agent</p>
                <p class="mt-1 text-sm text-subtle">
                  Create a character, federate from OpenClaw, import from a workspace, or build from scratch.
                </p>
              </div>

              <div
                :if={!@can_add_agents?}
                id="empty-state-add-grid"
                class="grid w-full max-w-sm grid-cols-2 gap-3"
              >
                <Onboarding.locked_card
                  id="empty-state-create-agent"
                  icon="hero-sparkles"
                  title="Create"
                  line_id="empty-state-restricted-line"
                  compact
                />
                <Onboarding.locked_card
                  id="empty-state-federate"
                  icon="hero-globe-alt"
                  title="Federate"
                  line_id="empty-state-restricted-line"
                  compact
                />
                <Onboarding.locked_card
                  id="empty-state-import"
                  icon="hero-arrow-down-tray"
                  title="Import"
                  line_id="empty-state-restricted-line"
                  compact
                />
                <Onboarding.locked_card
                  id="empty-state-create"
                  icon="hero-wrench-screwdriver"
                  title="Custom"
                  line_id="empty-state-restricted-line"
                  compact
                />
              </div>
              <Onboarding.admin_line_note
                :if={!@can_add_agents?}
                id="empty-state-restricted-line"
                line_title={Platform.Access.Agents.add_restricted_message()}
                line_body={nil}
              />

              <div
                :if={@can_add_agents?}
                id="empty-state-add-grid"
                class="grid w-full max-w-sm grid-cols-2 gap-3"
              >
                <Onboarding.locked_card
                  :if={@builder_noway?}
                  id="empty-state-create-agent"
                  icon="hero-sparkles"
                  title="Create"
                  line_id="empty-state-noway-line"
                  compact
                />
                <button
                  :if={!@builder_noway?}
                  id="empty-state-create-agent"
                  type="button"
                  phx-click="open_onboarding_chooser"
                  class="flex flex-col items-center gap-2 rounded-2xl border border-edge bg-base-100 px-3 py-4 text-center transition hover:border-primary/40 hover:bg-primary/5"
                >
                  <span class="hero-sparkles h-6 w-6 text-primary" />
                  <span class="text-xs font-semibold">Create</span>
                </button>
                <button
                  type="button"
                  phx-click="choose_onboarding"
                  phx-value-flow="federate"
                  class="flex flex-col items-center gap-2 rounded-2xl border border-edge bg-base-100 px-3 py-4 text-center transition hover:border-primary/40 hover:bg-primary/5"
                >
                  <span class="hero-globe-alt h-6 w-6 text-primary" />
                  <span class="text-xs font-semibold">Federate</span>
                </button>
                <button
                  :if={@can_create_ownerless?}
                  type="button"
                  phx-click="choose_onboarding"
                  phx-value-flow="import"
                  class="flex flex-col items-center gap-2 rounded-2xl border border-edge bg-base-100 px-3 py-4 text-center transition hover:border-primary/40 hover:bg-primary/5"
                >
                  <span class="hero-arrow-down-tray h-6 w-6 text-primary" />
                  <span class="text-xs font-semibold">Import</span>
                </button>
                <Onboarding.locked_card
                  :if={!@can_create_ownerless?}
                  id="empty-state-import"
                  icon="hero-arrow-down-tray"
                  title="Import"
                  line_id="empty-state-admin-line"
                  compact
                />
                <button
                  :if={@can_create_ownerless?}
                  type="button"
                  phx-click="choose_onboarding"
                  phx-value-flow="create"
                  class="flex flex-col items-center gap-2 rounded-2xl border border-edge bg-base-100 px-3 py-4 text-center transition hover:border-primary/40 hover:bg-primary/5"
                >
                  <span class="hero-wrench-screwdriver h-6 w-6 text-primary" />
                  <span class="text-xs font-semibold">Custom</span>
                </button>
                <Onboarding.locked_card
                  :if={!@can_create_ownerless?}
                  id="empty-state-create"
                  icon="hero-wrench-screwdriver"
                  title="Custom"
                  line_id="empty-state-admin-line"
                  compact
                />
              </div>
              <Onboarding.admin_line_note
                :if={@can_add_agents? and @builder_noway?}
                id="empty-state-noway-line"
                line_title={CharacterWays.noway_entry_line()}
                line_body={nil}
              />
              <Onboarding.admin_line_note
                :if={@can_add_agents? and !@can_create_ownerless?}
                id="empty-state-admin-line"
                line_title={Platform.Access.Agents.ownerless_locked_message([:import, :custom])}
              />
            </div>
          </nav>
        </aside>

        <%!-- ── Main panel ─────────────────────────────────────────── --%>
        <%!-- clears-tab-bar: below lg its last control (the Roles panel's
             Show advanced) must scroll clear of the fixed bottom nav. --%>
        <main
          id="control-main-panel"
          class={[
            "min-h-0 flex-1 overflow-y-auto clears-tab-bar",
            is_nil(@selected_agent) && !@mobile_roles_open? &&
              @live_action != :unattached_runtimes && "hidden lg:block"
          ]}
        >
          <div
            :if={
              is_nil(@selected_agent) and @mobile_roles_open? and
                @live_action != :unattached_runtimes
            }
            class="px-4 pt-4 sm:px-6 lg:hidden"
          >
            <button
              id="mobile-roles-back"
              type="button"
              phx-click="toggle_mobile_roles"
              class="btn btn-ghost btn-sm gap-1"
            >
              <span class="hero-arrow-left h-4 w-4" /> Agents
            </button>
          </div>
          <%!-- Unattached runtimes pane (task 01a1b84c stage 2) --%>
          <UnattachedRuntimes.panel
            :if={@live_action == :unattached_runtimes and @can_create_ownerless?}
            runtimes={@unattached_runtimes}
            owners={@unattached_owners}
          />
          <UnattachedRuntimes.admins_only :if={
            @live_action == :unattached_runtimes and not @can_create_ownerless?
          } />
          <%!-- Agent detail view --%>
          <div
            :if={@selected_agent}
            class="mx-auto flex max-w-7xl flex-col gap-6 px-4 py-4 sm:px-6 sm:py-6"
          >
            <AgentDetail.header
              agent={@selected_agent}
              can_manage?={Platform.Access.Agents.manage?(@access_scope, @selected_agent)}
              runtime={@runtime}
              federation_online?={@federation_online?}
              selected_agent_directory_entry={@selected_agent_directory_entry}
              pending_delete_slug={@pending_delete_slug}
              pending_delete_runtimes={@pending_delete_runtimes}
              native={@native_header}
            />

            <CharacterWays.unconnected
              :if={unconnected_character?(@selected_agent)}
              agent={@selected_agent}
              can_connect?={Platform.Access.Agents.manage?(@access_scope, @selected_agent)}
            />

            <AgentDetail.chat_toggle
              :if={Platform.Access.Agents.manage?(@access_scope, @selected_agent)}
              agent={@selected_agent}
            />

            <AgentDetail.stats
              agent={@selected_agent}
              runtime={@runtime}
              federation_online?={@federation_online?}
              federation_runtime={@federation_runtime}
              federation_spaces={@federation_spaces}
              overview_counts={@overview_counts}
            />

            <div :if={@selected_agent.runtime_type == "external"} class="flex flex-col gap-6">
              <section
                :if={@config_entry?}
                id="agent-session"
                class="overflow-hidden rounded-3xl border border-edge bg-base-100"
              >
                <SessionStrip.strip :if={@session} id="agent-session-strip" session={@session} />
                <div class="flex flex-wrap items-center justify-between gap-3 px-4 py-3">
                  <span class="text-sm text-base-content">
                    Instructions, skills, settings and MCP servers
                  </span>
                  <.link
                    id="open-agent-config"
                    navigate={~p"/control/#{@selected_agent.slug}/config"}
                    class="btn btn-sm btn-ghost border border-subtle"
                  >
                    Configuration
                  </.link>
                </div>
              </section>

              <AgentDetail.federation_panels
                agent={@selected_agent}
                federation_runtime={@federation_runtime}
                config_form={@config_form}
                uploads={@uploads}
                regenerated_token={@regenerated_token}
                federation_online?={@federation_online?}
                federation_spaces={@federation_spaces}
                show_add_space_modal={@show_add_space_modal}
                available_spaces={@available_spaces}
                available_meeting_spaces={@available_meeting_spaces}
                current_user_id={@current_user_id}
                managed?={not is_nil(@native_header)}
                can_grant?={@can_grant?}
                grant_panel={@grant_panel}
                sheet_refusal={@sheet_refusal}
                owner_transfer={@owner_transfer}
                can_manage?={
                  Platform.Access.Agents.manage?(@access_scope, @selected_agent) and
                    (is_nil(@native_header) or @native_header.can_manage?)
                }
              />

              <%!-- Login steps (stage 6) replace the files area while the agent
                   waits for a login. --%>
              <NativeLoginPanel.panel
                :if={@native_header && @native_header.view.state == :needs_login}
                agent={@selected_agent}
                can_manage?={@native_header.can_manage?}
                key_set?={@native_header.key_set?}
                step={@native_header.login_step}
                mode={@native_header.login_mode}
                connect_ai?={Burrow.burrow?(@selected_agent)}
              />

              <NativeFiles.summary
                :if={@native_header && @native_header.view.state != :needs_login}
                agent={@selected_agent}
                can_manage?={@native_header.can_manage?}
                workspace_files={@workspace_files}
              />

              <NativeLoginPanel.summary
                :if={
                  @native_header && @native_header.view.state != :needs_login &&
                    @native_header.harness == "claude_code"
                }
                agent={@selected_agent}
                can_manage?={@native_header.can_manage?}
                key_set?={@native_header.key_set?}
                credits?={@native_header.credits?}
                step={@native_header.login_step}
                mode={@native_header.login_mode}
                connect_ai?={Burrow.burrow?(@selected_agent)}
              />

              <NativeLoginPanel.logs
                :if={@native_header && @native_header.can_manage?}
                agent={@selected_agent}
                output={recent_output_for(@native_recent_output, @selected_agent)}
              />
            </div>

            <%!-- Config + model routing (built-in agents only) --%>
            <div
              :if={
                @selected_agent.runtime_type != "external" and
                  Platform.Access.Agents.manage?(@access_scope, @selected_agent)
              }
              class="grid gap-6 xl:grid-cols-[minmax(0,1.6fr)_minmax(320px,0.9fr)]"
            >
              <div class="flex min-w-0 flex-col gap-6">
                <AgentDetail.config_form
                  agent={@selected_agent}
                  config_form={@config_form}
                  uploads={@uploads}
                  model_chain_result={@model_chain_result}
                  selected_agent_directory_entry={@selected_agent_directory_entry}
                />

                <AgentDetail.workspace_editor
                  workspace_files={@workspace_files}
                  selected_file_key={@selected_file_key}
                  selected_workspace_file={@selected_workspace_file}
                  workspace_form={@workspace_form}
                />

                <AgentDetail.memory_browser
                  memory_filter_form={@memory_filter_form}
                  recent_memories={@recent_memories}
                  memory_form={@memory_form}
                />
              </div>

              <div class="flex min-w-0 flex-col gap-6">
                <AgentDetail.runtime_monitor
                  runtime={@runtime}
                  recent_sessions={@recent_sessions}
                />

                <AgentDetail.vault_panel
                  agent_credentials={@agent_credentials}
                  platform_credentials={@platform_credentials}
                  all_platform_credentials={@all_platform_credentials}
                  root_admin?={@root_admin?}
                  show_credential_form={@show_credential_form}
                  credential_form={@credential_form}
                />
              </div>
            </div>
          </div>

          <%!-- No agent selected → Roles panel (M7 stage 5 + 6 advanced) --%>
          <RolesPanel.panel
            :if={
              is_nil(@selected_agent) and @active_tab == :roles and
                @live_action != :unattached_runtimes
            }
            roles={@roles}
            role_bundles={@role_bundles}
            role_assignments_by_key={@role_assignments_by_key}
            show_role_advanced={@show_role_advanced}
            responsibility_rows={@responsibility_rows}
            role_bundle_health={@role_bundle_health}
            selectable_agents={@selectable_agents}
            access_scope={@access_scope}
            can_create_ownerless?={@can_create_ownerless?}
          />
        </main>
      </div>

      <%!-- Floating add button (mobile, when agents exist and no agent selected) --%>
      <button
        :if={
          @agents != [] && is_nil(@selected_agent) && !@mobile_roles_open? &&
            !@show_onboarding_chooser && !@builder_noway?
        }
        type="button"
        phx-click="open_onboarding_chooser"
        class="fixed bottom-[calc(env(safe-area-inset-bottom)+1.5rem+var(--bottom-nav-height,0px))] right-6 z-40 btn btn-primary btn-circle shadow-lg lg:hidden"
      >
        <span class="hero-plus h-6 w-6" />
      </button>

      <%!-- Kept open while it holds a refusal, so the refusal is read where
           the person is looking (task 01a1ae4b stage 2). --%>
      <PlatformWeb.ControlCenter.RuntimePanel.grant_panel
        :if={@grant_panel && (@can_grant? or not is_nil(@sheet_refusal))}
        panel={@grant_panel}
        sheet_refusal={@sheet_refusal}
      />
    </div>
    """
  end

  # ── Private: the way chooser (task 01a285ef stage 2) ──────────────

  # `awaiting?`: credits are on their way, by a purchase from here or one that is
  # settling. Then no other way is chosen for the person, and once the credits are
  # there the model step opens by itself (`credits_here?/2`). Buying is the card's
  # above the ways, not a way among them (`buy?`).
  defp choose(socket, %Agent{} = agent) do
    scope = Platform.Access.Scope.for_user(%{id: socket.assigns.current_user_id})
    opts = CharacterWays.options(scope, agent, socket.assigns[:store_app])
    buying = socket.assigns.buying
    settling? = buying != nil and CreditPurchases.settling?(buying.state)
    ways = opts.ways -- ["credits"]
    buy? = "credits" in opts.ways
    pending? = buying != nil and ways != [] and AgentUsage.hosting_state() == :pending
    awaiting? = buy? or pending? or settling?

    %{
      phase: :choose,
      agent: agent,
      ways: ways,
      buy?: buy?,
      pending: if(pending? and not settling?, do: true),
      awaiting?: awaiting?,
      linked?: opts.linked?,
      stopped: opts.stopped,
      way: if(awaiting?, do: nil, else: List.first(ways)),
      retried?: false,
      picker: nil,
      refusal: nil
    }
  end

  # Back from the purchase with the credits there already: straight to the models.
  defp open_connect(socket, agent) do
    connect = choose(socket, agent)
    returned? = socket.assigns.returned?
    socket = assign(socket, :returned?, false)

    if returned? and credits_here?(socket, %{connect | awaiting?: true, way: nil}),
      do: open_models(socket, connect),
      else: put_connect(socket, connect)
  end

  # `pending`: nil, a reference while the key is awaited (`{:credits_key_late, ref}`
  # comes when it took too long), then `:late`.
  defp put_connect(socket, %{pending: true} = connect) do
    ref = make_ref()
    wait = Application.get_env(:platform, :credits_key_wait_ms, 30_000)
    Process.send_after(self(), {:credits_key_late, ref}, wait)
    assign(socket, :character_connect, %{connect | pending: ref})
  end

  defp put_connect(socket, connect), do: assign(socket, :character_connect, connect)

  defp credits_here?(%{assigns: %{buying: %{state: :buy}}}, connect),
    do: connect.awaiting? and is_nil(connect.way) and "metered" in connect.ways

  defp credits_here?(_socket, _connect), do: false

  defp open_models(socket, connect) do
    user_id = socket.assigns.current_user_id
    admin? = Platform.Tenancy.root_admin?(%{id: user_id})
    credits? = CreditPurchases.offer_buy?(user_id, socket.assigns[:store_app])

    picker =
      case connect.picker do
        %{status: :ready} = picker -> picker
        _none -> %{MeteredPicker.loading(admin?, credits?) | retried?: connect.retried?}
      end

    socket
    |> assign(:character_connect, %{
      connect
      | phase: :pick_model,
        way: "metered",
        refusal: nil,
        picker: picker
    })
    |> start_async(:character_models, fn -> MeteredPicker.load(admin?, credits?) end)
  end

  # What the open chooser offers, after news. A way the person picked stays while it
  # is offered, and so does having picked none while credits are on their way.
  defp refresh_connect(%{assigns: %{character_connect: %{phase: phase} = held}} = socket)
       when phase in [:choose, :pick_model] do
    now = choose(socket, held.agent)

    cond do
      phase == :pick_model and "metered" in now.ways ->
        open_models(socket, held)

      phase == :pick_model ->
        put_connect(socket, now)

      true ->
        way =
          cond do
            held.way in now.ways -> held.way
            held.awaiting? and is_nil(held.way) -> nil
            true -> now.way
          end

        next = %{
          now
          | way: way,
            awaiting?: held.awaiting? or now.awaiting?,
            pending: now.pending && (held.pending || true),
            retried?: held.retried?,
            refusal: held.refusal
        }

        if credits_here?(socket, next),
          do: open_models(socket, next),
          else: put_connect(socket, next)
    end
  end

  defp refresh_connect(socket), do: socket

  # A saved character with nothing behind it (B-unconnected): built in the
  # builder, never given a runtime.
  # Task 01a285ef stage 3: the same derivation as the list row and the DM.
  defp unconnected_character?(agent), do: StartState.of(agent) == :unconnected

  defp federated(agent, runtime, token) do
    %{
      phase: :federated,
      agent: agent,
      runtime_id: runtime.runtime_id,
      token: token,
      ws_url: CharacterWays.ws_url(),
      refusal: nil
    }
  end

  defp connect_character(socket, agent, way_id, way) do
    case Character.connect(agent, %{id: socket.assigns.current_user_id}, way) do
      {:ok, %{agent: agent, runtime: runtime, token: token}} ->
        {:noreply, assign(socket, :character_connect, federated(agent, runtime, token))}

      {:ok, %{agent: agent}} when way_id == "install" ->
        _ = start_connected(agent)

        {:noreply,
         socket
         |> assign(:character_connect, nil)
         |> push_navigate(to: ~p"/control/#{agent.slug}/claude-login")}

      {:ok, %{agent: agent}} ->
        _ = start_connected(agent)

        {:noreply,
         socket
         |> assign(:character_connect, nil)
         |> push_patch(to: ~p"/control/#{agent.slug}")}

      {:error, :adding_restricted} ->
        {:noreply, refuse(socket, Platform.Access.Agents.add_revoked_message())}

      {:error, :unauthorized} ->
        {:noreply, refuse(socket, "Only someone who manages #{agent.name} can connect it.")}

      {:error, reason} ->
        {:noreply, refuse(socket, "Couldn't connect #{agent.name} (#{inspect(reason)}).")}
    end
  end

  # `AgentHost.start_agent/1` sends nothing to an agent the host reports as
  # anything but stopped, and "Choose another way" is offered on one that did
  # not start. Its process has the old way's environment, so replace it (task
  # 01a29eec).
  defp start_connected(agent) do
    case AgentHost.status(agent) do
      %{state: state} when state != :stopped -> AgentHost.restart_agent(agent)
      _stopped_or_unknown -> AgentHost.start_agent(agent)
    end
  end

  # ── Private: character builder (task 01a1b6ad stage 2) ────────────

  # ?create=1&step=<id>&cls=<id> opens the builder at that step and class.
  # A builder the URL opened closes when the URL drops create; one opened
  # from the Add button is left alone by unrelated patches.
  defp assign_builder_from_params(socket, %{"create" => "1"} = params) do
    case socket.assigns.builder do
      nil -> open_builder(socket, %{url?: true, step: params["step"], cls: params["cls"]})
      _open -> socket
    end
  end

  defp assign_builder_from_params(socket, _params) do
    case socket.assigns.builder do
      %{url?: true} -> assign(socket, :builder, nil)
      _ -> socket
    end
  end

  # A member the builder could not end in an agent for (no way open, no
  # Save for later: `CharacterWays.builder_noway?/1`) never opens it; the
  # Add entry is locked with the B-noway line instead (task 01a285ef
  # stage 4), so a forged open or `?create=1` is a no-op.
  defp open_builder(socket, opts) do
    scope = Platform.Access.Scope.for_user(%{id: socket.assigns.current_user_id})

    if CharacterWays.builder_noway?(scope),
      do: socket,
      else: socket |> ask_cloud() |> do_open_builder(scope, opts)
  end

  defp do_open_builder(socket, scope, opts) do
    socket
    |> assign(:show_onboarding_chooser, false)
    |> assign(:onboarding_flow, nil)
    |> assign(
      :builder,
      Map.merge(%{step: nil, cls: nil}, opts)
      |> Map.put(:can_create?, Platform.Access.Agents.may_add?(scope))
    )
  end

  # Closing discards the builder's state with the component. A builder the
  # URL opened also drops the query, so a reload does not reopen it.
  defp close_builder(socket) do
    case socket.assigns.builder do
      %{url?: true} ->
        path =
          case socket.assigns.selected_agent do
            %Agent{slug: slug} -> ~p"/control/#{slug}"
            _ -> ~p"/control"
          end

        socket |> assign(:builder, nil) |> push_patch(to: path)

      _ ->
        assign(socket, :builder, nil)
    end
  end

  # ── Private: panel assignment ─────────────────────────────────────

  # Whether this user may create an ownerless agent (External Agent, Import,
  # template, Create Custom). The chooser, the empty-state grid and the roles
  # picker read it so a member sees those paths closed before typing
  # (task 01a1ae4b); the event policy stays the enforcement.
  defp assign_create_permission(socket, scope) do
    socket
    |> assign(:can_create_ownerless?, Platform.Access.Agents.may_create_ownerless?(scope))
    |> assign(:can_add_agents?, Platform.Access.Agents.may_add?(scope))
    |> assign(:builder_noway?, CharacterWays.builder_noway?(scope))
  end

  defp assign_access_scope(socket, scope) do
    socket |> assign(:access_scope, scope) |> assign_create_permission(scope)
  end

  # Task 01a1b84c stage 2. Admins get the live list on every navigation (it
  # feeds the sidebar count and the pane); everyone else keeps []. Owner rows
  # are resolved once per list so the pane shows a name, not an id.
  defp assign_unattached_runtimes(%{assigns: %{can_create_ownerless?: true}} = socket) do
    runtimes = Federation.list_unattached_runtimes(socket.assigns.access_scope)

    owners =
      runtimes
      |> Enum.map(& &1.owner_user_id)
      |> Platform.Accounts.get_users_map(include_archived: true)

    socket
    |> assign(:unattached_runtimes, runtimes)
    |> assign(:unattached_owners, owners)
  end

  defp assign_unattached_runtimes(socket) do
    socket |> assign(:unattached_runtimes, []) |> assign(:unattached_owners, %{})
  end

  # Task 01a28658 stage 2: the scribe / triage roles refuse an agent that
  # cannot call their completion tool; say which tool and how to fix it.
  defp missing_tool_flash(role_key, agent_id, tool) do
    agent_name =
      case Platform.Agents.get_agent(agent_id) do
        %{name: name} when is_binary(name) and name != "" -> name
        _ -> "This agent"
      end

    role_name =
      case Platform.Roles.get_role(role_key) do
        %{name: name} when is_binary(name) and name != "" -> name
        _ -> role_key
      end

    "#{agent_name} can't call #{tool}, so it can't hold #{role_name}. " <>
      "Add the meetings group to its tool profile first."
  end

  defp assign_roles_panel(socket) do
    socket
    |> assign(:roles, AgentData.list_roles())
    |> assign(:role_bundles, AgentData.role_bundles())
    |> assign(:role_assignments_by_key, AgentData.role_assignments_by_key())
    |> assign(:responsibility_rows, AgentData.responsibility_rows())
    |> assign(:role_bundle_health, AgentData.role_bundle_health())
    |> assign(
      :selectable_agents,
      Enum.filter(
        AgentData.list_selectable_agents(),
        &Platform.Access.Agents.may_assign?(socket.assigns[:access_scope], &1)
      )
    )
  end

  defp assign_empty_panel(socket) do
    socket
    |> assign(:page_title, "Agents")
    |> assign(:selected_agent, nil)
    |> assign(:runtime, %{status: :unknown, running?: false, pid: nil, active_session_ids: []})
    |> assign(:overview_counts, %{workspace_files: 0, memories: 0, sessions: 0, vault: 0})
    |> assign(:model_chain_result, {:error, :no_agent_selected})
    |> assign(:workspace_files, [])
    |> assign(:selected_workspace_file, nil)
    |> assign(:selected_file_key, nil)
    |> assign(:workspace_form, to_form(%{"file_key" => "", "content" => ""}, as: :workspace_file))
    |> NativeAgentEvents.reset()
    |> Session.init(nil, nil, :none)
    |> assign(:config_entry?, false)
    |> assign(:memory_filters, AgentData.default_memory_filters())
    |> assign(
      :memory_filter_form,
      to_form(AgentData.default_memory_filters(), as: :memory_filters)
    )
    |> assign(:recent_memories, [])
    |> assign(:recent_sessions, [])
    |> assign(:agent_credentials, [])
    |> assign(:platform_credentials, [])
    |> assign(:config_form, to_form(%{}, as: :config))
    |> assign(
      :create_agent_form,
      to_form(AgentData.default_create_agent_params(), as: :create_agent)
    )
    |> assign(:show_create_agent, socket.assigns[:show_create_agent] || false)
    |> assign(:pending_delete_slug, nil)
    |> assign(:pending_delete_runtimes, [])
    |> assign(:memory_form, to_form(AgentData.default_memory_entry(), as: :memory_entry))
    |> assign(:agent_status, PlatformWeb.ShellLive.default_agent_status())
    |> assign(:selected_agent_directory_entry, nil)
    |> assign(:regenerated_token, nil)
    |> assign(:federation_runtime, nil)
    |> assign(:federation_online?, false)
    |> assign(:federation_spaces, [])
    |> assign(:can_grant?, false)
    |> assign(:grant_panel, nil)
    |> assign(:show_add_space_modal, false)
    |> assign(:available_spaces, [])
    |> assign(:available_meeting_spaces, [])
    |> assign_roles_panel()
    |> assign_native()
  end

  # The Add-to-Space modal belongs to the agent it was opened for. Its render
  # condition is only `@show_add_space_modal` (so a refusal can render in it),
  # so it is closed when another agent is selected (task 01a1ae4b stage 2).
  # Called before `:selected_agent` is reassigned; a refresh of the same agent
  # leaves it open.
  defp close_add_space_modal_on_switch(socket, selected_agent) do
    case {socket.assigns[:selected_agent], selected_agent} do
      {%Agent{id: id}, %Agent{id: id}} -> socket
      _switched -> assign(socket, :show_add_space_modal, false)
    end
  end

  defp assign_agent_panel(socket, %Agent{} = agent, opts) do
    memory_filters =
      AgentData.normalize_memory_filters(
        Keyword.get(
          opts,
          :memory_filters,
          socket.assigns[:memory_filters] || AgentData.default_memory_filters()
        )
      )

    workspace_files = MemoryContext.list_workspace_files(agent.id)

    selected_workspace_file =
      AgentData.select_workspace_file(
        workspace_files,
        Keyword.get(opts, :selected_file_key) || socket.assigns[:selected_file_key]
      )

    agent_credentials = Platform.Vault.list(scope: {:agent, agent.id})
    platform_credentials = AgentData.relevant_platform_credentials(agent)
    # Unfiltered, unlike `platform_credentials` above, which drops anything
    # whose provider is outside this agent's model chain. The admin write
    # surface needs to show what actually exists in the vault, or a credential
    # created for a provider this agent does not use reads as a failed write.
    all_platform_credentials = Platform.Vault.list(scope: {:platform, nil})
    runtime = AgentData.runtime_snapshot(agent)

    socket
    |> assign(:page_title, "Agents · #{agent.name}")
    |> assign(:selected_agent, agent)
    |> assign(:runtime, runtime)
    |> assign(:overview_counts, %{
      workspace_files: length(workspace_files),
      memories: AgentData.count_memories(agent.id),
      sessions: AgentData.count_sessions(agent.id),
      vault: length(agent_credentials) + length(platform_credentials)
    })
    |> assign(:model_chain_result, Config.model_chain(agent))
    |> assign(:workspace_files, workspace_files)
    |> assign(:selected_workspace_file, selected_workspace_file)
    |> assign(:selected_file_key, selected_workspace_file && selected_workspace_file.file_key)
    |> assign(
      :workspace_form,
      AgentData.build_workspace_form(
        workspace_files,
        selected_workspace_file,
        Keyword.get(opts, :workspace_params, %{})
      )
    )
    |> assign(:memory_filters, memory_filters)
    |> assign(:memory_filter_form, to_form(memory_filters, as: :memory_filters))
    |> assign(:recent_memories, AgentData.list_filtered_memories(agent.id, memory_filters))
    |> assign(:recent_sessions, AgentData.list_recent_sessions(agent.id))
    |> assign(:agent_credentials, agent_credentials)
    |> assign(:platform_credentials, platform_credentials)
    |> assign(:all_platform_credentials, all_platform_credentials)
    |> assign(
      :config_form,
      AgentData.build_config_form(agent, Keyword.get(opts, :config_params, %{}))
    )
    |> assign(
      :selected_agent_directory_entry,
      AgentData.find_agent_directory_entry(socket.assigns.agents, agent.slug)
    )
    |> assign(:pending_delete_slug, pending_delete_slug(socket, agent.slug))
    |> assign_pending_delete_runtimes(agent)
    |> assign(:memory_form, AgentData.build_memory_form(Keyword.get(opts, :memory_params)))
    |> assign(:agent_status, PlatformWeb.ShellLive.default_agent_status())
    |> assign_federation_data(agent)
    |> assign_native()
    |> assign_session_strip(agent)
  end

  # The standalone Restart session strip and the Configuration entry (task
  # 01a17b1c stage 5), behind ConfigFiles' own gate. An owner whose agent
  # cannot be configured right now (opt-in off, CLI too old, offline) still
  # gets the entry: the screen says why in one line.
  defp assign_session_strip(socket, %Agent{runtime_type: "external"} = agent) do
    actor = %{id: socket.assigns.current_user_id}
    described = Platform.Agents.ConfigFiles.describe(actor, agent)

    socket
    |> Session.init(actor, agent, described)
    |> assign(:config_entry?, described != {:error, :forbidden})
  end

  defp assign_session_strip(socket, _agent),
    do: socket |> Session.init(nil, nil, :none) |> assign(:config_entry?, false)

  defp assign_federation_data(socket, %Agent{runtime_type: "external"} = agent) do
    runtime = Federation.get_runtime_for_agent(agent)
    online? = runtime != nil && RuntimePresence.online?(runtime.runtime_id)
    spaces = Federation.agent_spaces(agent)

    scope = Platform.Access.Scope.for_user(%{id: socket.assigns[:current_user_id]})
    agent_id = agent.id
    same_agent? = match?(%{agent_id: ^agent_id}, socket.assigns[:grant_panel])

    socket
    |> assign(:federation_runtime, runtime)
    |> assign(:federation_online?, online?)
    |> assign(:federation_spaces, spaces)
    |> assign(:can_grant?, GrantEvents.can_grant?(scope, agent))
    |> assign(:grant_panel, if(same_agent?, do: socket.assigns[:grant_panel], else: nil))
  end

  defp assign_federation_data(socket, _agent) do
    socket
    |> assign(:federation_runtime, nil)
    |> assign(:federation_online?, false)
    |> assign(:federation_spaces, [])
    |> assign(:can_grant?, false)
    |> assign(:grant_panel, nil)
  end

  def reload_selected_agent(socket, opts \\ [])

  def reload_selected_agent(%{assigns: %{selected_agent: %Agent{} = agent}} = socket, opts) do
    refreshed_agent = Repo.get!(Agent, agent.id)
    agents = AgentData.list_agents()

    socket
    |> assign(:agents, agents)
    |> assign(:selected_agent, refreshed_agent)
    |> assign(
      :selected_agent_directory_entry,
      AgentData.find_agent_directory_entry(agents, refreshed_agent.slug)
    )
    |> assign_agent_panel(refreshed_agent, opts)
  end

  def reload_selected_agent(socket, _opts), do: socket

  # ── Private: small helpers ────────────────────────────────────────

  # Re-read on reload so the confirm state never shows a stale list.
  defp assign_pending_delete_runtimes(socket, agent) do
    runtimes =
      if socket.assigns.pending_delete_slug == agent.slug,
        do: Federation.list_runtimes_to_revoke(agent),
        else: []

    assign(socket, :pending_delete_runtimes, runtimes)
  end

  defp pending_delete_slug(socket, selected_slug) do
    case socket.assigns[:pending_delete_slug] do
      ^selected_slug -> selected_slug
      _ -> nil
    end
  end

  defp save_config_with_avatar(socket, %Agent{} = agent, params, avatar_attrs) do
    previous_key = agent.avatar_storage_key

    attrs =
      agent
      |> AgentData.config_attrs_from_params(params)
      |> Map.merge(avatar_attrs)

    case agent |> Agent.changeset(attrs) |> Repo.update() do
      {:ok, updated_agent} ->
        # The row now points at the new key, so the old blob is
        # unreachable — delete it rather than leak it. This is the whole
        # reason stage 1 added `avatar_storage_key`.
        maybe_delete_superseded_avatar(previous_key, avatar_attrs)
        refresh_runtime_if_running(updated_agent)

        {:noreply,
         socket
         |> put_flash(:info, "Updated #{updated_agent.name}.")
         |> assign(:agents, AgentData.list_agents())
         |> assign(:selected_agent, updated_agent)
         |> assign_agent_panel(updated_agent,
           selected_file_key: socket.assigns.selected_file_key,
           memory_filters: socket.assigns.memory_filters,
           config_params: params
         )}

      {:error, %Ecto.Changeset{} = changeset} ->
        # Nothing committed, so the blob we just wrote is the orphan now.
        AgentAvatarUpload.delete_blob(avatar_attrs[:avatar_storage_key])

        {:noreply, reject_config_save(socket, agent, params, changeset_error_summary(changeset))}
    end
  end

  defp reject_config_save(socket, %Agent{} = agent, params, message) do
    socket
    |> assign(:config_form, AgentData.build_config_form(agent, params))
    |> put_flash(:error, message)
  end

  defp maybe_delete_superseded_avatar(previous_key, %{avatar_storage_key: new_key})
       when previous_key != new_key do
    AgentAvatarUpload.delete_blob(previous_key)
  end

  defp maybe_delete_superseded_avatar(_previous_key, _avatar_attrs), do: :ok

  defp refresh_runtime_if_running(%Agent{} = agent) do
    case AgentServer.whereis(agent.id) do
      pid when is_pid(pid) ->
        allow_runtime_sandbox(pid)
        _ = AgentServer.refresh(agent.id)
        :ok

      nil ->
        :ok
    end
  end

  defp allow_runtime_sandbox(pid) when is_pid(pid) do
    if sandbox_pool?() do
      case Sandbox.allow(Repo, self(), pid) do
        :ok -> :ok
        {:already, :owner} -> :ok
        {:already, :allowed} -> :ok
        _other -> :ok
      end
    else
      :ok
    end
  rescue
    _ -> :ok
  end

  defp sandbox_pool? do
    case Repo.config()[:pool] do
      Sandbox -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  defp agent_changed?(
         %{assigns: %{selected_agent: %Agent{} = current}},
         %Agent{} = selected_agent
       ),
       do: current.id != selected_agent.id

  defp agent_changed?(_socket, _selected_agent), do: true

  # ── Native-agent gates for the identity form (stage 6) ────────────

  defp save_config(socket, agent, params) do
    case AgentAvatarUpload.consume(socket, agent) do
      {:ok, avatar_attrs} -> save_config_with_avatar(socket, agent, params, avatar_attrs)
      {:error, message} -> {:noreply, reject_config_save(socket, agent, params, message)}
    end
  end

  # A native agent's identity, voice and runtime are the install's to change
  # (stage 6): only its owner or an admin may. The form is rendered read-only
  # for everyone else, but that is an affordance; this is the check.
  defp with_native_manager(socket, agent, fun) do
    if NativeAgents.managed?(agent) and
         not NativeAgents.can_manage?(socket.assigns.current_user_id, agent) do
      {:noreply, put_flash(socket, :error, NativeAgentEvents.refused_message())}
    else
      fun.()
    end
  end

  # External agents go through their own context (which keeps kind and
  # runtime_type pinned); every other kind takes the same changeset path as
  # the identity form.
  defp set_accepts_chat(socket, %Agent{kind: "external"} = agent, accepts_chat?) do
    agent
    |> ExternalAgents.update_external_agent(%{accepts_chat: accepts_chat?})
    |> accepts_chat_saved(socket)
  end

  defp set_accepts_chat(socket, %Agent{} = agent, accepts_chat?) do
    agent
    |> Agent.changeset(%{accepts_chat: accepts_chat?})
    |> Repo.update()
    |> accepts_chat_saved(socket)
  end

  defp accepts_chat_saved({:ok, %Agent{} = agent}, socket) do
    message =
      if agent.accepts_chat,
        do: "#{agent.name} answers chat messages.",
        else: "#{agent.name} no longer answers chat messages."

    {:noreply,
     socket
     |> put_flash(:info, message)
     |> reload_selected_agent(
       selected_file_key: socket.assigns.selected_file_key,
       memory_filters: socket.assigns.memory_filters,
       # The toggle is its own control, not a save: keep any unsaved edit in
       # the identity form instead of reverting it on the panel rebuild.
       config_params: (socket.assigns[:config_form] && socket.assigns.config_form.params) || %{}
     )}
  end

  defp accepts_chat_saved({:error, %Ecto.Changeset{} = changeset}, socket) do
    {:noreply, put_flash(socket, :error, changeset_error_summary(changeset))}
  end

  defp remove_avatar(socket, agent, _params) do
    previous_key = agent.avatar_storage_key

    case agent
         |> Agent.changeset(%{avatar_url: nil, avatar_storage_key: nil})
         |> Repo.update() do
      {:ok, updated_agent} ->
        # Only after the row no longer points at it. The reverse order can
        # delete the bytes and then fail to commit, leaving a live row
        # pointing at nothing.
        AgentAvatarUpload.delete_blob(previous_key)

        {:noreply,
         socket
         |> put_flash(:info, "Removed the avatar for #{updated_agent.name}.")
         |> assign(:agents, AgentData.list_agents())
         |> assign(:selected_agent, updated_agent)
         |> assign_agent_panel(updated_agent,
           selected_file_key: socket.assigns.selected_file_key,
           memory_filters: socket.assigns.memory_filters,
           # Remove is its own button, not a save. Carrying the current
           # params forward keeps any unsaved edit to name/model/etc. from
           # being silently reverted by the panel rebuild.
           config_params: socket.assigns.config_form.params
         )}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, put_flash(socket, :error, changeset_error_summary(changeset))}
    end
  end
end
