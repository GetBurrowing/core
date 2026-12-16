defmodule PlatformWeb.ChatLive.AgentsSheetHooks do
  @moduledoc """
  Lifecycle hook module for the Agents sheet in `PlatformWeb.ChatLive`
  (task 01a1557a-8f80 stage 2). It replaces the header agent eye.

  Owns:

    * Assigns: `:agents_sheet_open`, `:agent_attention` (`Chat.agent_attention_state/1`
      for the space on screen, or nil), `:listening_eye` (`listening_eye/3` for
      the space on screen: the header eye, task 01a270ac)
    * Events:  `"agents_open"`, `"agents_close"`, `"agents_awake_toggle"`,
      `"agent_silence_toggle"` (`participant_id`), `"agent_policy_set"` (`policy`),
      `"listening_eye_toggle"` (`participant_id`: the header eye's one click,
      task 01a270ac stage 3)
    * Info:    `{:agent_attention_changed, space_id}` (re-reads the state and
      the eye for the space on screen) and
      `{:active_agent_changed, space_id, participant_id}` (the mutex broadcast:
      the header eye follows the space's last agent, so it is recomputed for
      the space on screen; halted here)

  Every write goes through the stage-1 writers in `Platform.Chat`, which
  compose `SpaceAccess.authorize_writer/2`. The space id is ALWAYS
  `socket.assigns.active_space.id`, never a client param: a forged
  `participant_id` from another space is the writer's `:not_found`.

  ## The master switch and the mutex

  `Chat.set_agents_awake/3` only persists the column (and clears the mutex
  when it goes off). Going back on is today's "arm": `resolve_armable/2`'s
  target, if one exists, takes the mutex. The master switch never rewrites
  per-agent `silenced` values.

  ## Usage

      # In ChatLive.mount/3:
      socket = PlatformWeb.ChatLive.AgentsSheetHooks.attach(socket)

      # In ChatLive.handle_params/3 on space change:
      socket =
        PlatformWeb.ChatLive.AgentsSheetHooks.resolve_for_space(
          socket, space.id, participants
        )
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, put_flash: 3]

  alias Platform.Chat
  alias Platform.Chat.ActiveAgentStore
  alias Platform.Chat.Space

  @refused "Could not change that"
  @eye_forbidden "You can't change who listens in this space."

  @doc "Attach the Agents sheet handlers. Call from `ChatLive.mount/3`."
  @spec attach(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def attach(socket) do
    socket
    |> assign(:agents_sheet_open, false)
    |> assign(:agent_attention, nil)
    |> assign(:listening_eye, nil)
    |> attach_hook(:agents_sheet_events, :handle_event, &handle_event/3)
    |> attach_hook(:agents_sheet_info, :handle_info, &handle_info/2)
  end

  @doc """
  Load the space's agent attention state and header eye, and shut the sheet.
  Called on every space entry, after `:active_space` is assigned;
  `participants` is the space's `Chat.list_participants/1`, which the eye's
  one-to-one-DM rule counts.
  """
  @spec resolve_for_space(Phoenix.LiveView.Socket.t(), binary(), [map()]) ::
          Phoenix.LiveView.Socket.t()
  def resolve_for_space(socket, space_id, participants) do
    state = Chat.agent_attention_state(space_id)

    socket
    |> assign(:agents_sheet_open, false)
    |> assign(:agent_attention, state)
    |> assign(:listening_eye, eye_for(socket, state, participants))
  end

  @doc """
  Resolve which agent the master switch arms when it goes back on.

  Pure — takes the space id and the space's agent roster and returns
  `{:ok, participant_id}` or `:none`. Rules, in order:

    1. The space's remembered last agent (`ActiveAgentStore.get_last_agent/1`),
       *if it is still an agent participant of the space*. This is the resume
       case: waking the space puts back whoever you were just talking to.
    2. Otherwise, if the space has exactly one agent participant, that agent.
    3. Otherwise `:none` — several agents and no usable history has no
       defensible answer, so the mutex only opens via an `@mention`.

  A silenced agent is mention-only (stage 1), so it is never a target.

  Rule 1's liveness check is load-bearing. The store retains its row on
  release, and `clear_if_match/2` leaves the id of a *deleted* agent sitting in
  `last`, so `get_last_agent/1` can name a participant that no longer exists.
  Without the guard the switch would arm a ghost.
  """
  @spec resolve_armable(binary(), [map()] | nil) :: {:ok, binary()} | :none
  def resolve_armable(space_id, participants) do
    last_or_sole(space_id, Enum.filter(participants || [], &agent_participant?/1))
  end

  @doc """
  Resolve which agent the header eye names, or nil when there is no eye.

  Takes the active space, `Chat.agent_attention_state/1`'s map and the space's
  participant list (`Chat.list_participants/1`). Rules, in order:

    1. No state, or the master switch is off: nil.
    2. A one-to-one agent DM: nil. That is a `kind: "dm"` space where the
       number of distinct human user ids is exactly 1 and the number of
       distinct agent participants is exactly 1. Rows of any other type
       (the per-space TaskRouter `system` participant, for one) are ignored.
       The participant count decides, not the kind.
    3. The target is the same last-or-sole rule `resolve_armable/2` uses, but
       over EVERY agent, silenced included, so the slashed eye stays on the
       agent it silenced. No target (including several agents with nobody
       active yet): nil.

  `others_listening` names the other agents that are not silenced, in
  `agent_attention_state/1`'s order.
  """
  @spec listening_eye(%Space{} | map(), map() | nil, [map()]) ::
          nil
          | %{
              participant_id: binary(),
              name: String.t(),
              silenced: boolean(),
              others_listening: [String.t()]
            }
  def listening_eye(_space, nil, _participants), do: nil
  def listening_eye(_space, %{agents_awake: false}, _participants), do: nil

  def listening_eye(%{id: space_id} = space, %{agents: agents}, participants) do
    if one_to_one_agent_dm?(space, participants) do
      nil
    else
      roster = Enum.map(agents, &%{id: &1.participant_id})

      case last_or_sole(space_id, roster) do
        {:ok, participant_id} ->
          target = Enum.find(agents, &(&1.participant_id == participant_id))

          %{
            participant_id: target.participant_id,
            name: target.name,
            silenced: target.silenced == true,
            others_listening:
              for(
                a <- agents,
                a.participant_id != participant_id and a.silenced != true,
                do: a.name
              )
          }

        :none ->
          nil
      end
    end
  end

  # Counted positively (exactly one distinct "user" id and exactly one
  # distinct "agent" id) rather than by excluding "system": an exclusion list
  # silently readmits the next participant type someone adds.
  defp one_to_one_agent_dm?(%{kind: "dm"}, participants) do
    participants = participants || []
    distinct_ids(participants, "user") == 1 and distinct_ids(participants, "agent") == 1
  end

  defp one_to_one_agent_dm?(_space, _participants), do: false

  defp distinct_ids(participants, type) do
    participants
    |> Enum.filter(&(&1.participant_type == type))
    |> Enum.uniq_by(& &1.participant_id)
    |> length()
  end

  # The space's remembered last agent if it is still in `agents` (the ghost
  # guard: the store can name a deleted participant), else the sole agent,
  # else `:none`. `agents` is a list of maps carrying `:id`.
  defp last_or_sole(space_id, agents) do
    case ActiveAgentStore.get_last_agent(space_id) do
      last when is_binary(last) ->
        if Enum.any?(agents, &(&1.id == last)),
          do: {:ok, last},
          else: sole_agent(agents)

      _none ->
        sole_agent(agents)
    end
  end

  defp agent_participant?(%{participant_type: "agent", silenced: true}), do: false
  defp agent_participant?(%{participant_type: "agent"}), do: true
  defp agent_participant?(_participant), do: false

  defp sole_agent([%{id: id}]), do: {:ok, id}
  defp sole_agent(_agents), do: :none

  # ── Hook callbacks ────────────────────────────────────────────────────

  defp handle_event("agents_open", _params, socket) do
    case socket.assigns[:active_space] do
      %{kind: kind, id: space_id} when kind != "dm" ->
        {:halt,
         socket
         |> assign(:agent_attention, Chat.agent_attention_state(space_id))
         |> assign(:agents_sheet_open, true)}

      _other ->
        {:halt, socket}
    end
  end

  defp handle_event("agents_close", _params, socket),
    do: {:halt, assign(socket, :agents_sheet_open, false)}

  defp handle_event("agents_awake_toggle", _params, socket) do
    with_space(socket, fn space_id, state ->
      awake = !state.agents_awake

      case Chat.set_agents_awake(actor(socket), space_id, awake) do
        {:ok, _space} ->
          if awake, do: arm(space_id, state.agents)
          {:ok, if(awake, do: "Agents armed", else: "Agents cleared")}

        _refused ->
          :error
      end
    end)
  end

  defp handle_event("agent_silence_toggle", %{"participant_id" => participant_id}, socket)
       when is_binary(participant_id) do
    with_space(socket, fn space_id, state ->
      # Not in this space's roster: send `true` and let the writer answer
      # `:not_found`, so the refusal comes from the one choke point.
      agent = Enum.find(state.agents, &(&1.participant_id == participant_id))
      silenced = if agent, do: !agent.silenced, else: true

      case Chat.set_agent_silenced(actor(socket), space_id, participant_id, silenced) do
        {:ok, _participant} ->
          {:ok, "#{agent.name} #{if silenced, do: "silenced", else: "awake"}"}

        _refused ->
          :error
      end
    end)
  end

  defp handle_event("agent_policy_set", %{"policy" => policy}, socket) when is_binary(policy) do
    with_space(socket, fn space_id, _state ->
      case Chat.set_agent_attention_policy(actor(socket), space_id, policy) do
        {:ok, _space} -> {:ok, "Policy: " <> policy_word(policy)}
        _refused -> :error
      end
    end)
  end

  # The header eye (task 01a270ac stage 3). The click acts on the agent the
  # eye showed when it was clicked: the button carries that participant id,
  # and nothing else is taken from the client. The new value is the inverse
  # of the STORED one, re-read here, so a stale page cannot flip it twice. An
  # id outside this space's roster goes to the writer as `true`, so the
  # refusal comes from its `:not_found`. Every viewer sees the eye; one who
  # may not write is refused by `Chat.set_agent_silenced/4` (design Q2).
  defp handle_event("listening_eye_toggle", %{"participant_id" => participant_id}, socket)
       when is_binary(participant_id) do
    with %{id: space_id} <- socket.assigns[:active_space],
         %{} = state <- Chat.agent_attention_state(space_id) do
      agent = Enum.find(state.agents, &(&1.participant_id == participant_id))
      silenced = if agent, do: !agent.silenced, else: true
      result = Chat.set_agent_silenced(actor(socket), space_id, participant_id, silenced)
      {kind, message} = eye_flash(result, agent, silenced)

      {:halt, socket |> refresh_attention(space_id) |> put_flash(kind, message)}
    else
      _none -> {:halt, put_flash(socket, :error, @refused)}
    end
  end

  defp handle_event("listening_eye_toggle", _params, socket),
    do: {:halt, put_flash(socket, :error, @refused)}

  defp handle_event(event, _params, socket)
       when event in ["agent_silence_toggle", "agent_policy_set"],
       do: {:halt, put_flash(socket, :info, @refused)}

  defp handle_event(_event, _params, socket), do: {:cont, socket}

  defp handle_info({:agent_attention_changed, space_id}, socket) do
    socket =
      case socket.assigns[:active_space] do
        %{id: ^space_id} -> refresh_attention(socket, space_id)
        _other -> socket
      end

    {:halt, socket}
  end

  defp handle_info({:active_agent_changed, space_id, _participant_id}, socket) do
    socket =
      case socket.assigns[:active_space] do
        %{id: ^space_id} ->
          assign(
            socket,
            :listening_eye,
            eye_for(socket, socket.assigns[:agent_attention], participants(socket))
          )

        _other ->
          socket
      end

    {:halt, socket}
  end

  defp handle_info(_msg, socket), do: {:cont, socket}

  # ── Helpers ───────────────────────────────────────────────────────────

  defp refresh_attention(socket, space_id) do
    state = Chat.agent_attention_state(space_id)

    socket
    |> assign(:agent_attention, state)
    |> assign(:listening_eye, eye_for(socket, state, participants(socket)))
  end

  defp eye_for(socket, state, participants) do
    case socket.assigns[:active_space] do
      %{id: _id} = space -> listening_eye(space, state, participants)
      _none -> nil
    end
  end

  # `PresenceHooks.enter_space/4` assigns the list before this module's
  # `resolve_for_space/3` runs, and refreshes it on joins and leaves.
  defp participants(socket), do: socket.assigns[:space_participants] || []

  # Runs `fun.(space_id, state)` for the space on screen; `fun` answers
  # `{:ok, toast}` or `:error`. The state is re-read after the write, so the
  # sheet never shows a value the database does not hold.
  defp with_space(socket, fun) do
    with %{id: space_id} <- socket.assigns[:active_space],
         %{} = state <- Chat.agent_attention_state(space_id) do
      flash =
        case fun.(space_id, state) do
          {:ok, toast} -> toast
          :error -> @refused
        end

      {:halt,
       socket
       |> refresh_attention(space_id)
       |> put_flash(:info, flash)}
    else
      _none -> {:halt, put_flash(socket, :info, @refused)}
    end
  end

  # The roster comes from the state just read, not from the LiveView's
  # participant list, so a silence made in another window is honoured.
  defp arm(space_id, agents) do
    roster =
      Enum.map(
        agents,
        &%{id: &1.participant_id, participant_type: "agent", silenced: &1.silenced}
      )

    case resolve_armable(space_id, roster) do
      # Fresh 15-minute TTL, same as arm-by-mention.
      {:ok, participant_id} -> ActiveAgentStore.set_active(space_id, participant_id)
      :none -> :ok
    end
  end

  defp actor(socket), do: {:user, socket.assigns.user_id}

  # Design canvas 01a270b4-6af5 §1 E3f / §5 copy.
  defp eye_flash({:ok, _participant}, %{name: name}, true), do: {:info, "#{name} silenced"}

  defp eye_flash({:ok, _participant}, %{name: name}, false),
    do: {:info, "#{name} listening again"}

  defp eye_flash({:error, reason}, _agent, _silenced)
       when reason in [:forbidden, :space_archived],
       do: {:error, @eye_forbidden}

  defp eye_flash(_refused, nil, _silenced), do: {:error, @refused}

  defp eye_flash(_refused, %{name: name}, true),
    do: {:error, "Couldn't silence #{name}. Try again."}

  defp eye_flash(_refused, %{name: name}, false),
    do: {:error, "Couldn't let #{name} listen. Try again."}

  @doc "The masters' lowercase policy word, e.g. `\"on-mention\"`."
  @spec policy_word(String.t()) :: String.t()
  def policy_word("on_mention"), do: "on-mention"
  def policy_word("directed"), do: "directed"
  def policy_word("collaborative"), do: "collaborative"
end
