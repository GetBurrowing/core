defmodule PlatformWeb.ChatLive.Partials.SpaceGoalPage do
  @moduledoc """
  The Goal pill's page in a space's settings (task 01a2cdeb-95e6 stage 4),
  inside `Partials.SpaceSheet.sections/1`: one body for the phone sheet and the
  desktop details panel, every id prefixed, because both can be in the DOM.
  `SpaceGoalHooks` owns the `@space_goal` it draws; `SpaceGoalForm` has the
  lines that depend on the clock.

  Function components, no state. What a person may not do is not drawn here
  and refused by `Platform.SpaceGoals`; this file decides neither.

  ## The form works without client code

  Every control is a real form field: the check-in choice is three radio
  buttons, the sliders are `<input type="range">`. The `SpaceGoal` hook only
  makes the sliders move in stops and say their value while the thumb moves. If
  its bundle does not load, the server still snaps and saves.

  ## Ids name the space

  Every id holds the space's id too. The panel stays open on Goal while the
  person moves to another space, and the browser keeps what a focused field
  holds when it is patched in place: with the same ids, text typed in one space
  could sit in the next one's form.

  ## Surfaces

  The sheet is base-100 and the panel base-200, so the box round the form and
  the fields in it swap the two. Text inputs are 16px on the phone: a smaller
  one makes iOS zoom the page.
  """

  use Phoenix.Component

  import PlatformWeb.AvatarComponents, only: [agent_avatar: 1]
  import PlatformWeb.Components.Sheet, only: [sheet: 1]

  alias Phoenix.LiveView.JS
  alias Platform.Chat
  alias Platform.Responsibilities.Handlers.AgentsGoalHeartbeat
  alias PlatformWeb.ChatLive.SpaceGoalForm

  # ── The Space page's row ──────────────────────────────────────────────

  @doc "The Goal row's trailing text: the goal, or what its absence means to this viewer."
  @spec row_preview(map()) :: String.t()
  def row_preview(%{goal: %{text: text}}) when is_binary(text), do: text
  def row_preview(%{goal: %{}}), do: "Private"
  def row_preview(%{can_edit?: true}), do: "Add a goal"
  def row_preview(_state), do: "No goal set"

  # ── The page ──────────────────────────────────────────────────────────

  attr(:surface, :atom, required: true, values: [:sheet, :panel])
  attr(:prefix, :string, required: true)
  attr(:state, :map, required: true, doc: "`SpaceGoalHooks`' `@space_goal`")
  attr(:kind, :string, required: true, doc: "the space's kind")
  attr(:name, :string, required: true, doc: "the space's name as this viewer sees it")
  attr(:real_name, :string, default: nil, doc: "the space's stored name, to mask in the preview")
  attr(:zone, :string, default: nil)

  @doc "The Goal page."
  def goal_page(assigns) do
    assigns =
      assigns
      |> assign(:now, DateTime.utc_now())
      |> assign(:goal, assigns.state.goal)
      |> assign(:form, assigns.state.form)
      |> assign(:place, if(assigns.kind == "channel", do: "channel", else: "conversation"))
      |> assign(:id, "#{assigns.prefix}-goal-#{assigns.state.space_id}")

    ~H"""
    <section
      id={@id}
      phx-hook="SpaceGoal"
      aria-label="Goal settings"
      class={[
        "relative flex flex-col pb-4",
        if(@surface == :sheet, do: "px-4 pt-1", else: "px-2 pt-1")
      ]}
      data-role={@prefix <> "-page"}
      data-page="goal"
    >
      <p
        :if={@state.cleared?}
        role="status"
        class="mb-2.5 flex flex-wrap items-center gap-2 text-sm text-subtle"
        data-role="space-goal-cleared"
      >
        <.pill>Check-ins stopped</.pill>
        The goal was cleared.
      </p>
      <%= cond do %>
        <% @goal && @goal.hidden -> %>
          <p class="text-sm text-subtle" data-role="space-goal-hidden">
            This space has a goal, but only people who are in the space can see it.
          </p>
        <% @goal -> %>
          {goal_body(assigns)}
        <% @form -> %>
          {goal_form(assigns)}
        <% @state.can_edit? -> %>
          <p class="mb-2.5 text-sm text-subtle" data-role="space-goal-empty">
            No goal in this {@place} yet. A goal gives one agent here an outcome to keep working toward, with regular check-ins.
          </p>
          <button
            type="button"
            phx-click="space_goal_new"
            class={["btn btn-primary self-start", button_size(@surface)]}
            data-role="space-goal-new"
          >
            Set a goal for this {@place}
          </button>
        <% true -> %>
          <p class="text-sm text-base-content" data-role="space-goal-none">No goal set</p>
          <.who_can state={@state} />
      <% end %>
      <.message :if={is_nil(@form)} at={:form} state={@state} />
    </section>
    """
  end

  defp goal_body(assigns) do
    ~H"""
    <.leader_line surface={@surface} state={@state} />
    <p
      class="text-base text-base-content wrap-anywhere"
      data-role="space-goal-text"
    >
      {@goal.text}
      <span
        :if={tail = SpaceGoalForm.tail(@goal)}
        class="text-sm text-subtle"
        data-role="space-goal-tail"
      >
        {tail}
      </span>
    </p>
    <p
      :if={@state.measurement}
      class={[
        "mt-0.5 text-sm",
        if(@state.measurement.missing?, do: "text-error", else: "text-subtle")
      ]}
      data-role="space-goal-measurement"
    >
      {AgentsGoalHeartbeat.format_measurement(@state.measurement)}
    </p>
    <.claimed :if={@goal.state == :claimed} by={@state.claimed_by} />
    {@form && goal_form(assigns)}
    <dl class="mt-3 grid grid-cols-[auto_minmax(0,1fr)] gap-x-3.5 gap-y-1.5 text-sm">
      <dt class="text-subtle">Next check-in</dt>
      <dd class="min-w-0 text-base-content" data-role="space-goal-next">
        {SpaceGoalForm.cadence_words(@goal, @zone, @now)} ·
        <span class="font-semibold">{@goal.priority_label}</span>
        <span class="text-subtle">
          <span class="sr-only">priority,</span> {@goal.priority}<span class="sr-only"> of 100</span>
        </span>
        <span :if={line = next_text(assigns, stored_draft(@goal))} class="block text-subtle">
          {line}
        </span>
      </dd>
      <dt class="text-subtle">Last check-in</dt>
      <dd class="min-w-0 text-base-content" data-role="space-goal-last">
        {if @goal.last_check_at,
          do: SpaceGoalForm.moment(@goal.last_check_at, @zone, @now),
          else: "Not yet"}
        <blockquote class="mt-1 border-l-[3px] border-edge pl-2.5 wrap-anywhere">
          <%= if @state.next do %>
            <span :if={@goal.leader} class="text-subtle">{@goal.leader.name}:</span>
            Next: {Chat.plain_mentions(@state.next)}
          <% else %>
            <span class="text-subtle">No Next line yet</span>
          <% end %>
        </blockquote>
      </dd>
      <dt class="text-subtle">Set by</dt>
      <dd class="min-w-0 text-base-content" data-role="space-goal-set-by">
        <.person person={@goal.set_by} at={@goal.set_at} zone={@zone} now={@now} />
        <span
          :if={named?(@goal.changed_by)}
          class="block text-subtle"
          data-role="space-goal-changed-by"
        >
          Last changed by
          <.person person={@goal.changed_by} at={@goal.changed_at} zone={@zone} now={@now} />
        </span>
      </dd>
    </dl>
    <%= if @state.can_edit? do %>
      <div class="mt-3.5 flex flex-wrap items-center justify-between gap-2">
        <button
          type="button"
          phx-click={JS.push("space_goal_check_in", value: %{space_id: @state.space_id})}
          disabled={@state.checking? or not is_nil(@goal.paused_reason) or @goal.state == :claimed}
          class={["btn border-edge bg-base-100", button_size(@surface)]}
          data-role="space-goal-check-in"
        >
          {if @state.checking?, do: "Checking in…", else: "Check in now"}
        </button>
        <button
          type="button"
          phx-click="space_goal_clear_ask"
          class={["btn btn-outline btn-error", button_size(@surface)]}
          data-role="space-goal-clear"
        >
          Clear goal
        </button>
      </div>
      <.message at={:check_in} state={@state} />
      {agent_message(assigns)}
    <% else %>
      <.who_can state={@state} />
    <% end %>
    """
  end

  # ── Leader and state ──────────────────────────────────────────────────

  attr(:surface, :atom, required: true)
  attr(:state, :map, required: true)

  defp leader_line(assigns) do
    assigns = assign(assigns, goal: assigns.state.goal, reason: assigns.state.goal.paused_reason)

    ~H"""
    <div class="mb-2 flex flex-wrap items-center gap-x-2 gap-y-1" data-role="space-goal-leader">
      <%= if @reason in [:none, :archived, :left] do %>
        <.pill tone={:error}>No leader · paused</.pill>
      <% else %>
        <.agent_avatar
          name={@goal.leader.name}
          avatar_url={@goal.leader.avatar_url}
          size="xs"
          class="ring-2 ring-primary"
          title={"#{@goal.leader.name} leads"}
        />
        <span class="text-sm text-subtle">{@goal.leader.name} leads</span>
        <.pill :if={@reason} tone={:error}>Paused</.pill>
      <% end %>
      <span :if={@reason} class="text-sm text-subtle" data-role="space-goal-paused">
        {paused_words(@reason, @goal.leader && @goal.leader.name, @state.can_edit?)}
      </span>
    </div>
    """
  end

  @doc "Why a goal is paused, for someone who can or can't change it."
  @spec paused_words(atom(), String.t() | nil, boolean()) :: String.t()
  def paused_words(:none, _name, true), do: "Pick a leader to resume check-ins."
  def paused_words(:archived, name, true), do: "#{name} was archived. " <> pick_new()
  def paused_words(:left, name, true), do: "#{name} left this space. " <> pick_new()
  def paused_words(:none, _name, false), do: "Check-ins resume when someone picks a leader."

  def paused_words(:archived, name, false),
    do: "#{name} was archived. Check-ins resume when someone picks a new leader."

  def paused_words(:left, name, false),
    do: "#{name} left this space. Check-ins resume when someone picks a new leader."

  def paused_words(:agent_paused, name, _),
    do: "#{name} is paused. Check-ins resume when it is active again."

  def paused_words(:cannot_receive, name, _),
    do: "#{name} can't receive check-ins. They resume when it can, or with another leader."

  def paused_words(:agents_off, _name, _),
    do: "Agents are turned off in this space. Check-ins resume when they are on again."

  def paused_words(:leader_silenced, name, _),
    do: "#{name} is silenced in this space. Check-ins resume when it may speak again."

  def paused_words(:space_archived, _name, _), do: "This space is archived."

  defp pick_new, do: "Pick a new leader to resume check-ins."

  attr(:by, :string, required: true, doc: "the module's name, or nil")

  # Why the rhythm and the priority can't be changed here.
  defp claimed(assigns) do
    ~H"""
    <p
      class="mt-2 flex items-start gap-2 text-sm text-base-content"
      data-role="space-goal-claimed"
    >
      <span class="hero-information-circle mt-0.5 size-4 shrink-0 text-info" aria-hidden="true">
      </span>
      <span>{claimed_words(@by)}</span>
    </p>
    """
  end

  defp claimed_words(nil), do: "Check-ins for this space are run by a module of this install."
  defp claimed_words(name), do: "Check-ins for this space are run by the #{name} module."

  attr(:state, :map, required: true)

  # Who could, for somebody who can't: true under both install settings.
  defp who_can(assigns) do
    ~H"""
    <p class="mt-2 text-sm text-subtle" data-role="space-goal-who">
      {who_words(@state)}
    </p>
    """
  end

  defp who_words(%{archived?: true}), do: "This space is archived, so its goal can't change."

  defp who_words(%{who_can_set: "everyone"}),
    do: "Members of this install who are in this space can set and change its goal."

  defp who_words(_state),
    do: "Only admins of this install who are in this space can set and change its goal."

  # The next check-in of a draft, or nil where a module decides it.
  defp next_text(%{goal: %{state: :claimed}}, _draft), do: nil

  defp next_text(%{goal: goal} = assigns, draft) do
    stored = goal && goal.leader && goal.leader.agent_id

    if draft.mode != :off and goal != nil and stored == draft.leader and goal.paused_reason != nil,
      do: "Check-ins are paused.",
      else:
        SpaceGoalForm.next_line(
          draft,
          goal,
          leader_name(assigns.state, draft.leader),
          assigns.zone,
          assigns.now
        )
  end

  # What is stored, whoever leads now: a reader has no leader list to draw on.
  defp stored_draft(goal) do
    gone? = goal.paused_reason in [:none, :archived, :left]

    %{
      mode: goal.mode,
      minutes: goal.every_minutes,
      hour_utc: goal.at_hour_utc,
      leader: if(gone?, do: "", else: goal.leader.agent_id)
    }
  end

  defp leader_name(_state, ""), do: nil
  defp leader_name(%{goal: %{leader: %{agent_id: id, name: name}}}, id), do: name

  defp leader_name(state, id) do
    Enum.find_value(state.leaders.options, "the leader", &if(&1.agent_id == id, do: &1.name))
  end

  # ── The form ──────────────────────────────────────────────────────────

  defp goal_form(assigns) do
    fresh? = is_nil(assigns.goal)
    dialog? = assigns[:dialog?] == true

    # A box only where the page shows the goal above it. The fields contrast
    # with what is behind them: the surface, or the box, which is its opposite.
    boxed? = not fresh? and not dialog?
    behind = if boxed? == (assigns.surface == :sheet), do: "base-200", else: "base-100"

    assigns =
      assigns
      |> assign(:fresh?, fresh?)
      |> assign(:dialog?, dialog?)
      |> assign(:boxed?, boxed?)
      |> assign(:draft, assigns.form.draft)
      |> assign(:off?, assigns.goal != nil and assigns.goal.state == :claimed)
      |> assign(:field, [
        "w-full text-base lg:text-sm focus:outline-focus-ring focus:border-focus-ring",
        # A locked leader is still something to read.
        "disabled:border-edge disabled:text-base-content disabled:opacity-100",
        if(behind == "base-100", do: "bg-base-200", else: "bg-base-100")
      ])

    ~H"""
    <form
      id={@id <> "-form"}
      phx-submit="space_goal_save"
      phx-change="space_goal_change"
      class={[
        "flex flex-col gap-4",
        @boxed? && "mt-3 rounded-box border border-edge p-3",
        @boxed? && if(@surface == :sheet, do: "bg-base-200", else: "bg-base-100")
      ]}
      data-role="space-goal-form"
    >
      <input type="hidden" name="goal[space_id]" value={@state.space_id} />
      <h3 :if={!@dialog?} class="text-sm font-semibold text-base-content">Goal settings</h3>

      <div>
        <.label for={@id <> "-text"}>Goal</.label>
        <input
          type="text"
          id={@id <> "-text"}
          name="goal[text]"
          value={@draft.text}
          maxlength="500"
          autocomplete="off"
          placeholder="Close backlog items"
          phx-debounce="300"
          phx-mounted={(@fresh? or @dialog?) && JS.focus()}
          aria-invalid={error?(@state, :text) && "true"}
          aria-describedby={error?(@state, :text) && @id <> "-text-error"}
          class={["input", @field, touch(@surface), error?(@state, :text) && "input-error"]}
        />
        <.field_error id={@id <> "-text-error"} at={:text} state={@state} />
      </div>

      <div>
        <.label for={@id <> "-leader"}>Leader</.label>
        <select
          id={@id <> "-leader"}
          name="goal[leader]"
          disabled={@state.leaders.locked? or @state.leaders.options == []}
          aria-invalid={error?(@state, :leader) && "true"}
          aria-describedby={
            [error?(@state, :leader) && @id <> "-leader-error", @id <> "-leader-help"]
            |> Enum.filter(& &1)
            |> Enum.join(" ")
          }
          class={["select", @field, touch(@surface), error?(@state, :leader) && "select-error"]}
        >
          <option :if={@draft.leader == ""} value="" selected>Choose an agent…</option>
          <option
            :for={agent <- @state.leaders.options}
            value={agent.agent_id}
            selected={agent.agent_id == @draft.leader}
            disabled={agent.unavailable != nil}
          >
            {agent.name}{unavailable(agent.unavailable)}
          </option>
        </select>
        <.field_error id={@id <> "-leader-error"} at={:leader} state={@state} />
        <.help id={@id <> "-leader-help"}>{leader_help(@state.leaders)}</.help>
      </div>

      <fieldset disabled={@off?}>
        <legend class="mb-1 text-sm font-semibold text-base-content" id={@id <> "-mode"}>
          Check progress
        </legend>
        <div class="flex flex-wrap gap-1.5">
          <%!-- The tint is opaque: a see-through one over the sheet's base-200 box fails AA. --%>
          <label
            :for={
              {value, label} <- [
                every: "On a rhythm",
                daily: "At set times instead",
                off: "Off"
              ]
            }
            class={[
              "relative inline-flex cursor-pointer items-center rounded-full border border-edge bg-base-100 px-3 text-sm text-base-content",
              "has-checked:border-primary has-checked:font-semibold has-checked:text-primary",
              "has-checked:bg-[color-mix(in_srgb,var(--color-primary)_10%,var(--color-base-100))]",
              "has-focus-visible:ring-2 has-focus-visible:ring-focus-ring has-disabled:cursor-not-allowed has-disabled:opacity-60",
              if(@surface == :sheet, do: "min-h-11", else: "min-h-8")
            ]}
          >
            <input
              type="radio"
              name="goal[mode]"
              value={value}
              checked={@draft.mode == value}
              class="absolute inset-0 cursor-pointer opacity-0"
              data-role="space-goal-mode"
            />
            {label}
          </label>
        </div>

        <.slider
          :if={@draft.mode == :every}
          id={@id <> "-cadence"}
          name="goal[cadence]"
          max={SpaceGoalForm.track_max()}
          at={SpaceGoalForm.position(@draft.minutes)}
          words={cadence(@draft.minutes).words}
          hint={cadence(@draft.minutes).hint}
          stops={SpaceGoalForm.cadence_stops()}
          ticks={SpaceGoalForm.ticks()}
          labelledby={@id <> "-mode"}
          disabled={@off?}
        />

        <div :if={@draft.mode == :daily} class="mt-2.5 flex flex-wrap items-center gap-2 text-sm">
          <label for={@id <> "-hour"} class="text-base-content">Once a day at</label>
          <select
            id={@id <> "-hour"}
            name="goal[hour]"
            class={["select", @field, touch(@surface), "!w-auto"]}
            aria-describedby={@id <> "-hour-zone"}
          >
            <option
              :for={{label, hour} <- SpaceGoalForm.hour_options(@zone, @now)}
              value={hour}
              selected={hour == @draft.hour_utc}
            >
              {label}
            </option>
          </select>
          <span class="text-subtle" id={@id <> "-hour-zone"}>in your time zone</span>
        </div>

        <.help :if={line = next_text(assigns, @draft)} role="space-goal-preview-line">{line}</.help>
      </fieldset>

      <div>
        <.label for={@id <> "-priority"}>Priority</.label>
        <.slider
          id={@id <> "-priority"}
          name="goal[priority]"
          min={1}
          max={100}
          at={@draft.priority}
          words={band(@draft.priority)}
          number={@draft.priority}
          bands={SpaceGoalForm.priority_bands()}
          ticks={[{0, "Very low"}, {500, "Normal"}, {1000, "Very high"}]}
          disabled={@off?}
        />
        <.help>When an agent has more than one goal due, the higher one goes first.</.help>
      </div>

      {project_field(assigns)}

      <div :if={!@dialog?}>
        <div class="flex flex-wrap items-center gap-2">
          <button type="submit" class={["btn btn-primary", button_size(@surface)]}>
            {if @fresh?, do: "Save goal", else: "Save changes"}
          </button>
          <button
            type="button"
            phx-click="space_goal_reset"
            class={["btn border-edge bg-base-100", button_size(@surface)]}
            data-role="space-goal-reset"
          >
            {if @fresh?, do: "Cancel", else: "Undo changes"}
          </button>
          <span
            :if={SpaceGoalForm.dirty?(@form)}
            class="text-sm text-subtle"
            data-role="space-goal-dirty"
          >
            Unsaved changes
          </span>
        </div>
        <.message at={:form} state={@state} />
      </div>
    </form>
    """
  end

  defp project_field(assigns) do
    assigns =
      assign(assigns,
        hidden?: assigns.goal != nil and assigns.goal.project_hidden,
        locked?: assigns.state.projects.locked?
      )

    ~H"""
    <div>
      <.label for={@id <> "-project"}>Project</.label>
      <select
        id={@id <> "-project"}
        name="goal[project]"
        disabled={@hidden? or @locked?}
        aria-invalid={error?(@state, :project) && "true"}
        aria-describedby={error?(@state, :project) && @id <> "-project-error"}
        class={["select", @field, touch(@surface), error?(@state, :project) && "select-error"]}
      >
        <option :if={!@hidden?} value="" selected={@draft.project == ""}>All projects</option>
        <option
          :for={project <- @state.projects.options}
          value={project.project_id}
          selected={project.project_id == @draft.project}
        >
          {project.name}
        </option>
        <option
          :if={@state.projects.unlisted}
          value={elem(@state.projects.unlisted, 1)}
          selected={@hidden? or elem(@state.projects.unlisted, 1) == @draft.project}
        >
          {elem(@state.projects.unlisted, 0) || "Unavailable project"}
        </option>
      </select>
      <.field_error id={@id <> "-project-error"} at={:project} state={@state} />
      <.help :if={@hidden?}>
        This goal counts a project you can't see. Saving leaves it as it is.
      </.help>
      <.help :if={@locked? and not @hidden?}>This channel always counts its own project.</.help>
    </div>
    """
  end

  defp leader_help(%{options: []}), do: "No agents in this space yet. Add one first."

  defp leader_help(%{locked?: true}),
    do: "Locked: in a one-to-one DM, the agent you are talking to leads the goal."

  defp leader_help(_leaders),
    do: "Only agents in this space. The leader is the one who gets the check-ins."

  defp unavailable(nil), do: nil
  defp unavailable(:agent_paused), do: " (paused)"
  defp unavailable(:cannot_receive), do: " (can't receive check-ins)"

  defp cadence(minutes) do
    at = SpaceGoalForm.position(minutes)
    Enum.find(SpaceGoalForm.cadence_stops(), &(&1.at == at))
  end

  defp band(priority), do: Platform.SpaceGoals.priority_label(priority)

  # ── The slider ────────────────────────────────────────────────────────

  attr(:id, :string, required: true)
  attr(:name, :string, required: true)
  attr(:min, :integer, default: 0)
  attr(:max, :integer, required: true)
  attr(:at, :integer, required: true)
  attr(:words, :string, required: true)
  attr(:number, :integer, default: nil)
  attr(:hint, :string, default: nil)
  attr(:stops, :list, default: nil)
  attr(:bands, :list, default: nil)
  attr(:ticks, :list, required: true, doc: "`{thousandths of the track, text}`")
  attr(:labelledby, :string, default: nil)
  attr(:disabled, :boolean, default: false)

  # `data-at` is the server's value: the browser keeps the `value` of a field
  # that has focus, so the client reads from here what was accepted.
  defp slider(assigns) do
    assigns = assign(assigns, :last, length(assigns.ticks) - 1)

    ~H"""
    <div
      class="goal-slider mt-1.5"
      data-goal-slider
      data-at={@at}
      data-stops={@stops && Jason.encode!(@stops)}
      data-bands={@bands && Jason.encode!(@bands)}
    >
      <p class="flex items-baseline gap-2">
        <span class="text-lg font-semibold text-base-content" data-goal-words>{@words}</span>
        <span :if={@number} class="text-sm text-subtle">
          <span data-goal-number>{@number}</span> of 100
        </span>
      </p>
      <input
        type="range"
        id={@id}
        name={@name}
        min={@min}
        max={@max}
        step="1"
        value={@at}
        disabled={@disabled}
        phx-debounce="150"
        aria-labelledby={@labelledby}
        aria-valuetext={if @number, do: "#{@words}, #{@number}", else: @words}
      />
      <div class="goal-slider-ticks" aria-hidden="true">
        <span
          :for={{{at, text}, index} <- Enum.with_index(@ticks)}
          style={"left: #{at / 10}%"}
          data-place={tick_place(index, @last)}
        >
          {text}
        </span>
      </div>
      <p :if={@hint} class="mt-1 text-sm text-subtle" data-goal-hint>{@hint}</p>
    </div>
    """
  end

  # The last three cadence labels stand close: the earlier two end at their mark.
  defp tick_place(0, _last), do: "first"
  defp tick_place(last, last), do: "last"
  defp tick_place(index, last) when last > 2 and index >= last - 2, do: "before"
  defp tick_place(_index, _last), do: nil

  # ── What the leader gets ──────────────────────────────────────────────

  defp agent_message(assigns) do
    ~H"""
    <div class="mt-3">
      <button
        type="button"
        phx-click="space_goal_preview"
        aria-expanded={to_string(@state.preview != nil)}
        aria-controls={@id <> "-agent-message"}
        class={[
          "inline-flex items-center rounded-field text-left text-sm text-primary underline focus-visible-ring",
          if(@surface == :sheet, do: "min-h-11", else: "min-h-8")
        ]}
        data-role="space-goal-preview"
      >
        See what {preview_leader(@goal)} gets at a check-in
      </button>
      <div
        id={@id <> "-agent-message"}
        hidden={is_nil(@state.preview)}
        class={[
          "mt-1 whitespace-pre-wrap rounded-box border border-dashed border-edge p-3 text-sm text-base-content wrap-anywhere",
          if(@surface == :sheet, do: "bg-base-200", else: "bg-base-100")
        ]}
        data-role="space-goal-agent-message"
        phx-no-format
      >{@state.preview && mask(@state.preview, @real_name, @name)}</div>
    </div>
    """
  end

  defp preview_leader(%{leader: %{name: name}, paused_reason: reason})
       when reason not in [:archived, :left],
       do: name

  defp preview_leader(_goal), do: "the leader"

  # The check-in names the space. Where this viewer sees a mask, so does this.
  defp mask(text, real, shown) when is_binary(real) and real != "" do
    shown = String.replace_prefix(shown, "#", "")
    if shown == real, do: text, else: String.replace(text, real, shown)
  end

  defp mask(text, _real, _shown), do: text

  # ── The edit dialog ───────────────────────────────────────────────────

  attr(:state, :map, required: true, doc: "`SpaceGoalHooks.admin_state/4`")
  attr(:name, :string, required: true)
  attr(:zone, :string, default: nil)

  @doc """
  The page's form in a dialog, for the admin page. Its buttons stand below the
  scrolling part, and so does a message about a field: the field it is about may
  be out of sight.
  """
  def edit_dialog(assigns) do
    assigns =
      assigns
      |> assign(now: DateTime.utc_now(), goal: assigns.state.goal, form: assigns.state.form)
      |> assign(surface: :sheet, dialog?: true, id: "space-goal-edit-#{assigns.state.space_id}")

    ~H"""
    <.sheet id="space-goal-edit" open placement={:bottom} on_close="space_goal_edit_close">
      <:title>Edit goal</:title>
      <section id={@id} phx-hook="SpaceGoal" aria-label="Goal settings">
        <p class="mb-4 text-sm text-subtle wrap-anywhere" data-role="space-goal-edit-space">
          {@name}
        </p>
        <div :if={@goal.state == :claimed} class="mb-4">
          <.claimed by={@state.claimed_by} />
        </div>
        {goal_form(assigns)}
      </section>
      <:actions>
        <div class="flex min-w-0 flex-1 flex-wrap items-center justify-end gap-2">
          <p
            :if={@state.error}
            role={elem(@state.error, 0) == :form && "alert"}
            class="basis-full text-sm text-error"
            data-role="space-goal-edit-error"
          >
            {elem(@state.error, 1)}
          </p>
          <button
            type="button"
            phx-click="space_goal_edit_close"
            class="btn border-edge bg-base-100 min-h-11 lg:min-h-9"
          >
            Cancel
          </button>
          <button
            type="submit"
            form={@id <> "-form"}
            phx-disable-with="Saving…"
            class="btn btn-primary min-h-11 lg:min-h-9"
            data-role="space-goal-edit-save"
          >
            Save
          </button>
        </div>
      </:actions>
    </.sheet>
    """
  end

  # ── The clear dialog ──────────────────────────────────────────────────

  attr(:state, :map, required: true)
  attr(:name, :string, required: true)
  attr(:then_focus, :string, default: nil, doc: "what takes focus once the goal is gone")

  @doc """
  The one confirmation, rendered once at the page's root for both surfaces: a
  bottom sheet on a phone, a centred card on a desktop. The admin page has it
  too, where a hidden goal is named by its space alone.
  """
  def clear_dialog(assigns) do
    ~H"""
    <.sheet
      :if={@state.clearing? and @state.goal}
      id="space-goal-clear"
      open
      placement={:bottom}
      on_close="space_goal_clear_cancel"
      class="space-goal-clear"
    >
      <:title>Clear this goal?</:title>
      <p class="text-sm text-subtle wrap-anywhere" data-role="space-goal-clear-text">
        {clear_subject(@state.goal)} in {@name}. {clear_effect(@state.goal)} Messages in the space stay.
      </p>
      <:actions>
        <button
          type="button"
          phx-click="space_goal_clear_cancel"
          class="btn border-edge bg-base-100 min-h-11 lg:min-h-9"
        >
          Cancel
        </button>
        <button
          type="button"
          phx-click={clear(@state.space_id, @then_focus)}
          class="btn btn-outline btn-error min-h-11 lg:min-h-9"
          data-role="space-goal-clear-confirm"
        >
          Clear goal
        </button>
      </:actions>
    </.sheet>
    """
  end

  defp clear(space_id, nil), do: JS.push("space_goal_clear", value: %{space_id: space_id})
  defp clear(space_id, focus), do: space_id |> clear(nil) |> JS.focus(to: focus)

  defp clear_subject(%{text: text}) when is_binary(text), do: "“#{text}”"
  defp clear_subject(_goal), do: "The goal"

  defp clear_effect(%{paused_reason: nil, mode: mode, leader: %{name: name}}) when mode != :off,
    do: "#{name} stops getting check-ins for it at once."

  defp clear_effect(%{paused_reason: nil}), do: "Its check-ins are already off."
  defp clear_effect(_goal), do: "Its check-ins are already paused."

  # ── Small parts ───────────────────────────────────────────────────────

  @doc "Who set or changed a goal, and when."
  attr(:person, :any, required: true)
  attr(:at, :any, required: true)
  attr(:zone, :any, required: true)
  attr(:now, :any, required: true)
  attr(:stacked, :boolean, default: false, doc: "the date on a line of its own")

  def person(assigns) do
    ~H"""
    <%= if named?(@person) do %>
      {@person.name}
      <.pill :if={@person.type == "agent"}>agent</.pill>
      <span :if={@at && !@stacked}>· {SpaceGoalForm.moment(@at, @zone, @now)}</span>
      <span :if={@at && @stacked} class="block text-subtle">
        {SpaceGoalForm.moment(@at, @zone, @now)}
      </span>
    <% else %>
      <span class="text-subtle">Not recorded</span>
    <% end %>
    """
  end

  defp named?(%{name: name}) when is_binary(name), do: true
  defp named?(_person), do: false

  @doc "A state in words; the colour only repeats them."
  attr(:tone, :atom, default: :neutral, values: [:neutral, :success, :warning, :error, :info])
  slot(:inner_block, required: true)

  def pill(assigns) do
    ~H"""
    <span class={[
      "inline-flex items-center whitespace-nowrap rounded-full border px-2 text-xs leading-5",
      tone(@tone)
    ]}>
      {render_slot(@inner_block)}
    </span>
    """
  end

  defp tone(:success), do: "border-success text-success"
  defp tone(:warning), do: "border-warning text-warning"
  defp tone(:error), do: "border-error text-error"
  defp tone(:info), do: "border-info text-info"
  defp tone(:neutral), do: "border-edge text-subtle"

  attr(:for, :string, required: true)
  slot(:inner_block, required: true)

  defp label(assigns) do
    ~H"""
    <label for={@for} class="mb-1 block text-sm font-semibold text-base-content">
      {render_slot(@inner_block)}
    </label>
    """
  end

  attr(:id, :string, default: nil)
  attr(:role, :string, default: nil)
  slot(:inner_block, required: true)

  defp help(assigns) do
    ~H"""
    <p id={@id} class="mt-1 text-sm text-subtle" data-role={@role}>{render_slot(@inner_block)}</p>
    """
  end

  attr(:id, :string, required: true)
  attr(:at, :atom, required: true)
  attr(:state, :map, required: true)

  defp field_error(assigns) do
    ~H"""
    <p
      :if={error?(@state, @at)}
      id={@id}
      role="alert"
      class="mt-1 text-sm text-error"
      data-role="space-goal-error"
      data-field={@at}
    >
      {elem(@state.error, 1)}
    </p>
    """
  end

  defp error?(%{error: {at, _text}}, at), do: true
  defp error?(_state, _at), do: false

  attr(:at, :atom, required: true)
  attr(:state, :map, required: true)

  # What an action did, or why it did nothing. In the page and not a toast: a
  # toast is drawn under the open sheet.
  defp message(assigns) do
    ~H"""
    <p
      :if={error?(@state, @at)}
      role="alert"
      class="mt-2 text-sm text-error"
      data-role="space-goal-error"
      data-field={@at}
    >
      {elem(@state.error, 1)}
    </p>
    <p
      :if={notice?(@state, @at)}
      role="status"
      class="mt-2 text-sm text-base-content"
      data-role="space-goal-notice"
    >
      {elem(@state.notice, 1)}
    </p>
    """
  end

  defp notice?(%{notice: {at, _text}}, at), do: true
  defp notice?(_state, _at), do: false

  defp button_size(:sheet), do: "min-h-11"
  defp button_size(:panel), do: "btn-sm min-h-9"

  defp touch(:sheet), do: "h-11"
  defp touch(:panel), do: "h-9"
end
