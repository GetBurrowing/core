defmodule Platform.Chat.PausedAgent do
  @moduledoc """
  What the chat sees of a pause (`Platform.Hosting.AgentPause`), and how the agent goes
  on afterwards (task 01a2ad97).

  ## During the pause

    * A message for the agent is kept (`hold/3`), not delivered: its call would be
      refused. Of the messages nobody addressed to it only the newest in each space
      is kept, as the agent gets the history with it.
    * A call that is refused is a turn cut short (`cut_short/2`). Kept are the messages
      it owes an answer, and the space it was working in, which its last `<channel>`
      tag names. A task's work has a space of its own, so it is among them.
    * The first of these in a space posts the one line there. A Voice turn always gets
      its line, because it ends with nothing else.

  ## Afterwards

  `pick_up/1` takes all of it from the agent's row, once, and hands it over as soon as
  the agent is connected: first one prompt to go on with what was cut short, then
  the kept messages, oldest first, the way they would have been delivered.

  The messages of a cut-short turn are named in that prompt and not delivered a second
  time: the engine has them in its conversation, and its bridge drops a message it has
  seen. Claude Code has one conversation, so it gets one prompt; the other engines have
  one for each space, and get a prompt in each.
  """

  require Logger

  alias Platform.Agents.{Agent, NativeAgents, NativeLogin}
  alias Platform.Chat
  alias Platform.Chat.{AgentResponder, Message, ReplyFailure}
  alias Platform.Chat.PubSub, as: ChatPubSub
  alias Platform.Federation
  alias Platform.Federation.RuntimePresence
  alias Platform.Hosting.AgentPause

  @ambient ~w(active_agent watch)
  @reasons ~w(mention directed multi_mention reply system_event role_scoped) ++ @ambient
  # Far more than anybody writes to one agent in an hour.
  @max_open 200

  # ── During the pause ──────────────────────────────────────────────────

  @doc """
  Keep `signal`'s message until `context.agent`'s pause is over: `:held`, or
  `:not_paused` when there is nothing to wait for.
  """
  @spec hold(map(), map()) :: :held | :not_paused
  def hold(signal, %{agent: %Agent{} = agent, message: %Message{} = message} = context) do
    with true <- NativeLogin.metered?(agent) and AgentPause.paused?(agent),
         item = signal |> item() |> Map.put("space_id", message.space_id),
         waiting = Map.put(context, :reason, signal.reason),
         {:ok, agent, tell} <- keep(agent, [item], [], [waiting]) do
      Logger.info("[PausedAgent] holding message=#{message.id} agent=#{agent.id}")
      tell(agent, tell)
      still(context.agent_participant.id, message.space_id)
      :held
    else
      _ -> :not_paused
    end
  end

  @doc """
  A call of `agent` was refused because it is paused. `space_id` is the space its turn is
  about, or nil. Returns the lines posted.
  """
  @spec cut_short(Agent.t(), binary() | nil) :: [Message.t()]
  def cut_short(%Agent{} = agent, space_id) do
    waiting = ReplyFailure.take_unanswered(agent.id)
    space_id = if space_id && Chat.get_agent_participant(space_id, agent), do: space_id

    items =
      for %{message: message, reason: reason, agent_participant_id: participant_id} <- waiting do
        %{
          "message_id" => message.id,
          "space_id" => message.space_id,
          "participant_id" => participant_id,
          "reason" => to_string(reason),
          "delivered" => true
        }
      end

    if items == [] and noted?(agent, space_id) do
      []
    else
      turn = if space_id, do: [%{message: %Message{space_id: space_id}, reason: :turn}], else: []

      case keep(agent, items, [space_id || "none"], waiting ++ turn) do
        {:ok, agent, tell} ->
          for %{agent_participant_id: id, message: message} <- waiting,
              do: still(id, message.space_id)

          tell(agent, tell)

        _ ->
          []
      end
    end
  rescue
    # The refusal itself must reach the engine.
    error ->
      Logger.warning(
        "[PausedAgent] cut_short failed agent=#{agent.id}: #{inspect(error.__struct__)}"
      )

      []
  end

  # An engine that tries again changes nothing, and must not lock the row each time.
  defp noted?(agent, space_id) do
    pause = get_in(agent.metadata, ["usage", "pause"]) || %{}
    (space_id || "none") in (pause["spaces"] || [])
  end

  # Adds to the pause's row; answers which of `candidates` get the line. Who is told is
  # written down with it, so a space is told once, whatever node asks.
  defp keep(agent, items, spaces, candidates) do
    AgentPause.update(agent.id, fn _agent, pause ->
      told = pause["told"] || []
      {tell, told} = Enum.reduce(candidates, {[], told}, &choose/2)

      pause =
        pause
        |> Map.put("told", told)
        |> Map.put("open", add(pause["open"] || [], items))
        |> Map.put("spaces", Enum.uniq((pause["spaces"] || []) ++ spaces))

      {pause, Enum.reverse(tell)}
    end)
  end

  defp choose(%{message: message, reason: reason} = candidate, {tell, told}) do
    space_id = message.space_id

    cond do
      reason != :turn and not ReplyFailure.addressed_reason?(reason) -> {tell, told}
      ReplyFailure.voice_turn?(message) -> {[candidate | tell], Enum.uniq([space_id | told])}
      space_id in told -> {tell, told}
      true -> {[candidate | tell], [space_id | told]}
    end
  end

  defp add(open, items) do
    items
    |> Enum.reduce(open, fn item, open ->
      if Enum.any?(open, &(&1["message_id"] == item["message_id"])),
        do: open,
        else: Enum.reject(open, &replaces?(item, &1)) ++ [item]
    end)
    |> Enum.take(-@max_open)
  end

  defp replaces?(item, other) do
    item["reason"] in @ambient and other["reason"] in @ambient and
      item["space_id"] == other["space_id"] and other["delivered"] != true
  end

  defp item(signal) do
    meta = Map.get(signal, :metadata) || %{}

    %{
      "message_id" => signal.message_id,
      "participant_id" => signal.participant_id,
      "reason" => to_string(signal.reason),
      "attention_added_by" => Map.get(signal, :attention_added_by),
      "responsibility_key" => Map.get(meta, :responsibility_key),
      "feature" => Map.get(meta, :feature),
      "trigger_kind" => Map.get(meta, :trigger_kind)
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp tell(agent, candidates) do
    details = AgentPause.details(agent)

    for %{message: message} <- candidates,
        {:ok, line} <- [ReplyFailure.post_paused(agent, message, details)],
        do: line
  end

  # The agent isn't working on this now: neither "thinking" nor "busy".
  defp still(participant_id, space_id) when is_binary(participant_id) do
    _ = ChatPubSub.broadcast_agent_typing(space_id, participant_id, false)
    _ = ChatPubSub.broadcast_agent_busy(space_id, participant_id, nil)
    :ok
  end

  defp still(_participant_id, _space_id), do: :ok

  # ── Afterwards ────────────────────────────────────────────────────────

  @doc """
  Give `agent` what its ended pause left open, when it is connected. `:later` when it
  isn't: `AgentPause`'s next turn tries again.
  """
  @spec pick_up(Agent.t()) :: :ok | :later
  def pick_up(%Agent{} = agent) do
    if connected?(agent) do
      case AgentPause.take_pickup(agent.id) do
        {agent, pickup} -> hand_over(agent, pickup)
        nil -> :ok
      end
    else
      :later
    end
  end

  defp connected?(agent) do
    case Federation.get_runtime_for_agent(agent) do
      %{runtime_id: runtime_id} -> RuntimePresence.online?(runtime_id)
      nil -> false
    end
  end

  defp hand_over(agent, %{"open" => open, "spaces" => spaces}) do
    {cut, held} = Enum.split_with(open, &(&1["delivered"] == true))
    cut = for item <- cut, context = unanswered(agent, item), do: context

    Logger.info(
      "[PausedAgent] agent=#{agent.id} goes on spaces=#{length(spaces)} " <>
        "owed=#{length(cut)} held=#{length(held)}"
    )

    if spaces != [], do: go_on(agent, Enum.map(spaces, &if(&1 != "none", do: &1)), cut)

    # Message ids are UUIDv7: their order is the order of the messages.
    for item <- Enum.sort_by(held, & &1["message_id"]), signal = signal(item) do
      AgentResponder.respond(signal)
    end

    :ok
  end

  defp go_on(agent, spaces, cut) do
    # Remembered as a new delivery, so a turn that is cut short or refused again
    # tells its people again.
    Enum.each(cut, &ReplyFailure.remember_delivery/1)

    case NativeAgents.get_managed_runtime(agent) do
      %{harness: "claude_code"} ->
        prompt(agent, spaces |> Enum.reject(&is_nil/1) |> List.last(), cut)

      _ ->
        owed = Enum.group_by(cut, & &1.message.space_id)

        for space_id <- Enum.uniq(spaces ++ Map.keys(owed)),
            do: prompt(agent, space_id, owed[space_id] || [])
    end
  end

  defp prompt(agent, space_id, cut) do
    AgentResponder.respond(%{
      reason: :system_event,
      metadata: %{
        agent_id: agent.id,
        responsibility_key: "agent.go_on",
        trigger_kind: "pause_over",
        space_id: space_id,
        prompt: text(cut)
      }
    })
  end

  defp text(cut) do
    owed =
      for %{message: message} <- cut do
        "- message #{message.id} in space #{message.space_id} from " <>
          "#{message.author_display_name || "somebody"}: #{excerpt(message)}\n"
      end

    "You were stopped for a while because you did a lot in a short time. You can go on now. " <>
      "Go on with the work that was cut off, from where it was, and finish it. Don't start " <>
      "over, and don't mention the break unless somebody asks. Have fewer helpers work at the " <>
      "same time than before, or you will be stopped again, for longer." <>
      if(owed == [],
        do: "",
        else: "\n\nThese people still wait for your answer. Answer each once:\n#{owed}"
      )
  end

  defp excerpt(message), do: Platform.Chat.ReplyContext.excerpt(message.content)

  defp unanswered(agent, item) do
    with %Message{} = message <- Chat.get_message(item["message_id"]),
         true <- ReplyFailure.unanswered?(agent.id, message.id) do
      %{
        agent: agent,
        message: message,
        agent_participant_id: item["participant_id"],
        reason: reason(item)
      }
    else
      _ -> nil
    end
  end

  defp signal(item) do
    if reason = reason(item) do
      %{
        reason: reason,
        message_id: item["message_id"],
        participant_id: item["participant_id"],
        space_id: item["space_id"],
        metadata:
          for(
            key <- ~w(responsibility_key feature trigger_kind)a,
            value = item["#{key}"],
            into: %{},
            do: {key, value}
          )
      }
      |> then(fn signal ->
        case item["attention_added_by"] do
          nil -> signal
          name -> Map.put(signal, :attention_added_by, name)
        end
      end)
    end
  end

  defp reason(%{"reason" => reason}) when reason in @reasons, do: String.to_existing_atom(reason)
  defp reason(_item), do: nil
end
