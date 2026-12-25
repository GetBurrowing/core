defmodule PlatformWeb.ChatLive.AgentStartHooks do
  @moduledoc """
  The honest status of a character agent in its DM (task 01a285ef stage 3;
  direction canvas 01a285f7 rev 4: B-unconnected, B-starting, B-ready,
  B-startfail, B-noway).

  Owns:

    * Assigns: `:agent_start` (nil, or `%{agent, state, can_connect?,
      noway?, admin?, only_way?}` for the agent of a one-to-one agent DM made
      by the character builder) and `:agent_start_said` (the text last
      written into the `role=status` region; "<Name> is ready." once)
    * Events: `"agent_start_retry"` (Retry; `Platform.Agents.StartState.retry/2`
      is the gate, so a forged event from someone who may not connect the
      agent is refused there)
    * Info: `{:agent_start_changed, agent_id}` (`StartState.topic/1`: a
      runtime joined, Retry, or a connect) and `{:agent_start_limit,
      agent_id}` (the one timer for the start limit; no polling)

  The state is `Platform.Agents.StartState.of/2`: presence and the
  `agent_runtimes` row, never a store of its own. Connect and Choose
  another way open the Control Center's way chooser (stage 2's B-choose),
  so there is one chooser.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, put_flash: 3, connected?: 1]

  alias Platform.Access.Agents, as: AccessAgents
  alias Platform.Access.Scope
  alias Platform.Agents.{Agent, StartState}
  alias Platform.Repo
  alias PlatformWeb.ControlCenter.CharacterWays

  @doc "Attach the handlers. Call from `ChatLive.mount/3`."
  @spec attach(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def attach(socket) do
    socket
    |> assign(:agent_start, nil)
    |> assign(:agent_start_said, nil)
    |> assign(:agent_start_sub, nil)
    |> attach_hook(:agent_start_events, :handle_event, &handle_event/3)
    |> attach_hook(:agent_start_info, :handle_info, &handle_info/2)
  end

  @doc """
  Resolve the DM's character agent on every space entry, after
  `:active_space` is assigned. `participants` is the space's
  `Chat.list_participants/1`.
  """
  @spec resolve_for_space(Phoenix.LiveView.Socket.t(), map(), [map()]) ::
          Phoenix.LiveView.Socket.t()
  def resolve_for_space(socket, space, participants) do
    agent = dm_character(space, participants)
    socket = resubscribe(socket, agent && agent.id)

    socket
    |> assign(:agent_start_said, nil)
    |> load(agent)
  end

  # A one-to-one DM whose other side is one agent the builder made.
  defp dm_character(%{kind: "dm"}, participants) do
    case Enum.filter(participants || [], &(&1.participant_type == "agent")) do
      [%{participant_id: agent_id}] ->
        case Repo.get(Agent, agent_id) do
          %Agent{} = agent -> if StartState.character?(agent), do: agent
          nil -> nil
        end

      _ ->
        nil
    end
  end

  defp dm_character(_space, _participants), do: nil

  defp resubscribe(socket, agent_id) do
    previous = socket.assigns[:agent_start_sub]

    cond do
      previous == agent_id ->
        socket

      not connected?(socket) ->
        socket

      true ->
        if previous, do: StartState.unsubscribe(previous)
        if agent_id, do: StartState.subscribe(agent_id)
        assign(socket, :agent_start_sub, agent_id)
    end
  end

  defp load(socket, nil), do: assign(socket, :agent_start, nil)

  defp load(socket, %Agent{} = agent) do
    state = StartState.of(agent)
    scope = Scope.for_user(%{id: socket.assigns.user_id})
    can_connect? = state in [:unconnected, :startfail] and AccessAgents.manage?(scope, agent)

    opts =
      if can_connect?,
        do: CharacterWays.options(scope, agent, socket.assigns[:store_app]),
        else: %{ways: [], stopped: nil}

    if state == :starting and connected?(socket) do
      Process.send_after(
        self(),
        {:agent_start_limit, agent.id},
        StartState.remaining_ms(agent) + 50
      )
    end

    assign(socket, :agent_start, %{
      agent: agent,
      state: state,
      can_connect?: can_connect?,
      noway?: can_connect? and opts.ways == [] and is_nil(opts.stopped),
      admin?: can_connect? and AccessAgents.may_create_ownerless?(scope),
      only_way?: length(opts.ways) <= 1 and is_nil(opts.stopped)
    })
  end

  # Re-read after a change; a step from not-ready to ready is said once.
  defp reload(socket) do
    case socket.assigns.agent_start do
      %{agent: %Agent{id: id}, state: before} ->
        socket = load(socket, Repo.get(Agent, id))
        now = socket.assigns.agent_start && socket.assigns.agent_start.state

        said =
          cond do
            now == :ready and StartState.blocks_composer?(before) ->
              StartState.header_line(:ready, socket.assigns.agent_start.agent.name)

            now == :ready ->
              socket.assigns.agent_start_said

            true ->
              nil
          end

        assign(socket, :agent_start_said, said)

      _ ->
        socket
    end
  end

  defp handle_event("agent_start_retry", _params, socket) do
    case socket.assigns.agent_start do
      %{agent: agent} ->
        scope = Scope.for_user(%{id: socket.assigns.user_id})

        case StartState.retry(scope, agent) do
          :ok ->
            {:halt, reload(socket)}

          {:error, :unauthorized} ->
            {:halt,
             put_flash(socket, :error, "Only someone who can connect #{agent.name} can retry it.")}

          {:error, _} ->
            {:halt, reload(socket)}
        end

      nil ->
        {:halt, put_flash(socket, :error, "There's nothing to retry here.")}
    end
  end

  defp handle_event(_event, _params, socket), do: {:cont, socket}

  defp handle_info({:agent_start_changed, agent_id}, socket),
    do: {:halt, reload_if(socket, agent_id)}

  defp handle_info({:agent_start_limit, agent_id}, socket),
    do: {:halt, reload_if(socket, agent_id)}

  defp handle_info(_msg, socket), do: {:cont, socket}

  defp reload_if(socket, agent_id) do
    case socket.assigns.agent_start do
      %{agent: %Agent{id: ^agent_id}} -> reload(socket)
      _ -> socket
    end
  end
end
