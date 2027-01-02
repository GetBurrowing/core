defmodule PlatformWeb.ChatLive.SpaceGoalHooks do
  @moduledoc """
  Lifecycle hook for the Goal page in a space's settings (task 01a2cdeb-95e6
  stage 4): the phone space sheet and the desktop details panel show the same
  state. `Partials.SpaceGoalPage` renders it, `SpaceGoalForm` holds the form.

  Owns ONE assign, `@space_goal` (`empty/1` lists its fields), about the space
  on screen. It is read when one of the two surfaces shows the Space rows or
  the Goal page (`load/1`), so opening a space costs nothing extra.

  ## Who may

  Every write goes to `Platform.SpaceGoals` as `{:user, id}`, which decides on
  the fresh row and the fresh install setting. `can_edit?` here only picks what
  to draw. Every event is open to any socket, so none of them may rely on a
  control having been hidden.

  ## Which space

  The writing events carry the id of the space they were drawn for. One that
  names another space than the open one was sent before the person moved on and
  writes nothing: without that check the text typed in one space would become
  the goal of the next. Moving to another space drops the form with the rest of
  the state (`assign_space/2`); a re-read of the same space keeps it.

  ## Changes made elsewhere

  What `SpaceGoals.topic/0` carries, and a message from the
  leader, which answers a check-in and may carry a new "Next:" line, re-read
  the goal. An open form is rebased: what this person typed stays.

  A goal's text can be private. It is never logged here, and a goal hidden from
  the viewer has none.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1, start_async: 3]

  alias Platform.Chat
  alias Platform.Extensions
  alias Platform.Responsibilities.Handlers.AgentsGoalHeartbeat
  alias Platform.SpaceGoals
  alias PlatformWeb.ChatLive.SpaceGoalForm

  @goal_kinds ~w(channel group dm)
  @check_in :space_goal_check_in

  @doc """
  Attach the handlers. Call from `ChatLive.mount/3` BEFORE `MessagesHooks`,
  which halts every `{:new_message, _}`, and before `SpaceSheetHooks`, whose
  `close_space_sheet` must not see the Escape that shuts the clear dialog.
  """
  @spec attach(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def attach(socket) do
    if connected?(socket), do: SpaceGoals.subscribe()

    socket
    |> attach_hook(:space_goal_events, :handle_event, &handle_event/3)
    |> attach_hook(:space_goal_info, :handle_info, &handle_info/2)
    |> attach_hook(:space_goal_async, :handle_async, &handle_async/3)
  end

  @doc "Whether a space can have a goal, and so shows the Goal pill and row."
  @spec goal_space?(term()) :: boolean()
  def goal_space?(%{kind: kind}), do: kind in @goal_kinds
  def goal_space?(_space), do: false

  @doc "The open space changed or was read again. Another space drops everything."
  @spec assign_space(Phoenix.LiveView.Socket.t(), map() | nil) :: Phoenix.LiveView.Socket.t()
  def assign_space(socket, space) do
    id = space && space.id

    case socket.assigns[:space_goal] do
      %{space_id: ^id, loaded?: true} when is_binary(id) -> load(socket, id)
      %{space_id: ^id} -> socket
      _ -> assign(socket, :space_goal, empty(id))
    end
  end

  @doc "Read the goal of the open space for the viewer. Nothing in a space without goals."
  @spec load(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def load(socket) do
    case socket.assigns[:active_space] do
      %{id: id} -> load(socket, id)
      _ -> socket
    end
  end

  # Read by id: the row on the socket is as old as the page.
  defp load(socket, space_id) do
    space = Chat.get_space(space_id)

    if goal_space?(space) do
      assign(socket, :space_goal, read(socket, space))
    else
      assign(socket, :space_goal, empty(space_id))
    end
  end

  # The header shows a channel's topic only while it has no goal.
  defp with_goal_columns(socket, id) do
    case socket.assigns[:active_space] do
      %Chat.Space{id: ^id} = space ->
        case Chat.get_space(id) do
          nil ->
            socket

          fresh ->
            assign(
              socket,
              :active_space,
              struct!(space, Map.take(fresh, [:goal, :leader_agent_id, :metadata]))
            )
        end

      _ ->
        socket
    end
  end

  # ── State ─────────────────────────────────────────────────────────────

  defp empty(space_id) do
    %{
      space_id: space_id,
      loaded?: false,
      # `SpaceGoals.get/2` for the viewer, or nil.
      goal: nil,
      can_edit?: false,
      # `SpaceGoals.Policy.get/0`, for the line that says who can.
      who_can_set: "admins",
      archived?: false,
      channel?: false,
      # The module that runs the check-ins, when the goal is claimed and it has a name.
      claimed_by: nil,
      # The count behind the goal, when it has one this viewer may see.
      measurement: nil,
      # The leader's last "Next:" line.
      next: nil,
      leaders: %{locked?: false, options: []},
      # `options`, `locked?`, and `unlisted`: the stored project when it is not
      # one this person may choose, `{name or nil, id or nil}`.
      projects: %{locked?: false, options: [], unlisted: nil},
      # `SpaceGoalForm.form/0`; nil for a reader, and for an editor of a space
      # without a goal until they start one.
      form: nil,
      # Set for the one read that opens the form of a new goal.
      starting?: false,
      error: nil,
      notice: nil,
      cleared?: false,
      checking?: false,
      clearing?: false,
      # The check-in text, once asked for.
      preview: nil
    }
  end

  defp read(socket, space) do
    old =
      case socket.assigns[:space_goal] do
        %{space_id: id} = state when id == space.id -> state
        _ -> empty(space.id)
      end

    viewer = viewer(socket)
    can_edit? = SpaceGoals.can_edit?(viewer, space)
    read(old, space, viewer, can_edit?, socket.assigns[:goal_time_zone])
  end

  @doc """
  The state behind the form of a goal that is set, for an install admin who
  need not be in the space: what the admin page's Edit dialog draws. `old` is the
  state it has on screen, whose typed text stays. Nil when there is nothing to
  edit: no goal, or one that is hidden from this admin.
  """
  @spec admin_state(Platform.SpaceGoals.actor(), binary(), String.t() | nil, map() | nil) ::
          map() | nil
  def admin_state(viewer, space_id, zone, old \\ nil) do
    space = if Platform.UUID.valid?(space_id), do: Chat.get_space(space_id)

    if goal_space?(space) and SpaceGoals.can_edit?(viewer, space, admin: true) do
      state = read(old || empty(space.id), space, viewer, true, zone)
      if state.goal, do: state
    end
  end

  @doc """
  A submitted form applied to `state`: the form to keep on screen, and the
  attributes for `SpaceGoals.set/4`.
  """
  @spec submitted(map(), map()) :: {map(), map()}
  def submitted(state, params) do
    form = SpaceGoalForm.change(state.form || SpaceGoalForm.new(stored_draft(state)), params)

    project? =
      not state.projects.locked? and not (state.goal != nil and state.goal.project_hidden)

    {kept(form, state), SpaceGoalForm.attrs(form.draft, project?)}
  end

  defp read(old, space, viewer, can_edit?, zone) do
    goal = SpaceGoals.get(space, viewer: viewer)
    state = %{old | loaded?: true, starting?: false, goal: goal, can_edit?: can_edit?}

    state = %{
      state
      | who_can_set: SpaceGoals.Policy.get(),
        channel?: space.kind == "channel",
        archived?: not is_nil(space.archived_at) or not is_nil(space.deletion_scheduled_at),
        claimed_by:
          if(goal && goal.state == :claimed, do: Extensions.space_goal_claimed_by(space.id)),
        measurement: measurement(space, goal),
        next: if(goal, do: SpaceGoals.last_next_line(space, viewer)),
        preview: if(old.preview, do: SpaceGoals.preview_prompt(space, viewer)),
        clearing?: old.clearing? and can_edit? and not is_nil(goal)
    }

    if can_edit? and not (goal != nil and goal.hidden),
      do: put_form(state, old, space, viewer, zone),
      else: %{state | form: nil}
  end

  defp put_form(state, old, space, viewer, zone) do
    leaders = SpaceGoals.leader_options(space)
    projects = projects(viewer, space, state.goal)

    base =
      SpaceGoalForm.draft(state.goal, leaders,
        zone: zone,
        project: if(projects.locked?, do: nil, else: space.metadata["goal_project_id"])
      )

    form =
      cond do
        old.form == nil and state.goal == nil and not old.starting? -> nil
        old.form == nil -> SpaceGoalForm.new(base)
        true -> SpaceGoalForm.rebase(old.form, base)
      end

    # Somebody cleared the goal and nothing was typed here: back to the offer.
    gone? = state.goal == nil and old.goal != nil and form != nil
    form = if gone? and not SpaceGoalForm.dirty?(form), do: nil, else: form

    %{state | leaders: leaders, projects: projects, form: form}
  end

  defp projects(viewer, space, goal) do
    %{locked?: locked?, options: options} = SpaceGoals.project_options(viewer, space)
    stored = space.metadata["goal_project_id"]

    unlisted =
      cond do
        goal != nil and goal.project_hidden -> {nil, nil}
        stored in [nil, ""] or Enum.any?(options, &(&1.project_id == stored)) -> nil
        goal == nil -> {nil, stored}
        true -> {project_name(space), stored}
      end

    %{locked?: locked?, options: options, unlisted: unlisted}
  end

  defp project_name(space) do
    case AgentsGoalHeartbeat.goal_scope(space) do
      {:project, project} -> project.name
      _ -> nil
    end
  end

  # The count names the project it counts, so it goes with the project. A goal
  # that counts nothing says nothing.
  defp measurement(_space, goal) when goal == nil or goal.hidden or goal.project_hidden, do: nil

  defp measurement(space, goal) do
    case AgentsGoalHeartbeat.measure(space, goal.text) do
      %{kind: :uncounted} -> nil
      slot -> slot
    end
  end

  # ── Events ────────────────────────────────────────────────────────────

  defp handle_event("space_goal_" <> _ = event, params, socket) do
    case socket.assigns[:space_goal] do
      %{space_id: id, loaded?: true} = state when is_binary(id) ->
        {:halt, event(event, params, state, settle(socket, event))}

      _not_open ->
        {:halt, socket}
    end
  end

  # Escape reaches the space sheet under the dialog first.
  defp handle_event(
         "close_space_sheet",
         _params,
         %{assigns: %{space_goal: %{clearing?: true}}} = socket
       ),
       do: {:halt, put(socket, clearing?: false)}

  defp handle_event(_event, _params, socket), do: {:cont, socket}

  # Every event but typing answers the previous one's message.
  defp settle(socket, "space_goal_change"), do: socket
  defp settle(socket, _event), do: put(socket, error: nil, notice: nil, cleared?: false)

  defp event("space_goal_new", _params, %{goal: nil, can_edit?: true}, socket),
    do: socket |> put(starting?: true) |> load()

  # "Cancel" on a new goal, "Undo changes" on a stored one.
  defp event("space_goal_reset", _params, %{form: %{base: base}, goal: goal}, socket),
    do: put(socket, form: goal && SpaceGoalForm.new(base))

  defp event("space_goal_change", %{"goal" => %{} = params}, %{form: %{} = form} = state, socket) do
    if params["space_id"] == state.space_id do
      form = SpaceGoalForm.change(form, params)
      put(socket, form: form, notice: nil, error: still_wrong(state.error, form))
    else
      socket
    end
  end

  # No form is needed: a forged save must meet the rule, not a missing form.
  defp event("space_goal_save", %{"goal" => %{} = params}, state, socket) do
    if params["space_id"] == state.space_id do
      save(socket, state, params)
    else
      put(socket,
        error: {:form, "Nothing was saved: you moved to this space before the save arrived."}
      )
    end
  end

  defp event("space_goal_clear_ask", _params, %{goal: %{}, can_edit?: true}, socket),
    do: put(socket, clearing?: true)

  defp event("space_goal_clear_cancel", _params, _state, socket),
    do: put(socket, clearing?: false)

  defp event("space_goal_clear", %{"space_id" => id}, %{space_id: id}, socket) do
    socket = put(socket, clearing?: false)

    case SpaceGoals.clear(viewer(socket), id) do
      :ok -> socket |> put(form: nil, preview: nil) |> load(id) |> put(cleared?: true)
      {:error, reason} -> refuse(socket, reason)
    end
  end

  defp event("space_goal_check_in", %{"space_id" => id}, %{space_id: id} = state, socket) do
    viewer = viewer(socket)

    if state.checking? do
      socket
    else
      # Handing a check-in to the leader's runtime can take a while.
      socket
      |> put(checking?: true)
      |> start_async(@check_in, fn -> {id, SpaceGoals.check_in_now(viewer, id)} end)
    end
  end

  defp event("space_goal_preview", _params, %{preview: nil} = state, socket),
    do: put(socket, preview: SpaceGoals.preview_prompt(state.space_id, viewer(socket)))

  defp event("space_goal_preview", _params, _state, socket), do: put(socket, preview: nil)
  defp event(_event, _params, _state, socket), do: socket

  defp save(socket, state, params) do
    {form, attrs} = submitted(state, params)

    case SpaceGoals.set(viewer(socket), state.space_id, attrs) do
      {:ok, _goal} ->
        socket
        |> put(form: nil)
        |> load(state.space_id)
        |> put(notice: {:form, "Goal saved."})

      {:error, reason} ->
        # What was typed stays on screen, with the reason beside it.
        socket |> put(form: state.form && form) |> refuse(reason)
    end
  end

  # A locked leader has no control to correct another one with.
  defp kept(form, %{leaders: %{locked?: true}}),
    do: put_in(form.draft.leader, form.base.leader)

  defp kept(form, _state), do: form

  defp stored_draft(%{goal: goal, leaders: leaders}) do
    goal = if goal && goal.hidden, do: nil, else: goal
    SpaceGoalForm.draft(goal, leaders)
  end

  defp refuse(socket, reason) do
    place = if socket.assigns.active_space.kind == "channel", do: "channel", else: "conversation"

    # Read again: a refusal often means the page is behind.
    socket |> load() |> put(error: SpaceGoalForm.refusal(reason, place))
  end

  @doc "The error that `form` still has: one about an empty field goes when it is filled."
  @spec still_wrong(tuple() | nil, map()) :: tuple() | nil
  def still_wrong({:text, _} = error, %{draft: %{text: text}}),
    do: if(String.trim(text) == "", do: error)

  def still_wrong({:leader, _} = error, %{draft: %{leader: ""}}), do: error
  def still_wrong(_error, _form), do: nil

  # ── Changes from elsewhere ────────────────────────────────────────────

  # `{:cont, _}`: ChatLive repaints the rail block on the same message.
  defp handle_info({:space_goal_changed, %{space_id: id}}, socket) do
    socket = with_goal_columns(socket, id)

    case socket.assigns[:space_goal] do
      %{space_id: ^id, loaded?: true} -> {:cont, load(socket, id)}
      _ -> {:cont, socket}
    end
  end

  # The page says who may set a goal, and draws the form for those who may.
  defp handle_info(:space_goal_policy_changed, socket) do
    case socket.assigns[:space_goal] do
      %{loaded?: true} -> {:halt, load(socket)}
      _ -> {:halt, socket}
    end
  end

  defp handle_info({:new_message, %{space_id: id, author_agent_id: agent_id}}, socket)
       when is_binary(agent_id) do
    case socket.assigns[:space_goal] do
      %{space_id: ^id, loaded?: true, goal: %{leader: %{agent_id: ^agent_id}}} ->
        {:cont, if(shown?(socket), do: load(socket, id), else: socket)}

      _ ->
        {:cont, socket}
    end
  end

  defp handle_info(_message, socket), do: {:cont, socket}

  defp shown?(socket), do: :goal in [socket.assigns[:space_sheet], socket.assigns[:details_panel]]

  defp handle_async(@check_in, result, socket) do
    socket = put(socket, checking?: false)

    with %{space_id: id} <- socket.assigns.space_goal,
         {:ok, {^id, outcome}} <- result do
      case outcome do
        {:ok, goal} ->
          {:halt,
           socket |> load(id) |> put(notice: {:check_in, "Check-in sent to #{goal.leader.name}."})}

        {:error, reason} ->
          {_field, text} = SpaceGoalForm.refusal(reason, "")
          {:halt, socket |> load(id) |> put(error: {:check_in, text})}
      end
    else
      # It was for a space the viewer has left.
      {:ok, _other_space} ->
        {:halt, socket}

      {:exit, _reason} ->
        {_field, text} = SpaceGoalForm.refusal(:not_sent, "")
        {:halt, put(socket, error: {:check_in, text})}
    end
  end

  defp handle_async(_name, _result, socket), do: {:cont, socket}

  # ── Helpers ───────────────────────────────────────────────────────────

  defp put(socket, changes),
    do: assign(socket, :space_goal, struct_map(socket.assigns.space_goal, changes))

  defp struct_map(state, changes),
    do: Enum.reduce(changes, state, fn {key, value}, acc -> Map.replace!(acc, key, value) end)

  # An anonymous session has no account: it reads as nobody.
  defp viewer(socket) do
    id = socket.assigns[:user_id]
    if Platform.UUID.valid?(id), do: {:user, id}
  end
end
