defmodule PlatformWeb.ChatLive.Partials.AgentStart do
  @moduledoc """
  A character agent's DM before it can answer (task 01a285ef stage 3;
  direction canvas 01a285f7 rev 4): the status line under the DM header,
  and the line in place of the composer. `@agent_start` is
  `PlatformWeb.ChatLive.AgentStartHooks`'s assign.

  The `role=status` region is present from load whenever the DM is with a
  character agent, so "<Name> is starting…", "<Name> is ready." and "<Name>
  didn't start." are written into a live region that already exists.
  Connect, Retry and Choose another way render only for whoever may connect
  the agent (`Access.Agents.manage?/2`); the server re-checks.
  """
  use Phoenix.Component
  use PlatformWeb, :verified_routes

  import PlatformWeb.AgentPortrait, only: [agent_portrait: 1]

  alias Platform.Agents.StartState
  alias PlatformWeb.ControlCenter.CharacterWays

  attr :agent_start, :map, default: nil
  attr :said, :string, default: nil

  @doc "The status line under the DM header (B-starting, B-startfail, B-unconnected, B-ready)."
  def header(assigns) do
    ~H"""
    <div
      :if={@agent_start}
      id="agent-start"
      data-state={@agent_start.state}
      class={[
        "border-b border-edge bg-base-100 px-4 text-base-content",
        StartState.blocks_composer?(@agent_start.state) && "py-2",
        !StartState.blocks_composer?(@agent_start.state) && "sr-only"
      ]}
    >
      <div class="flex flex-wrap items-center gap-x-3 gap-y-2">
        <div class="flex min-w-0 flex-1 items-center gap-2">
          <.agent_portrait
            :if={StartState.blocks_composer?(@agent_start.state)}
            agent={@agent_start.agent}
            name=""
            size={24}
            class="shrink-0"
          />
          <span
            :if={@agent_start.state == :startfail}
            class="hero-x-circle-solid size-5 shrink-0 text-error"
            aria-hidden="true"
          />
          <p id="agent-start-status" role="status" class="min-w-0 break-words text-sm font-medium">
            {status_text(@agent_start, @said)}
          </p>
        </div>
        <div :if={@agent_start.can_connect?} class="flex shrink-0 flex-wrap items-center gap-2">
          <%= cond do %>
            <% @agent_start.noway? and @agent_start.admin? -> %>
              <.link
                id="agent-start-setup"
                navigate={~p"/admin/agents-settings"}
                class="text-sm font-medium underline"
              >
                Set up how agents run
              </.link>
            <% @agent_start.noway? -> %>
            <% @agent_start.state == :unconnected -> %>
              <.link
                id="agent-start-connect"
                navigate={connect_path(@agent_start.agent)}
                class="btn btn-primary btn-sm min-h-11"
              >
                Connect
              </.link>
            <% @agent_start.state == :startfail -> %>
              <button
                id="agent-start-retry"
                type="button"
                phx-click="agent_start_retry"
                class="btn btn-primary btn-sm min-h-11"
              >
                Retry
              </button>
              <.link
                :if={!@agent_start.only_way?}
                id="agent-start-another"
                navigate={connect_path(@agent_start.agent)}
                class="btn btn-ghost btn-sm min-h-11"
              >
                Choose another way
              </.link>
            <% true -> %>
          <% end %>
        </div>
      </div>
    </div>
    """
  end

  defp status_text(%{state: :ready}, said), do: said

  defp status_text(%{state: state, agent: agent}, _said),
    do: StartState.header_line(state, agent.name)

  @doc "Where Connect and Choose another way go: the Control Center's way chooser."
  def connect_path(agent), do: ~p"/control/#{agent.slug}?connect=1"

  attr :agent_start, :map, required: true

  @doc "The line in place of the composer (no input before a runtime connects)."
  def composer_line(assigns) do
    ~H"""
    <div
      id="agent-start-composer"
      data-role="agent-start-composer"
      class="compose-input-area safe-area-bottom flex-shrink-0 px-4 py-4 text-sm text-base-content"
    >
      <p id="agent-start-composer-line" class="break-words">
        {line(@agent_start)}
      </p>
    </div>
    """
  end

  defp line(%{noway?: true, admin?: false, agent: agent}),
    do: CharacterWays.noway_line(agent.name)

  defp line(%{state: state, agent: agent}), do: StartState.composer_line(state, agent.name)
end
