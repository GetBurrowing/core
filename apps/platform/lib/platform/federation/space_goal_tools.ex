defmodule Platform.Federation.SpaceGoalTools do
  @moduledoc """
  `space_goal_get`, `space_goal_set` and `space_goal_clear` (task 01a2cdeb-95e6
  stage 3): an agent reads, sets and clears the goal of a space it is in.

  Every rule is `Platform.SpaceGoals`'s. These functions call it as
  `{:agent, id}` and put its refusals into words; they decide nothing. Reading
  goes through the gate every other space read uses, in
  `Platform.Federation.ToolSurface.execute/3`.

  The names start with `space_goal_`: tools that start with `goal_` belong to a
  build-time module, and `experiment_goal_*` is about what an experiment serves.

  They sit in the `space` bundle under `agents.manage_own`, which a guest never
  holds. They post no message: a posted line could reach another install the
  space is shared with, and a goal stays on this one.

  A refused changeset carries the goal text, which may be private. Only the
  names of its refused fields are read here; it is never returned or logged.
  """

  alias Platform.Federation.ToolSurface
  alias Platform.SpaceGoals
  alias Platform.SpaceGoals.Cadence

  @keeps_prodding "A goal keeps prodding its leader with check-ins until it is cleared, so clear it with `space_goal_clear` as soon as the outcome is reached."
  @tell "The tool posts nothing itself: tell the people in the space, in chat, what you did."

  @goal_returns "`goal` (the text), `leader` ({agent_id, name} or null), `you_lead`, `mode` (every | daily | off), `check_in_minutes` (null unless mode is every), `at_hour_utc` (null unless mode is daily), `cadence` in words, `priority` and `priority_label`, `state` (active | quiet | paused | claimed | off) with `state_reason` in words (null when active), `set_by` ({type, id, name}, null when nobody recorded it) and `set_at`, `changed_by` and `changed_at`, `next_check_at`, `last_check_at`"

  @doc "The three tool definitions, in the `Platform.Federation.ToolSurface` rubric shape."
  @spec definitions() :: [map()]
  def definitions do
    [
      %{
        name: "space_goal_get",
        description:
          "Read the goal of a space you are in: the outcome one agent keeps working toward there, who leads it, how often it is checked in, its priority and whether check-ins are running.",
        parameters: %{space_id: space_id()},
        returns:
          "`{space_id, goal: null, message}` when the space has no goal. Otherwise `{space_id, ...}` with #{@goal_returns}, and `last_next_line`, the last \"Next:\" line its leader posted there (null without one).",
        limitations:
          "Only for a space you are a participant of and may read. Not for experiment goals (`experiment_goal_list`).",
        when_to_use:
          "Before you set, change or clear a space's goal, or when someone asks what this space is working toward."
      },
      %{
        name: "space_goal_set",
        description:
          "Set the goal of a space you are in, or change the one you lead. On a space without a goal you become its leader and get its check-ins. #{@keeps_prodding} Never set a goal nobody asked for. #{@tell}",
        parameters: %{
          space_id: space_id(),
          goal: %{
            type: "string",
            required: true,
            description:
              "The outcome to work toward, at most 500 characters. To change only the rhythm or the priority, pass the current text again."
          },
          check_in_minutes: %{
            type: "integer",
            required: false,
            description:
              "Minutes between check-ins, #{minutes_range()}, stored as the nearest of #{Enum.join(stops(), ", ")}. A new goal without it is checked in once a day (#{Cadence.default_minutes()}). Every check-in spends your plan's usage: ask for a shorter rhythm than once a day only when a person wants it."
          },
          priority: %{
            type: "integer",
            required: false,
            description:
              "1 to 100, 50 for a new goal without it. When two goals of one leader are due at once, the higher number goes first."
          }
        },
        returns:
          "`{space_id, ...}` with #{@goal_returns}, as stored, and `message`, which names the stored rhythm.",
        limitations:
          "Channels, groups and DMs only, and not archived ones. A goal another agent leads can be changed by that agent or by a person; a goal without a usable leader only by a person. You cannot choose the leader: a person does that in the space's Goal settings. An omitted `check_in_minutes` or `priority` keeps its stored value on a change, so check-ins a person turned off stay off. You need a connected runtime of your own to lead a goal.",
        when_to_use:
          "When a person asks you to keep working toward an outcome in this space, or to change the goal you lead there."
      },
      %{
        name: "space_goal_clear",
        description:
          "Clear the goal you lead in a space, which stops its check-ins at once. #{@tell}",
        parameters: %{space_id: space_id()},
        returns: "`{space_id, cleared: true, message}`.",
        limitations:
          "Only the goal's current leader, or a person, can clear it. Messages in the space stay. It cannot be undone, but a goal can be set again.",
        when_to_use:
          "As soon as the goal is reached, or when the people in the space say it is no longer wanted."
      }
    ]
  end

  defp space_id, do: %{type: "string", required: true, description: "UUID of the Burrow space"}

  @doc "`space_goal_get`, for a caller that has passed the space read gate."
  @spec get(binary(), map()) :: {:ok, map()} | {:error, map()}
  def get(space_id, context) do
    actor = {:agent, context[:agent_id]}

    case SpaceGoals.get(space_id, viewer: actor) do
      nil ->
        {:ok, %{space_id: space_id, goal: nil, message: "This space has no goal."}}

      goal ->
        {:ok,
         goal
         |> present(context)
         |> Map.put(:last_next_line, SpaceGoals.last_next_line(space_id, actor))}
    end
  end

  @doc "`space_goal_set`."
  @spec set(map(), map()) :: {:ok, map()} | {:error, map()}
  def set(%{"space_id" => space_id} = args, context) do
    with {:ok, minutes} <- whole_number(args, "check_in_minutes"),
         {:ok, priority} <- whole_number(args, "priority") do
      attrs =
        %{text: args["goal"]}
        |> put_given(:every_minutes, minutes)
        |> put_given(:priority, priority)
        |> put_given(:leader_agent_id, leader_argument(args))
        |> put_given(:project_id, args["project_id"])

      case SpaceGoals.set({:agent, context[:agent_id]}, space_id, attrs) do
        {:ok, goal} -> {:ok, goal |> present(context) |> Map.put(:message, stored(goal, minutes))}
        {:error, reason} -> {:error, refusal("space_goal_set", reason, space_id, context)}
      end
    end
  end

  @doc "`space_goal_clear`."
  @spec clear(map(), map()) :: {:ok, map()} | {:error, map()}
  def clear(%{"space_id" => space_id}, context) do
    case SpaceGoals.clear({:agent, context[:agent_id]}, space_id) do
      :ok ->
        {:ok,
         %{
           space_id: space_id,
           cleared: true,
           message: "The goal is cleared and its check-ins have stopped. Tell the people here."
         }}

      {:error, reason} ->
        {:error, refusal("space_goal_clear", reason, space_id, context)}
    end
  end

  # ── Arguments ───────────────────────────────────────────────────────────

  # An agent that tries to name a leader must be told, not ignored, whatever it
  # calls the argument. `Platform.SpaceGoals` refuses the value.
  defp leader_argument(args) do
    Enum.find_value(args, fn {key, value} ->
      if key == "agent_id" or String.contains?(key, "leader"), do: value
    end)
  end

  defp put_given(attrs, _key, nil), do: attrs
  defp put_given(attrs, key, value), do: Map.put(attrs, key, value)

  # Only whether it is a number. Which numbers are allowed is not decided here.
  defp whole_number(args, key) do
    case args[key] do
      value when is_nil(value) or is_integer(value) ->
        {:ok, value}

      value when is_binary(value) ->
        case Integer.parse(value) do
          {number, ""} -> {:ok, number}
          _ -> {:error, out_of_range(key)}
        end

      _ ->
        {:error, out_of_range(key)}
    end
  end

  # ── Answers ─────────────────────────────────────────────────────────────

  defp present(goal, context) do
    %{
      space_id: goal.space_id,
      goal: goal.text,
      leader: goal.leader && Map.take(goal.leader, [:agent_id, :name]),
      you_lead: not is_nil(goal.leader) and goal.leader.agent_id == context[:agent_id],
      mode: goal.mode,
      check_in_minutes: if(goal.mode == :every, do: goal.every_minutes),
      at_hour_utc: if(goal.mode == :daily, do: goal.at_hour_utc),
      cadence: goal.cadence_words,
      priority: goal.priority,
      priority_label: goal.priority_label,
      state: state(goal.state),
      state_reason: state_reason(goal.state),
      set_by: goal.set_by,
      set_at: goal.set_at,
      changed_by: goal.changed_by,
      changed_at: goal.changed_at,
      next_check_at: goal.next_check_at,
      last_check_at: goal.last_check_at
    }
  end

  defp state({:paused, _reason}), do: :paused
  defp state(state), do: state

  defp state_reason(:active), do: nil
  defp state_reason(:off), do: "Check-ins are off."
  defp state_reason(:claimed), do: "A module of this install runs the check-ins of this space."
  defp state_reason(:quiet), do: "The leader has not answered for more than 24 hours."
  defp state_reason({:paused, :none}), do: "No agent leads this goal."
  defp state_reason({:paused, :archived}), do: "The leader was archived."
  defp state_reason({:paused, :left}), do: "The leader is no longer in this space."
  defp state_reason({:paused, :agent_paused}), do: "The leader is paused."
  defp state_reason({:paused, :cannot_receive}), do: "The leader cannot receive check-ins."
  defp state_reason({:paused, :agents_off}), do: "Agents are turned off in this space."
  defp state_reason({:paused, :leader_silenced}), do: "The leader is silenced in this space."
  defp state_reason({:paused, :space_archived}), do: "This space is archived."

  defp stored(goal, asked) do
    nearest =
      if asked && asked != goal.every_minutes,
        do: " (the nearest to the #{asked} minutes you asked for)"

    "You lead this goal. Check-ins: #{goal.cadence_words}#{nearest}. Tell the people here."
  end

  # ── Refusals ────────────────────────────────────────────────────────────

  # The one wording for "not in that space", whichever tool refuses it.
  defp refusal(_tool, :forbidden, space_id, _context),
    do: ToolSurface.space_write_denied(space_id)

  defp refusal(_tool, :too_often, _space_id, _context), do: out_of_range("check_in_minutes")

  # Field names only: the changeset's data holds the goal text.
  defp refusal(tool, %Ecto.Changeset{errors: errors}, _space_id, _context) do
    cond do
      errors[:every_minutes] ->
        out_of_range("check_in_minutes")

      errors[:priority] ->
        out_of_range("priority")

      errors[:goal] ->
        error(
          :goal_too_long,
          "space_goal_set: the goal is longer than 500 characters",
          "Say the outcome in fewer words; details belong in a message."
        )

      true ->
        error(:not_saved, "#{tool}: the goal could not be saved", "Try again.")
    end
  end

  defp refusal(tool, :not_leader, space_id, context) do
    leader =
      case SpaceGoals.get(space_id, viewer: {:agent, context[:agent_id]}) do
        %{leader: %{name: name}} -> name
        _ -> "another agent"
      end

    error(
      :not_leader,
      "#{tool}: #{leader} leads this goal",
      "Ask #{leader} to do it, or a person in this space."
    )
  end

  defp refusal(tool, reason, _space_id, _context) do
    {message, suggestion} = words(reason)
    error(reason, "#{tool}: #{message}", suggestion)
  end

  defp words(:no_usable_leader),
    do:
      {"the agent that leads this goal is gone or cannot receive check-ins",
       "A person must pick a leader in the space's Goal settings. Ask one in this space."}

  defp words(:leader_is_for_people),
    do:
      {"a person chooses the leader in the space's Goal settings",
       "Leave the leader out. You lead a goal you set on a space that has none."}

  defp words(:project_is_for_people),
    do: {"a person chooses the project in the space's Goal settings", "Leave the project out."}

  defp words(:not_a_goal_space),
    do:
      {"goals are only for channels, groups and DMs",
       "Set it in the channel, group or DM where the work is discussed."}

  defp words(:space_archived),
    do: {"this space is archived", "Its goal cannot change until a person restores the space."}

  defp words(:leader_cannot_receive),
    do:
      {"you cannot receive check-ins, so you cannot lead a goal",
       "Only an agent with a connected runtime of its own can. Ask a person to set the goal with such an agent as its leader."}

  defp words(:leader_not_active),
    do:
      {"you are not active, so you cannot lead a goal",
       "Ask a person to make you active again, or to pick another leader."}

  defp words(:text_required),
    do: {"`goal` is required", "Pass the outcome to work toward as text."}

  defp words(:no_goal), do: {"this space has no goal", "There is nothing to clear."}
  defp words(_reason), do: {"refused", "Read the goal with `space_goal_get`, then try again."}

  defp out_of_range("check_in_minutes") do
    error(
      :invalid_check_in_minutes,
      "space_goal_set: `check_in_minutes` must be a whole number, #{minutes_range()}",
      "Leave it out to keep the current rhythm; a new goal is checked in once a day."
    )
  end

  defp out_of_range("priority") do
    error(
      :invalid_priority,
      "space_goal_set: `priority` must be a whole number, 1 to 100",
      "Leave it out to keep the current priority; a new goal gets 50."
    )
  end

  defp error(code, message, suggestion),
    do: %{error: message, code: code, recoverable: true, suggestion: suggestion}

  defp minutes_range, do: "#{Cadence.agent_min_minutes()} to #{Cadence.max_minutes()}"
  defp stops, do: Enum.filter(Cadence.stops(), &(&1 >= Cadence.agent_min_minutes()))
end
