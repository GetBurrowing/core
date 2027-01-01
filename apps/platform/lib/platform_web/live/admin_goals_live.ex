defmodule PlatformWeb.AdminGoalsLive do
  @moduledoc """
  `/admin/goals` (task 01a2cdeb-95e6 stage 5): every goal on this install, so
  that one nobody needs any more does not keep prodding an agent, and the switch
  for which people may set goals. Backed by `Platform.SpaceGoals.list_all/2` and
  `Platform.SpaceGoals.Policy`.

  ## Authorization

  The route is in the `:admin` live_session (ModuleGate), which also admits org
  admins. This page is for install admins: `mount/3` and every event ask
  `Platform.Tenancy.root_admin?/1` again and send anyone else away, and
  `Platform.SpaceGoals` and the policy decide once more on each write, which
  goes through the `admin: true` entry point. Nothing here adds the admin to a
  space.

  ## Private goals

  A goal that is hidden from this admin arrives without its text and "Next:"
  line, so neither can reach the page, a filter or a log. Its row offers Clear
  and nothing else, and the dialog names the space. One that becomes hidden
  while its Edit dialog is open closes the dialog.

  ## The form

  Edit draws the form of the Goal pill (`SpaceGoalPage.edit_dialog/1`) from the
  same state (`SpaceGoalHooks.admin_state/4`); there is no second form.
  """

  use PlatformWeb, :live_view

  import PlatformWeb.ChatLive.Partials.SpaceGoalPage,
    only: [clear_dialog: 1, edit_dialog: 1, paused_words: 3, person: 1, pill: 1]

  alias Platform.Chat
  alias Platform.Extensions
  alias Platform.SpaceGoals
  alias Platform.SpaceGoals.Policy
  alias Platform.Tenancy
  alias PlatformWeb.ChatLive.SpaceGoalForm
  alias PlatformWeb.ChatLive.SpaceGoalHooks

  @no_filter %{leader: "", state: "", sort: "leader"}

  # Nobody is there to get the check-ins, whatever name the goal still carries.
  @gone [:none, :archived, :left]

  @states [
    {"active", "Active"},
    {"quiet", "Quiet"},
    {"no_leader", "No leader · paused"},
    {"paused", "Paused"},
    {"off", "Check-ins off"},
    {"claimed", "Run by a module"}
  ]

  @sorts [
    {"leader", "Sort: leader, then priority"},
    {"waiting", "Sort: longest since a check-in"},
    {"priority", "Sort: priority"}
  ]

  @impl true
  def mount(_params, _session, socket) do
    if root?(socket) do
      if connected?(socket), do: SpaceGoals.subscribe()

      {:ok,
       socket
       |> assign(:page_title, "Goals")
       |> assign(:zone, SpaceGoalForm.time_zone(get_connect_params(socket)))
       |> assign(:filter, @no_filter)
       |> assign(:editing, nil)
       |> assign(:clearing, nil)
       |> assign(:policy_error, nil)
       |> assign(:who_can_set, Policy.get())
       |> load()}
    else
      {:ok, turn_away(socket)}
    end
  end

  @impl true
  def handle_event(event, params, socket) do
    if root?(socket),
      do: {:noreply, event(event, params, socket)},
      else: {:noreply, turn_away(socket)}
  end

  @impl true
  def handle_info({:space_goal_changed, _}, socket), do: {:noreply, load(socket)}

  def handle_info(:space_goal_policy_changed, socket),
    do: {:noreply, assign(socket, :who_can_set, Policy.get())}

  # A stray message (a shell broadcast, a late reply) must not crash an
  # admin page.
  def handle_info(_message, socket), do: {:noreply, socket}

  # ── Events ────────────────────────────────────────────────────────────

  defp event("filter", %{"filter" => %{} = params}, socket) do
    filter = socket.assigns.filter

    assign(socket, :filter, %{
      leader: one_of(params["leader"], leader_values(socket.assigns.goals), filter.leader),
      state: one_of(params["state"], ["" | keys(@states)], filter.state),
      sort: one_of(params["sort"], keys(@sorts), filter.sort)
    })
  end

  defp event("show_all", _params, socket),
    do: assign(socket, :filter, %{socket.assigns.filter | leader: "", state: ""})

  defp event("space_goal_edit", %{"space_id" => id}, socket) do
    case find(socket, id) do
      %{goal: %{hidden: false}} ->
        assign(socket, :editing, SpaceGoalHooks.admin_state(viewer(socket), id, zone(socket)))

      _ ->
        socket
    end
  end

  defp event("space_goal_edit_close", _params, socket), do: assign(socket, :editing, nil)

  defp event("space_goal_change", %{"goal" => %{} = params}, socket) do
    case editing(socket, params) do
      nil ->
        socket

      state ->
        form = SpaceGoalForm.change(state.form, params)
        error = SpaceGoalHooks.still_wrong(state.error, form)
        assign(socket, :editing, %{state | form: form, error: error})
    end
  end

  defp event("space_goal_save", %{"goal" => %{} = params}, socket) do
    case editing(socket, params) do
      nil -> socket
      state -> save(socket, state, params)
    end
  end

  defp event("space_goal_clear_ask", %{"space_id" => id}, socket) do
    if find(socket, id), do: assign(socket, :clearing, id), else: socket
  end

  defp event("space_goal_clear_cancel", _params, socket), do: assign(socket, :clearing, nil)

  defp event("space_goal_clear", %{"space_id" => id}, socket) do
    socket = assign(socket, :clearing, nil)

    case SpaceGoals.clear(viewer(socket), id, admin: true) do
      :ok ->
        socket |> load() |> put_flash(:info, "Goal cleared. Check-ins stopped.")

      {:error, :no_goal} ->
        socket |> load() |> put_flash(:info, "This goal was already cleared.")

      {:error, _reason} ->
        socket |> load() |> put_flash(:error, "Could not clear the goal. Try again.")
    end
  end

  defp event("save_policy", %{"policy" => %{"who_can_set" => who}}, socket) do
    case Policy.update(socket.assigns.current_user_record, %{who_can_set: who}) do
      {:ok, saved} ->
        socket |> assign(:policy_error, nil) |> assign(:who_can_set, saved.who_can_set)

      {:error, _reason} ->
        saved = Policy.get()
        socket |> assign(:policy_error, policy_failure(saved)) |> assign(:who_can_set, saved)
    end
  end

  defp event(_event, _params, socket), do: socket

  defp save(socket, state, params) do
    {form, attrs} = SpaceGoalHooks.submitted(state, params)

    case SpaceGoals.set(viewer(socket), state.space_id, attrs, admin: true) do
      {:ok, _goal} ->
        socket |> assign(:editing, nil) |> load() |> put_flash(:info, "Goal saved.")

      {:error, reason} ->
        place = if state.channel?, do: "channel", else: "conversation"
        # Read again: a refusal often means the page is behind.
        socket = socket |> assign(:editing, %{state | form: form}) |> load()

        case socket.assigns.editing do
          nil ->
            socket

          state ->
            assign(socket, :editing, %{state | error: SpaceGoalForm.refusal(reason, place)})
        end
    end
  end

  # The form on screen, when `params` came from it.
  defp editing(%{assigns: %{editing: %{space_id: id} = state}}, %{"space_id" => id}), do: state
  defp editing(_socket, _params), do: nil

  defp policy_failure("everyone"), do: "Couldn't save. Everyone can still set goals."
  defp policy_failure(_admins), do: "Couldn't save. Setting goals is still limited to admins."

  # ── State ─────────────────────────────────────────────────────────────

  defp load(socket) do
    case SpaceGoals.list_all(viewer(socket)) do
      {:ok, goals} ->
        goals = Enum.map(goals, &Map.put(&1, :claimed_by, claimed_by(&1.goal)))

        socket
        |> assign(:now, DateTime.utc_now())
        |> assign(:goals, goals)
        |> keep_filter()
        |> keep_dialogs()

      {:error, :forbidden} ->
        turn_away(socket)
    end
  end

  defp claimed_by(%{state: :claimed, space_id: id}), do: Extensions.space_goal_claimed_by(id)
  defp claimed_by(_goal), do: nil

  # The chosen leader may lead nothing any more. The select would then say "All
  # leaders" over an empty list.
  defp keep_filter(%{assigns: %{goals: goals, filter: filter}} = socket) do
    if filter.leader in leader_values(goals),
      do: socket,
      else: assign(socket, :filter, %{filter | leader: ""})
  end

  # A dialog over a goal that is gone, or hidden since, closes. An open form
  # follows a change made elsewhere, except where something was typed.
  defp keep_dialogs(%{assigns: %{clearing: clearing, editing: editing}} = socket) do
    socket = if clearing && !find(socket, clearing), do: closed(socket, :clearing), else: socket

    with %{space_id: id} <- editing do
      case find(socket, id) do
        %{goal: %{hidden: false}} ->
          case SpaceGoalHooks.admin_state(viewer(socket), id, zone(socket), editing) do
            nil -> closed(socket, :editing)
            state -> assign(socket, :editing, state)
          end

        _ ->
          closed(socket, :editing)
      end
    else
      _ -> socket
    end
  end

  defp closed(socket, dialog) do
    socket
    |> assign(dialog, nil)
    |> put_flash(:error, "That goal was cleared, or you can't see it any more.")
  end

  defp find(socket, id), do: Enum.find(socket.assigns.goals, &(&1.goal.space_id == id))

  defp root?(socket), do: Tenancy.root_admin?(socket.assigns[:current_user_record])

  defp turn_away(socket) do
    socket
    |> put_flash(:error, "Only this install's root admin can manage goals.")
    |> redirect(to: ~p"/admin")
  end

  defp viewer(socket), do: {:user, socket.assigns.current_user_record.id}
  defp zone(socket), do: socket.assigns.zone

  # ── Filters and order ─────────────────────────────────────────────────

  defp one_of(value, values, kept), do: if(value in values, do: value, else: kept)
  defp keys(options), do: Enum.map(options, &elem(&1, 0))

  defp leader_values(goals), do: ["", "none" | goals |> leaders() |> Enum.map(&elem(&1, 0))]

  # The agents that lead something, by name.
  defp leaders(goals) do
    for(%{goal: goal} <- goals, leader = leading(goal), do: {leader.agent_id, leader.name})
    |> Enum.uniq()
    |> Enum.sort_by(fn {id, name} -> {String.downcase(name), id} end)
  end

  defp leading(%{paused_reason: reason}) when reason in @gone, do: nil
  defp leading(%{leader: leader}), do: leader

  defp shown(goals, filter) do
    goals
    |> Enum.filter(&(leader?(&1.goal, filter.leader) and state?(&1.goal, filter.state)))
    |> Enum.sort_by(&order(&1, filter.sort))
  end

  defp leader?(_goal, ""), do: true
  defp leader?(goal, "none"), do: is_nil(leading(goal))
  defp leader?(goal, id), do: match?(%{agent_id: ^id}, leading(goal))

  defp state?(_goal, ""), do: true
  defp state?(goal, state), do: state_key(goal) == state

  defp state_key(%{state: {:paused, reason}}) when reason in @gone, do: "no_leader"
  defp state_key(%{state: {:paused, _reason}}), do: "paused"
  defp state_key(%{state: state}), do: Atom.to_string(state)

  # Ties go by the space's name and never by the goal's text, which may be
  # hidden.
  defp order(%{goal: goal} = entry, "leader") do
    case leading(goal) do
      nil -> {1, "", -goal.priority, tie(entry)}
      leader -> {0, String.downcase(leader.name), -goal.priority, tie(entry)}
    end
  end

  defp order(%{goal: goal} = entry, "priority"), do: {-goal.priority, tie(entry)}

  # A goal without a check-in has waited since it was set; for how long nobody
  # knows when nobody recorded that, so it comes first.
  defp order(%{goal: goal} = entry, "waiting"),
    do: {unix(goal.last_check_at || goal.set_at), tie(entry)}

  defp tie(entry), do: {String.downcase(entry.name), entry.goal.space_id}

  defp unix(nil), do: 0
  defp unix(at), do: DateTime.to_unix(at)

  # `{leader, goals}` for every agent that leads more than one, in the order
  # their check-ins would go out (`Platform.SpaceGoals.CheckIns`).
  defp several(goals) do
    by_leader = Enum.group_by(goals, &(leading(&1.goal) && leading(&1.goal).agent_id))

    for {id, name} <- leaders(goals), [_, _ | _] = led <- [by_leader[id]] do
      {name, Enum.sort_by(led, &{-&1.goal.priority, unix(&1.goal.next_check_at), tie(&1)})}
    end
  end

  # ── Words ─────────────────────────────────────────────────────────────

  @private "Private goal"

  defp badge(%{goal: goal, claimed_by: claimed_by}, now) do
    case state_key(goal) do
      "active" -> {:success, "Active"}
      "quiet" -> {:warning, "Quiet · no reply in #{days(goal.unanswered_since, now)}"}
      "no_leader" -> {:error, "No leader · paused"}
      "paused" -> {:error, "Paused"}
      "off" -> {:neutral, "Check-ins off"}
      "claimed" when is_binary(claimed_by) -> {:info, "Run by the #{claimed_by} module"}
      "claimed" -> {:info, "Run by a module of this install"}
    end
  end

  defp days(since, now) do
    case max(1, div(DateTime.diff(now, since), 86_400)) do
      1 -> "1 day"
      days -> "#{days} days"
    end
  end

  defp leader_text(%{leader: nil}), do: "No leader"
  defp leader_text(%{leader: %{name: name}, paused_reason: :archived}), do: "#{name} (archived)"
  defp leader_text(%{leader: %{name: name}, paused_reason: :left}), do: "#{name} (left the space)"
  defp leader_text(%{leader: %{name: name}, paused_reason: :agent_paused}), do: "#{name} (paused)"

  defp leader_text(%{leader: %{name: name}, paused_reason: :cannot_receive}),
    do: "#{name} (can't receive check-ins)"

  defp leader_text(%{leader: %{name: name}}), do: name

  # ── The page ──────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign(:shown, shown(assigns.goals, assigns.filter))
      |> assign(:leaders, leaders(assigns.goals))
      |> assign(:several, several(assigns.goals))
      |> assign(:edited, assigns.editing && find_in(assigns.goals, assigns.editing.space_id))
      |> assign(:cleared, assigns.clearing && find_in(assigns.goals, assigns.clearing))
      |> assign(states: @states, sorts: @sorts)

    ~H"""
    <div class="flex h-full min-h-0 flex-col">
      <.breadcrumb segments={[
        %{label: "Admin", navigate: ~p"/admin"},
        %{label: "Goals", navigate: nil}
      ]} />
      <div class="flex items-center justify-between border-b border-edge px-4 py-3">
        <h1 class="text-sm font-semibold uppercase tracking-widest text-base-content">
          Admin · Goals
        </h1>
      </div>

      <div class="min-h-0 flex-1 overflow-y-auto p-4 clears-tab-bar">
        <div class="mx-auto w-full max-w-[1180px]" data-role="admin-goals">
          <p class="mb-3 text-sm text-subtle" data-role="goals-intro">
            Every goal that is set on this install, so a goal nobody needs any more does not keep pinging an agent. Clearing a goal stops its check-ins at once.
          </p>

          <%= if @goals == [] do %>
            <p
              class="mb-3.5 rounded-box border border-edge bg-base-100 p-4 text-sm text-subtle"
              data-role="goals-none-set"
            >
              No goals are set on this install.
            </p>
          <% else %>
            {filters(assigns)}
            <div class="mb-3.5 overflow-hidden rounded-box border border-edge bg-base-100">
              {goals_table(assigns)}
              {goals_cards(assigns)}
              <p :if={@shown == []} class="p-4 text-sm text-subtle" data-role="goals-no-match">
                No goals match.
                <button
                  type="button"
                  phx-click="show_all"
                  class="inline-flex min-h-11 items-center rounded-field px-1 text-primary underline focus-visible-ring lg:min-h-8"
                  data-role="goals-show-all"
                >
                  Show all
                </button>
              </p>
            </div>
            {order_note(assigns)}
          <% end %>
          {policy(assigns)}
        </div>
      </div>

      <.edit_dialog :if={@edited} state={@editing} name={@edited.name} zone={@zone} />
      <.clear_dialog
        :if={@cleared}
        state={%{clearing?: true, goal: @cleared.goal, space_id: @clearing}}
        name={@cleared.name}
        then_focus="#goals-count"
      />
    </div>
    """
  end

  defp find_in(goals, id), do: Enum.find(goals, &(&1.goal.space_id == id))

  defp filters(assigns) do
    ~H"""
    <form
      id="goals-filter"
      phx-change="filter"
      phx-submit="filter"
      class="mb-3 flex flex-wrap items-center gap-2"
    >
      <select name="filter[leader]" id="goals-leader" aria-label="Leader" class={select_class()}>
        <option value="" selected={@filter.leader == ""}>All leaders</option>
        <option :for={{id, name} <- @leaders} value={id} selected={@filter.leader == id}>
          {name}
        </option>
        <option value="none" selected={@filter.leader == "none"}>No leader</option>
      </select>
      <select name="filter[state]" id="goals-state" aria-label="State" class={select_class()}>
        <option value="" selected={@filter.state == ""}>All states</option>
        <option :for={{key, words} <- @states} value={key} selected={@filter.state == key}>
          {words}
        </option>
      </select>
      <select name="filter[sort]" id="goals-sort" aria-label="Sort" class={select_class()}>
        <option :for={{key, words} <- @sorts} value={key} selected={@filter.sort == key}>
          {words}
        </option>
      </select>
      <span
        id="goals-count"
        role="status"
        tabindex="-1"
        class="rounded-field text-sm text-subtle tabular-nums focus-visible-ring"
        data-role="goals-count"
      >
        {length(@shown)} of {length(@goals)} goals
      </span>
    </form>
    """
  end

  defp select_class do
    "select h-11 w-full max-w-[260px] border-edge bg-base-100 text-base text-base-content " <>
      "focus:border-focus-ring focus:outline-focus-ring lg:h-9 lg:text-sm"
  end

  defp goals_table(assigns) do
    ~H"""
    <div :if={@shown != []} class="hidden overflow-x-auto min-[900px]:block">
      <table class="w-full border-collapse text-sm text-base-content" data-role="goals-table">
        <thead class="bg-base-200 text-left text-xs uppercase tracking-wide text-subtle">
          <tr class="[&>th]:whitespace-nowrap [&>th]:border-b [&>th]:border-edge [&>th]:px-2 [&>th]:py-2 [&>th]:font-semibold">
            <th scope="col">Space</th>
            <th scope="col">Goal</th>
            <th scope="col">Leader</th>
            <th scope="col">Check-ins</th>
            <th scope="col">Priority</th>
            <th scope="col">Set by</th>
            <th scope="col">Last check-in</th>
            <th scope="col" class="sticky right-0 bg-base-200">
              <span class="sr-only">Actions</span>
            </th>
          </tr>
        </thead>
        <tbody>
          <tr
            :for={entry <- @shown}
            id={"goal-row-#{entry.goal.space_id}"}
            data-goal={entry.goal.space_id}
            class="border-t border-edge align-top first:border-t-0 [&>td]:px-2 [&>td]:py-2.5"
          >
            <td class="min-w-20 max-w-48 font-semibold break-words" data-cell="space">
              {entry.name}
            </td>
            <td class="min-w-36">
              <.goal_text goal={entry.goal} />
              <.state_badge entry={entry} now={@now} class="mt-1" />
              <.why goal={entry.goal} />
            </td>
            <td class="min-w-16 max-w-40 break-words" data-cell="leader">
              <.leader goal={entry.goal} />
            </td>
            <td class="min-w-16" data-cell="cadence">
              {SpaceGoalForm.cadence_words(entry.goal, @zone, @now)}
            </td>
            <td class="xl:whitespace-nowrap" data-cell="priority"><.priority goal={entry.goal} /></td>
            <td class="min-w-16 max-w-40 break-words" data-cell="set-by">
              <.person
                person={entry.goal.set_by}
                at={entry.goal.set_at}
                zone={@zone}
                now={@now}
                stacked
              />
            </td>
            <td class="min-w-28 xl:min-w-40" data-cell="last">
              <.last_check_in entry={entry} zone={@zone} now={@now} />
            </td>
            <td class="sticky right-0 bg-base-100" data-cell="actions">
              <div class="flex min-w-20 flex-wrap justify-end gap-1 xl:min-w-38">
                <.actions entry={entry} class="btn-sm min-h-9" />
              </div>
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp goals_cards(assigns) do
    ~H"""
    <ul :if={@shown != []} class="min-[900px]:hidden" data-role="goals-cards">
      <li
        :for={entry <- @shown}
        id={"goal-card-#{entry.goal.space_id}"}
        data-goal={entry.goal.space_id}
        class="border-t border-edge px-3.5 py-3 text-sm text-base-content first:border-t-0"
      >
        <div class="flex flex-wrap items-start justify-between gap-x-2 gap-y-1">
          <span class="min-w-0 flex-1 text-subtle wrap-anywhere" data-cell="space">{entry.name}</span>
          <.state_badge entry={entry} now={@now} />
        </div>
        <p class="mb-1.5 mt-0.5 text-base font-semibold">
          <.goal_text goal={entry.goal} />
        </p>
        <.why goal={entry.goal} />
        <dl class="grid grid-cols-[auto_minmax(0,1fr)] gap-x-3.5 gap-y-1.5 [&>dt]:text-subtle">
          <dt>Leader</dt>
          <dd class="wrap-anywhere" data-cell="leader"><.leader goal={entry.goal} /></dd>
          <dt>Check-ins</dt>
          <dd data-cell="cadence">{SpaceGoalForm.cadence_words(entry.goal, @zone, @now)}</dd>
          <dt>Priority</dt>
          <dd data-cell="priority"><.priority goal={entry.goal} /></dd>
          <dt>Set by</dt>
          <dd class="wrap-anywhere" data-cell="set-by">
            <.person person={entry.goal.set_by} at={entry.goal.set_at} zone={@zone} now={@now} />
          </dd>
          <dt>Last check-in</dt>
          <dd data-cell="last"><.last_check_in entry={entry} zone={@zone} now={@now} /></dd>
        </dl>
        <div class="mt-2.5 flex flex-wrap items-center gap-2" data-cell="actions">
          <.actions entry={entry} class="min-h-11" />
        </div>
      </li>
    </ul>
    """
  end

  # ── Cells, shared by the table and the cards ──────────────────────────

  attr :goal, :map, required: true

  defp goal_text(assigns) do
    ~H"""
    <span :if={!@goal.hidden} class="wrap-anywhere" data-cell="goal">{@goal.text}</span>
    <span :if={@goal.hidden} class="font-normal text-subtle" data-cell="goal">
      {private()}. Only people who are in the space can see it.
    </span>
    """
  end

  defp private, do: @private

  attr :entry, :map, required: true
  attr :now, :any, required: true
  attr :class, :string, default: nil

  defp state_badge(assigns) do
    {tone, words} = badge(assigns.entry, assigns.now)
    assigns = assign(assigns, tone: tone, words: words)

    ~H"""
    <div class={@class} data-cell="state">
      <.pill tone={@tone}>{@words}</.pill>
    </div>
    """
  end

  attr :goal, :map, required: true

  # The badge says it all where there is no leader; the other reasons to pause
  # need a line.
  defp why(%{goal: %{state: {:paused, reason}}} = assigns) when reason not in @gone do
    ~H"""
    <p class="mb-1.5 mt-1 text-sm text-subtle" data-cell="why">
      {paused_words(elem(@goal.state, 1), @goal.leader.name, true)}
    </p>
    """
  end

  defp why(assigns), do: ~H""

  attr :goal, :map, required: true

  defp leader(assigns) do
    ~H"""
    <span class={is_nil(leading(@goal)) && "text-subtle"}>{leader_text(@goal)}</span>
    """
  end

  attr :goal, :map, required: true

  defp priority(assigns) do
    ~H"""
    <span class="font-semibold">{@goal.priority_label}</span>
    <span class="text-subtle">{@goal.priority}<span class="sr-only"> of 100</span></span>
    """
  end

  attr :entry, :map, required: true
  attr :zone, :any, required: true
  attr :now, :any, required: true

  defp last_check_in(assigns) do
    ~H"""
    {if at = @entry.goal.last_check_at, do: SpaceGoalForm.moment(at, @zone, @now), else: "Not yet"}
    <blockquote :if={!@entry.goal.hidden} class="mt-1 border-l-[3px] border-edge pl-2.5 wrap-anywhere">
      <%= if @entry.next do %>
        <span class="text-subtle">Next:</span> {Chat.plain_mentions(@entry.next)}
      <% else %>
        <span class="text-subtle">No Next line yet</span>
      <% end %>
    </blockquote>
    """
  end

  attr :entry, :map, required: true
  attr :class, :string, required: true

  # The accessible name starts with the visible words and adds the space: every
  # row has the same three buttons.
  defp actions(assigns) do
    ~H"""
    <.link
      :if={@entry.path}
      navigate={"/chat/#{@entry.path}"}
      class={["btn border-edge bg-base-100", @class]}
      aria-label={"Open space #{@entry.name}"}
      data-role="goal-open"
    >
      Open space
    </.link>
    <span :if={!@entry.path} class="self-center text-sm text-subtle" data-role="goal-private">
      {if @entry.kind == "channel", do: "Private channel", else: "Private conversation"}
    </span>
    <button
      :if={!@entry.goal.hidden}
      type="button"
      phx-click="space_goal_edit"
      phx-value-space_id={@entry.goal.space_id}
      class={["btn border-edge bg-base-100", @class]}
      aria-label={"Edit the goal of #{@entry.name}"}
      data-role="goal-edit"
    >
      Edit
    </button>
    <button
      type="button"
      phx-click="space_goal_clear_ask"
      phx-value-space_id={@entry.goal.space_id}
      class={["btn btn-outline btn-error", @class]}
      aria-label={"Clear goal of #{@entry.name}"}
      data-role="goal-clear"
    >
      Clear goal
    </button>
    """
  end

  # ── Below the list ────────────────────────────────────────────────────

  defp order_note(assigns) do
    ~H"""
    <section
      class="mb-3.5 rounded-box border border-edge bg-base-100 p-3.5"
      data-role="goals-order"
    >
      <h2 class="mb-1 text-base font-semibold text-base-content">
        When one agent leads several goals
      </h2>
      <p class="text-sm text-subtle">
        If two check-ins are due and the agent can only work on one, the higher priority goes first. With equal priority, the one that has waited longest goes first. A goal that has been passed over for a full day goes next, whatever its priority.
      </p>
      <p :if={@several == []} class="mt-1.5 text-sm text-subtle" data-role="goals-order-none">
        No agent leads more than one goal right now.
      </p>
      <div :for={{name, led} <- @several} data-role="goals-order-leader">
        <h3 class="mb-1 mt-2.5 text-xs font-semibold uppercase tracking-wide text-subtle">{name}</h3>
        <ol class="list-decimal space-y-1 pl-5 text-sm text-base-content">
          <li :for={entry <- led} class="wrap-anywhere">
            <.priority goal={entry.goal} /> · {entry.goal.text || private()}
            <span class="text-subtle">({entry.name})</span>
          </li>
        </ol>
      </div>
    </section>
    """
  end

  defp policy(assigns) do
    ~H"""
    <form
      id="goals-policy"
      phx-change="save_policy"
      phx-submit="save_policy"
      class="rounded-box border border-edge bg-base-100 p-3.5"
    >
      <fieldset class="space-y-1">
        <legend class="text-base font-semibold text-base-content">Which people can set goals</legend>
        <label
          :for={
            {value, label, help} <- [
              {"admins", "Admins only",
               "Admins of this install, in the spaces they are in. On this page they can change or clear goals in other spaces too."},
              {"everyone", "Everyone",
               "People of this install, in the spaces they are in. Never guests or people from another install."}
            ]
          }
          class="flex min-h-11 cursor-pointer items-start gap-3 py-1.5"
        >
          <input
            type="radio"
            id={"goals-policy-#{value}"}
            name="policy[who_can_set]"
            value={value}
            checked={@who_can_set == value}
            class="radio radio-primary radio-sm mt-0.5"
            aria-describedby={"goals-policy-#{value}-help goals-policy-agents"}
          />
          <span class="min-w-0">
            <span class="block text-sm font-medium text-base-content">{label}</span>
            <span id={"goals-policy-#{value}-help"} class="block text-sm text-subtle">{help}</span>
          </span>
        </label>
        <p id="goals-policy-agents" class="pt-1 text-sm text-subtle">
          Agents can still set goals in spaces they are in, whichever you choose. Goals that are already set stay as they are.
        </p>
      </fieldset>
      <p role="status" class="text-sm text-error" data-role="goals-policy-error">{@policy_error}</p>
    </form>
    """
  end
end
