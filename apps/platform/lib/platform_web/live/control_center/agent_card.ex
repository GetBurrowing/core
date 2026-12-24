defmodule PlatformWeb.ControlCenter.AgentCard do
  @moduledoc """
  Function component for a single agent directory entry in the sidebar list.

  Native (install-managed) and federated agents share ONE row shape (task
  01a10322 stage 4, design canvas 01a10325-8f2d-7001-b858-b92639451ceb): a
  dot, the name, one meta line. The kind of agent lives in the meta line
  ("Claude Code on this server · <model>" / "Federated from <runtime>"), not
  in a pill, so the two read as equals.

  A tag appears only on an exception, and a row carries at most one
  contextual button (Log in, Restart or Start). The row's tap target (the
  link to the detail) excludes the button. What each state shows is derived
  in `PlatformWeb.ControlCenter.NativeStatus`.
  """
  use Phoenix.Component
  use PlatformWeb, :verified_routes

  alias Platform.Agents.Agent
  alias Platform.Agents.StartState
  alias PlatformWeb.AgentSignInPath
  alias PlatformWeb.ControlCenter.CharacterWays
  alias PlatformWeb.ControlCenter.NativeStatus

  attr :agent, :map, required: true
  attr :selected_slug, :string, default: nil
  # True when the viewer may Start / Stop / Restart / log in this agent
  # (`NativeAgents.can_manage?/2`). The server re-checks on every event; this
  # only decides whether the button is enabled.
  attr :can_manage?, :boolean, default: false
  # Task 01a285ef stage 3: what the viewer may do about a character agent
  # that has not answered yet (`%{can_connect?, noway?, admin?, only_way?}`,
  # see `ControlCenterLive.start_rows/1`), or nil. The row's state itself is
  # the entry's `:start_state` (`Platform.Agents.StartState.of/2`).
  attr :start, :map, default: nil

  def card(assigns) do
    start_state = assigns.agent[:start_state]

    assigns =
      assigns
      |> assign(:view, start_view(start_state) || NativeStatus.row(assigns.agent))
      |> assign(:meta, start_meta(start_state, assigns.start, assigns.agent))
      |> assign(:login_path, login_path(assigns.agent))
      |> assign(:start_state, start_state)

    ~H"""
    <article
      id={"agent-row-#{@agent.slug}"}
      data-row-state={@view.state}
      class={[
        "mb-3 flex items-center gap-2 rounded-2xl border px-3 py-3 transition-colors",
        @selected_slug == @agent.slug && "border-primary bg-primary/5 shadow-sm",
        @selected_slug != @agent.slug &&
          "border-edge bg-base-100 hover:border-primary/30 hover:bg-base-100/80"
      ]}
    >
      <.link
        patch={~p"/control/#{@agent.slug}"}
        class="flex min-w-0 flex-1 items-center gap-3 text-left"
      >
        <span
          aria-hidden="true"
          class={[
            "inline-block h-2 w-2 shrink-0 rounded-full",
            @view.running? && "bg-success",
            !@view.running? && "bg-base-content/25"
          ]}
        />
        <%!-- Line 1 is the name and the exception tag; line 2, the meta line,
             runs the full width under both, as the canvas draws it. --%>
        <span class="min-w-0 flex-1">
          <%!-- A start state's name and status wrap and never truncate;
               below sm the status drops under the name (task 01a285ef). --%>
          <span class={[
            "flex min-w-0 items-center gap-2",
            @start_state && "flex-col items-start gap-0 sm:flex-row sm:items-center sm:gap-2"
          ]}>
            <span class={[
              "min-w-0 text-sm font-semibold leading-5 text-base-content",
              if(@start_state, do: "break-words", else: "flex-1 truncate")
            ]}>
              {@agent.name}
            </span>
            <.status_tag :if={@view.tag} tag={@view.tag} />
          </span>
          <span
            class="block truncate text-xs leading-4 text-subtle"
            data-role="row-meta"
            title={@meta}
          >
            {@meta}
          </span>
          <%!-- Task 01a23366 stage 5: an agent connected with "No channels"
               reads as idle by choice, not broken. --%>
          <span
            :if={@agent[:channel_count] == 0}
            class="block text-xs leading-4 text-secondary"
            data-role="row-no-channels"
          >
            In no channels
          </span>
        </span>
      </.link>

      <.start_action
        :if={(@view.action == :start_state and @start) && @start.can_connect?}
        state={@start_state}
        start={@start}
        agent={@agent}
      />

      <.row_action
        :if={@view.action && @view.action != :start_state}
        view={@view}
        agent={@agent}
        can_manage?={@can_manage?}
        login_path={@login_path}
      />
    </article>
    """
  end

  @doc """
  The exception tag. Needs login is a warning FILL with black text (warning
  is never a text colour); Crashed pairs the error icon with the word;
  everything else is plain `base-content/60` text with no fill.
  """
  attr :tag, :any, required: true

  def status_tag(%{tag: {:warning, _}} = assigns) do
    ~H"""
    <span
      data-role="row-tag"
      class="shrink-0 whitespace-nowrap rounded-field bg-warning px-2 py-0.5 text-xs font-semibold text-warning-content"
    >
      {elem(@tag, 1)}
    </span>
    """
  end

  def status_tag(%{tag: {:error, _}} = assigns) do
    ~H"""
    <span
      data-role="row-tag"
      class="inline-flex shrink-0 items-center gap-1 whitespace-nowrap text-xs font-semibold text-base-content"
    >
      <span class="hero-exclamation-circle size-4 text-error" aria-hidden="true" />
      {elem(@tag, 1)}
    </span>
    """
  end

  def status_tag(assigns) do
    ~H"""
    <span data-role="row-tag" class="shrink-0 whitespace-nowrap text-xs font-medium text-base-content">
      {elem(@tag, 1)}
    </span>
    """
  end

  attr :view, :map, required: true
  attr :agent, :map, required: true
  attr :can_manage?, :boolean, required: true
  # Where Log in goes (`login_path/1`); only the :log_in action reads it.
  attr :login_path, :string, required: true

  defp row_action(%{view: %{action: :starting}} = assigns) do
    ~H"""
    <button
      type="button"
      data-role="row-action"
      class="btn btn-sm w-20 shrink-0"
      disabled
      aria-label={"#{@agent.name} is starting"}
    >
      <span class="loading loading-dots loading-xs" aria-hidden="true" />
    </button>
    """
  end

  # Log in opens where the sign-in actually happens. For Burrow that is
  # Connect your AI (`/setup/connect-ai`), the one screen that signs in with
  # a Claude Pro or Max plan; for any other Codex agent it is its own ChatGPT
  # sign-in page; for every other native agent it is the detail page, where the
  # login steps live (`PlatformWeb.AgentSignInPath`). It never links to the login
  # page the host reported: that page ends in a code meant to be typed back
  # into the CLI, which Burrow must not relay, so it would be a dead end.
  #
  # The button used to `patch` to Burrow's detail page for Burrow too. With
  # Burrow already the selected agent, that patch changed nothing on screen,
  # and the owner read the button as dead (legacypie, 2026-12-14; the same
  # lesson as `ReplyFailureRow.action_path/2` on 2026-11-11).
  defp row_action(%{view: %{action: :log_in}} = assigns) do
    ~H"""
    <.link
      :if={@can_manage?}
      navigate={@login_path}
      data-role="row-action"
      class="btn btn-primary btn-sm w-20 shrink-0"
    >
      Log in
    </.link>
    <button
      :if={!@can_manage?}
      type="button"
      data-role="row-action"
      class="btn btn-primary btn-sm w-20 shrink-0"
      disabled
    >
      Log in
    </button>
    """
  end

  defp row_action(%{view: %{action: :start}} = assigns) do
    ~H"""
    <button
      type="button"
      data-role="row-action"
      phx-click="native_start"
      phx-value-agent_id={@agent.agent.id}
      class="btn btn-primary btn-sm w-20 shrink-0"
      disabled={!@can_manage?}
    >
      Start
    </button>
    """
  end

  defp row_action(%{view: %{action: :restart}} = assigns) do
    ~H"""
    <button
      type="button"
      data-role="row-action"
      phx-click="native_restart"
      phx-value-agent_id={@agent.agent.id}
      class="btn btn-outline btn-sm w-20 shrink-0"
      disabled={!@can_manage?}
    >
      Restart
    </button>
    """
  end

  # A character agent before its first answer (task 01a285ef stage 3,
  # canvas 01a285f7 rev 4): "· Starting…", "· Didn't start" + Retry, "· Not
  # connected yet" + Connect. Never the green dot.
  defp start_view(state) do
    case StartState.row_label(state) do
      nil ->
        nil

      label ->
        %{state: state, tag: {:muted, "· " <> label}, action: :start_state, running?: false}
    end
  end

  # B-noway for a member owner: the line, on their row.
  defp start_meta(state, %{noway?: true, admin?: false}, entry) when state != nil,
    do: CharacterWays.noway_line(entry.name)

  defp start_meta(_state, _start, entry), do: NativeStatus.meta_line(entry)

  attr :state, :atom, required: true
  attr :start, :map, required: true
  attr :agent, :map, required: true

  defp start_action(%{start: %{noway?: true, admin?: true}} = assigns) do
    ~H"""
    <.link
      navigate={~p"/admin/agents-settings"}
      data-role="row-action"
      id={"agent-row-#{@agent.slug}-setup"}
      class="shrink-0 text-sm font-medium underline"
    >
      Set up how agents run
    </.link>
    """
  end

  defp start_action(%{start: %{noway?: true}} = assigns), do: ~H""

  defp start_action(%{state: :unconnected} = assigns) do
    ~H"""
    <.link
      patch={~p"/control/#{@agent.slug}?connect=1"}
      data-role="row-action"
      id={"agent-row-#{@agent.slug}-connect"}
      class="btn btn-primary btn-sm min-h-11 shrink-0"
    >
      Connect
    </.link>
    """
  end

  defp start_action(%{state: :startfail} = assigns) do
    ~H"""
    <button
      type="button"
      data-role="row-action"
      id={"agent-row-#{@agent.slug}-retry"}
      phx-click="agent_start_retry"
      phx-value-agent_id={@agent.agent.id}
      class="btn btn-primary btn-sm min-h-11 shrink-0"
    >
      Retry
    </button>
    """
  end

  defp start_action(assigns), do: ~H""

  defp login_path(entry) do
    case Map.get(entry, :agent) do
      %Agent{} = agent -> AgentSignInPath.sign_in_path(agent, Map.get(entry, :harness))
      _ -> ~p"/control/#{entry.slug}"
    end
  end
end
