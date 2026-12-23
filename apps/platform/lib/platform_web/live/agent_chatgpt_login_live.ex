defmodule PlatformWeb.AgentChatgptLoginLive do
  @moduledoc """
  `/control/:agent_slug/chatgpt-login`: sign any Codex agent this install runs
  in to ChatGPT (task 01a29f4c).

  Until then only Burrow could, on Connect your AI
  (`PlatformWeb.ConnectAiLive`); every other Codex agent's page offered a Claude
  sign-in it refused. The steps are the same card
  (`ConnectAiLive.codex_card/1`): open OpenAI's page, enter the code shown here.
  The code comes from the agent's own `codex login --device-auth` on the agent
  host, which also makes a new one when it runs out and finishes by itself once
  the person approves; nothing is sent back from here.

  ## Who may be here

  Whoever `NativeAgents.can_manage?/2` admits, for an agent on Codex. Neither
  `NativeLogin.login_view/1` nor the host's state checks that, so this page asks
  again on every event it renders from: the host's reports, an owner transfer
  and every button. Someone who lost the right is sent to the agent's page and
  the code leaves the screen.

  Two managers see the same code: it belongs to the agent, not to the viewer.

  ## Where the code is

  Only on the live screen. The first HTML is rendered without it, so no HTTP
  response or browser cache holds one, and it is in no URL, title, flash or
  event. In the socket it sits in a `DeviceLogin`, which inspects as nothing: a
  crash report prints the assigns. The host's raw entry is never assigned.

  ## What it says about the login

  "Connected to ChatGPT" only when the host has reported that login
  (`ConnectAiLive.codex_connection/1`). An agent running on another login, or on
  a host too old to say, is only "running". An agent on credits is left alone:
  opening the page never changes how an agent is paid.

  A host that brings no code (busy, or older than Codex's device login) ends in
  "Try again" after `code_wait_ms` (this module's config; 90 s, since the host
  itself waits up to 60 s between two tries).
  """
  use PlatformWeb, :live_view

  require Logger

  alias Platform.AgentHost
  alias Platform.AgentHost.Condition
  alias Platform.Agents.{Agent, AgentRuntime, Character, NativeAgents, NativeLogin}
  alias Platform.Repo
  alias PlatformWeb.ConnectAiLive
  alias PlatformWeb.ControlCenter.CharacterWays

  @code_wait_ms 90_000
  # No code to show yet, or the sign-in is through and the agent comes up.
  @pending [:waiting, :starting]

  defmodule DeviceLogin do
    @moduledoc false
    @derive {Inspect, only: []}
    defstruct kind: :device_code, url: nil, code: nil
  end

  @impl true
  def mount(%{"agent_slug" => slug}, _session, socket) do
    case Repo.get_by(Agent, slug: slug) do
      nil -> {:ok, leave(socket, nil, :not_found)}
      %Agent{} = agent -> mount_agent(socket, agent)
    end
  end

  defp mount_agent(socket, agent) do
    if connected?(socket), do: subscribe(agent)

    {_allowed_or_gone, socket} =
      socket
      |> assign(:page_title, "#{agent.name} · Sign in to ChatGPT")
      |> assign(:agent, agent)
      |> assign(:phase, :waiting)
      |> assign(:login, nil)
      |> assign(:past_code?, false)
      |> assign(:late?, false)
      |> assign(:wait_timer, nil)
      |> refresh()

    {:ok, socket}
  end

  defp subscribe(agent) do
    AgentHost.subscribe()

    with %AgentRuntime{runtime_id: runtime_id} <- NativeAgents.get_managed_runtime(agent) do
      Phoenix.PubSub.subscribe(Platform.PubSub, NativeAgents.owner_topic(runtime_id))
    end
  end

  # Everything the page shows, read fresh, and only for someone who may see it.
  # `{:ok, socket}`, or `{:gone, socket}` with the way out already set.
  defp refresh(socket) do
    agent = Repo.get(Agent, socket.assigns.agent.id)

    case refusal(socket.assigns[:current_user_record], agent) do
      nil -> {:ok, render_agent(socket, agent)}
      reason -> {:gone, leave(socket, agent, reason)}
    end
  end

  defp refusal(_user, nil), do: :not_found

  defp refusal(user, agent) do
    cond do
      not NativeAgents.can_manage?(user, agent) -> :forbidden
      harness(agent) != "codex" -> :not_codex
      true -> nil
    end
  end

  defp harness(agent) do
    case NativeAgents.get_managed_runtime(agent) do
      %AgentRuntime{harness: harness} -> harness
      nil -> nil
    end
  end

  defp leave(socket, agent, reason) do
    {message, to} = way_out(agent, reason)

    socket
    |> assign(:login, nil)
    |> put_flash(:error, message)
    |> push_navigate(to: to)
  end

  defp way_out(_agent, :not_found), do: {"That agent was not found.", ~p"/control"}

  defp way_out(agent, :forbidden),
    do: {"Only someone who manages #{agent.name} can sign it in.", ~p"/control/#{agent.slug}"}

  defp way_out(agent, :not_codex),
    do:
      {"#{agent.name} doesn't run Codex, so it has no ChatGPT sign-in.",
       ~p"/control/#{agent.slug}"}

  defp render_agent(socket, agent) do
    observed = AgentHost.status(agent)
    login = if connected?(socket), do: device_login(agent)
    phase = phase(agent, observed, login, socket.assigns.past_code?)

    socket
    |> assign(:agent, agent)
    |> assign(:character?, Character.from_agent(agent) != nil)
    |> assign(:phase, phase)
    |> assign(:failure, if(phase == :crashed, do: failure(observed)))
    |> assign(:login, if(phase == :code, do: login))
    |> assign(:past_code?, past_code?(phase, socket.assigns.past_code?))
    |> wait_for_code(phase)
  end

  defp device_login(agent) do
    case NativeLogin.login_view(agent) do
      %{kind: :device_code, url: url, code: code} when is_binary(code) ->
        %DeviceLogin{url: url, code: code}

      _ ->
        nil
    end
  end

  # An agent that starts after its code was used, or that was signed in already,
  # is coming up; before that a start means a code is on its way.
  defp past_code?(phase, _before) when phase in [:code, :chatgpt, :running], do: true
  defp past_code?(phase, before) when phase in @pending, do: before
  defp past_code?(_phase, _before), do: false

  defp phase(agent, observed, login, past_code?) do
    cond do
      not AgentHost.connected?() -> :host_offline
      NativeLogin.metered?(agent) -> :credits
      stopped?(agent, observed) -> :stopped
      match?(%{state: :crashed}, observed) -> :crashed
      login != nil -> :code
      ConnectAiLive.codex_connection(observed) == :chatgpt -> :chatgpt
      ConnectAiLive.codex_connection(observed) == :running -> :running
      match?(%{state: :starting}, observed) and past_code? -> :starting
      true -> :waiting
    end
  end

  # Why it is down, in the words Connect your AI has for it.
  defp failure(observed) do
    case Condition.of(observed) do
      {kind, reason} -> {:condition, kind, reason}
      nil -> {:crashed, nil}
    end
  end

  defp stopped?(_agent, %{state: state}), do: state == :stopped

  defp stopped?(agent, nil),
    do: match?(%{desired_state: "stopped"}, NativeAgents.get_managed_runtime(agent))

  # One clock per wait: it starts when there is nothing to show and stops when
  # there is.
  defp wait_for_code(socket, phase) when phase in @pending do
    if connected?(socket) and is_nil(socket.assigns.wait_timer) and not socket.assigns.late? do
      ref = make_ref()
      Process.send_after(self(), {:code_wait_over, ref}, code_wait_ms())
      assign(socket, :wait_timer, ref)
    else
      socket
    end
  end

  defp wait_for_code(socket, _phase), do: reset_wait(socket)

  defp reset_wait(socket), do: socket |> assign(:wait_timer, nil) |> assign(:late?, false)

  defp code_wait_ms do
    :platform
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:code_wait_ms, @code_wait_ms)
  end

  # ── Events ──────────────────────────────────────────────────────────

  # Both buttons act on the state as it is now, not as it was drawn: a restart
  # would take a code away from whoever is typing it in.
  @impl true
  def handle_event("chatgpt_login_retry", _params, socket) do
    with {:ok, %{assigns: %{late?: true, phase: phase, agent: agent}} = socket}
         when phase in @pending <- refresh(socket) do
      _ = AgentHost.restart_agent(agent)
      {:noreply, begin_again(socket)}
    else
      {_ok_or_gone, socket} -> {:noreply, socket}
    end
  end

  def handle_event("chatgpt_login_start", _params, socket) do
    case refresh(socket) do
      {:ok, %{assigns: %{phase: :stopped, agent: agent}} = socket} ->
        _ = AgentHost.start_agent(agent)
        {:noreply, begin_again(socket)}

      {:ok, %{assigns: %{phase: :crashed, agent: agent}} = socket} ->
        _ = AgentHost.restart_agent(agent)
        {:noreply, begin_again(socket)}

      {_ok_or_gone, socket} ->
        {:noreply, socket}
    end
  end

  # Anything else is refused; only its name is logged, never its params.
  def handle_event(event, _params, socket) do
    Logger.warning("AgentChatgptLoginLive refused event #{inspect(event)}")
    {:noreply, socket}
  end

  defp begin_again(socket) do
    {_ok_or_gone, socket} = socket |> reset_wait() |> assign(:past_code?, false) |> refresh()
    socket
  end

  @impl true
  def handle_info({:agent_host_status, _event}, socket), do: {:noreply, refreshed(socket)}
  def handle_info({:runtime_owner_changed, _change}, socket), do: {:noreply, refreshed(socket)}

  def handle_info({:code_wait_over, ref}, %{assigns: %{wait_timer: ref}} = socket),
    do: {:noreply, socket |> assign(:late?, true) |> assign(:wait_timer, nil)}

  def handle_info(_msg, socket), do: {:noreply, socket}

  defp refreshed(socket) do
    {_ok_or_gone, socket} = refresh(socket)
    socket
  end

  # ── Render ──────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    ~H"""
    <div class="h-full overflow-y-auto bg-base-100">
      <div class="mx-auto w-full max-w-[560px] px-4 pt-10 pb-[calc(2.5rem+env(safe-area-inset-bottom))]">
        <.link
          navigate={~p"/control/#{@agent.slug}"}
          id="agent-chatgpt-login-back"
          class="inline-flex min-h-11 max-w-full items-center gap-1 text-sm text-subtle underline-offset-2 hover:underline"
        >
          <span class="hero-arrow-left size-4 shrink-0" aria-hidden="true" />
          <span class="min-w-0 break-words">{@agent.name}</span>
        </.link>

        <div :if={@character? and @phase not in [:chatgpt, :running]} class="mt-4">
          <CharacterWays.strip
            id="agent-chatgpt-login-strip"
            name={@agent.name}
            agent={@agent}
          />
        </div>

        <h1
          id="agent-chatgpt-login-heading"
          class="mt-4 break-words text-2xl font-semibold text-base-content"
        >
          Sign {@agent.name} in to ChatGPT
        </h1>
        <p
          :if={@phase not in [:credits, :chatgpt, :running]}
          id="agent-chatgpt-login-subhead"
          class="mt-1 text-base text-base-content"
        >
          Use your ChatGPT account. No API key needed.
        </p>

        <section id="agent-chatgpt-login" data-phase={@phase} class="mt-6">
          <ConnectAiLive.codex_card :if={@phase in [:code, :waiting]} login={@login}>
            <div aria-live="polite">
              <p
                :if={!@late?}
                id="agent-chatgpt-login-waiting"
                class="flex items-center gap-2 text-base"
              >
                <span class="hero-arrow-path size-5 shrink-0 animate-spin text-info" />
                <span class="font-medium text-info">Waiting for sign-in...</span>
              </p>
              <.no_answer :if={@late?} />
            </div>
          </ConnectAiLive.codex_card>

          <div :if={@phase not in [:code, :waiting]} aria-live="polite" class="space-y-3">
            <.status phase={@phase} name={@agent.name} failure={@failure} />
            <.no_answer :if={@phase == :starting and @late?} />
          </div>
        </section>
      </div>
    </div>
    """
  end

  attr :phase, :atom, required: true
  attr :name, :string, required: true
  attr :failure, :any, default: nil

  defp status(%{phase: :host_offline} = assigns) do
    ~H"""
    <p
      id="agent-chatgpt-login-host-offline"
      class="flex items-start gap-2 rounded-box border border-warning/40 bg-warning/10 p-4 text-sm text-base-content"
    >
      <span class="hero-exclamation-triangle mt-0.5 size-4 shrink-0 text-warning" />
      <span>
        This install's agent host is offline, so there is nothing to sign in right now.
        Try again once it is back.
      </span>
    </p>
    """
  end

  defp status(%{phase: :credits} = assigns) do
    ~H"""
    <p id="agent-chatgpt-login-credits" class="text-base text-base-content">
      {CharacterWays.credits_line(@name)}
    </p>
    """
  end

  defp status(%{phase: phase} = assigns) when phase in [:stopped, :crashed] do
    ~H"""
    <p id="agent-chatgpt-login-down" class="break-words text-base text-base-content">
      {if @phase == :stopped,
        do: "#{@name} is stopped.",
        else: ConnectAiLive.failure_text(@failure, @name)}
    </p>
    <button
      id="agent-chatgpt-login-start"
      type="button"
      phx-click="chatgpt_login_start"
      class="btn btn-primary h-auto min-h-11 max-w-full whitespace-normal py-2"
    >
      {if @phase == :stopped, do: "Start #{@name}", else: "Restart #{@name}"}
    </button>
    """
  end

  defp status(%{phase: :starting} = assigns) do
    ~H"""
    <p id="agent-chatgpt-login-starting" class="flex items-center gap-2 text-base">
      <span class="hero-arrow-path size-5 shrink-0 animate-spin text-info" />
      <span class="min-w-0 break-words font-medium text-info">{@name} is starting...</span>
    </p>
    """
  end

  defp status(%{phase: phase} = assigns) when phase in [:chatgpt, :running] do
    ~H"""
    <p
      :if={@phase == :chatgpt}
      id="agent-chatgpt-login-connected"
      class="flex items-center gap-2 text-base"
    >
      <span class="hero-check-circle size-5 shrink-0 text-success" />
      <span class="font-medium text-success">Connected to ChatGPT</span>
    </p>
    <p
      id="agent-chatgpt-login-running"
      class="flex items-center gap-2 text-base text-base-content"
    >
      <span class="hero-check-circle size-5 shrink-0 text-subtle" />
      <span class="min-w-0 break-words">{@name} is running.</span>
    </p>
    """
  end

  defp no_answer(assigns) do
    ~H"""
    <div class="space-y-2">
      <p id="agent-chatgpt-login-late" class="flex items-start gap-2 text-sm text-error">
        <span class="hero-exclamation-circle mt-0.5 size-4 shrink-0" />
        <span>{ConnectAiLive.claude_failure_text(:timeout)}</span>
      </p>
      <button
        id="agent-chatgpt-login-retry"
        type="button"
        phx-click="chatgpt_login_retry"
        class="btn btn-outline min-h-11"
      >
        Try again
      </button>
    </div>
    """
  end
end
