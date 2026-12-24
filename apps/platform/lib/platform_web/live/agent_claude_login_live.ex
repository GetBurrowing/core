defmodule PlatformWeb.AgentClaudeLoginLive do
  @moduledoc """
  `/control/:agent_slug/claude-login`: sign any Claude Code agent this install
  runs in with a Claude Pro or Max plan (issue #405).

  Until 2026-12-14 only Burrow could sign in with a plan, on Connect your AI
  (`PlatformWeb.ConnectAiLive`); every other agent's login pane said so and
  offered an API key. Nothing underneath required that: `AgentHost.
  claude_login_start/3` and `claude_login_submit/4` take any managed agent,
  and the agent host runs `claude auth login` as that agent. A member who
  added their own agent with Run on this server (legacypie, "Dough") clicked
  Log in, got a page that only refreshed, and was told to buy an API key.

  This page is the same two steps as Connect your AI's Claude card, for one
  agent: open claude.ai in a new tab, paste the code it shows. It renders
  `ConnectAiLive.claude_card/1` and drives it with the same events, so the
  card's ids, the `ConnectAiCode` hook and the "connect-ai-clear-code" push
  are shared. What differs is who may be here and which agent it is about:

    * the agent is read from the slug; it must be one this install runs on
      the Claude Code harness, or the page sends the viewer back to the
      agent's detail with a flash;
    * the viewer must be able to manage it (`NativeAgents.can_manage?/2`:
      its owner or a root admin), or likewise. `AgentHost` re-checks the
      same on every command, whatever this page decided.

  As on Connect your AI, the pasted code is wrapped in
  `Platform.AgentHost.LoginCode` at once and never assigned, logged or
  rendered; the sign-in URL lives only in this process; and the wait for the
  host runs in `start_async` with this process as the login's owner.
  """
  use PlatformWeb, :live_view

  alias Platform.AgentHost
  alias Platform.AgentHost.LoginCode
  alias Platform.Agents.{Agent, AgentRuntime, NativeAgents}
  alias Platform.Repo
  alias PlatformWeb.ConnectAiLive
  alias PlatformWeb.ControlCenter.NativeStatus

  @impl true
  def mount(%{"agent_slug" => slug}, _session, socket) do
    user = socket.assigns[:current_user_record]

    case Repo.get_by(Agent, slug: slug) do
      nil ->
        {:ok,
         socket
         |> put_flash(:error, "That agent was not found.")
         |> push_navigate(to: ~p"/control")}

      %Agent{} = agent ->
        mount_agent(socket, user, agent, harness(agent), NativeAgents.can_manage?(user, agent))
    end
  end

  defp mount_agent(socket, _user, agent, _harness, false) do
    {:ok,
     socket
     |> put_flash(:error, "Only someone who manages #{agent.name} can sign it in.")
     |> push_navigate(to: ~p"/control/#{agent.slug}")}
  end

  defp mount_agent(socket, _user, agent, harness, true) when harness != "claude_code" do
    {:ok,
     socket
     |> put_flash(:error, "#{agent.name} doesn't run Claude Code, so it has no Claude sign-in.")
     |> push_navigate(to: ~p"/control/#{agent.slug}")}
  end

  defp mount_agent(socket, _user, agent, "claude_code", true) do
    if connected?(socket), do: AgentHost.subscribe()

    socket =
      socket
      |> assign(:page_title, "#{agent.name} · Sign in to Claude")
      |> assign(:agent, agent)
      |> assign(:character?, Platform.Agents.Character.from_agent(agent) != nil)
      |> assign(:claude, ConnectAiLive.claude_idle())
      |> assign(:connected_at, nil)
      |> refresh()

    {:ok, maybe_start_claude(socket)}
  end

  defp harness(agent) do
    case NativeAgents.get_managed_runtime(agent) do
      %AgentRuntime{harness: harness} -> harness
      nil -> nil
    end
  end

  # Ask the host for a sign-in link as soon as the page is live and the
  # agent is not already running; a running agent is signed in.
  defp maybe_start_claude(
         %{assigns: %{running?: false, claude: %{link: :idle} = claude}} = socket
       ) do
    if connected?(socket) do
      send(self(), :claude_login_start)
      assign(socket, :claude, %{claude | link: :loading})
    else
      socket
    end
  end

  defp maybe_start_claude(socket), do: socket

  defp refresh(socket) do
    observed = AgentHost.status(socket.assigns.agent)

    socket
    |> assign(:observed, observed)
    |> assign(:running?, match?(%{state: :running}, observed))
    |> assign(:login_reason, login_reason(observed, socket.assigns[:connected_at]))
    |> assign(:host_connected?, AgentHost.connected?())
  end

  # The host's reason the agent needs a login (`NativeStatus.login_reason/1`).
  # After a sign-in here, only an observation NEWER than the connect counts:
  # the one from before the host restarted the agent still says it was at
  # the sign-in screen, which is not news.
  defp login_reason(observed, nil), do: NativeStatus.login_reason(observed)

  defp login_reason(%{observed_at: at} = observed, %DateTime{} = connected_at) do
    if DateTime.compare(at, connected_at) == :gt,
      do: NativeStatus.login_reason(observed),
      else: nil
  end

  defp login_reason(_observed, _connected_at), do: nil

  # ── Events: the same names as Connect your AI's Claude card ─────────

  @impl true
  def handle_event("claude_opened", _params, socket) do
    claude = socket.assigns.claude

    claude =
      if claude.link == :ready,
        do: %{claude | opened?: true, status: idle_unless_failed(claude.status)},
        else: claude

    {:noreply, assign(socket, :claude, claude)}
  end

  # The pasted code: wrapped at once, handed to the submit in a message, never
  # assigned. The field is cleared in the browser whatever happens.
  def handle_event("claude_submit", params, socket) do
    claude = socket.assigns.claude
    socket = push_event(socket, "connect-ai-clear-code", %{})

    if step_two_active?(claude) and claude.status != :connecting do
      case LoginCode.new(Map.get(params, "code")) do
        {:ok, code} ->
          send(self(), {:claude_submit, code})
          {:noreply, assign(socket, :claude, %{claude | status: :connecting})}

        {:error, :bad_code} ->
          {:noreply, assign(socket, :claude, %{claude | status: {:failed, :bad_code}})}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("claude_retry_link", _params, socket) do
    claude = socket.assigns.claude

    if claude.link == :unavailable do
      send(self(), :claude_login_start)
      {:noreply, assign(socket, :claude, %{claude | link: :loading})}
    else
      {:noreply, socket}
    end
  end

  def handle_event("claude_disconnect", _params, socket) do
    case AgentHost.claude_logout(socket.assigns.current_user_record, socket.assigns.agent) do
      :ok ->
        {:noreply,
         socket
         |> assign(:claude, ConnectAiLive.claude_idle())
         |> refresh()
         |> maybe_start_claude()}

      {:error, reason} ->
        claude = socket.assigns.claude

        {:noreply,
         assign(socket, :claude, %{
           claude
           | status: {:failed, ConnectAiLive.claude_reason(reason)}
         })}
    end
  end

  # Anything else is refused; only its name is logged, never its params.
  def handle_event(event, _params, socket) do
    require Logger
    Logger.warning("AgentClaudeLoginLive refused event #{inspect(event)}")
    {:noreply, socket}
  end

  @impl true
  def handle_info({:agent_host_status, _event}, socket) do
    {:noreply, socket |> refresh() |> maybe_start_claude()}
  end

  def handle_info(:claude_login_start, socket) do
    user = socket.assigns.current_user_record
    agent = socket.assigns.agent
    opts = [{:caller, self()} | ConnectAiLive.login_opts()]

    {:noreply,
     start_async(socket, :claude_link, fn -> AgentHost.claude_login_start(user, agent, opts) end)}
  end

  def handle_info({:claude_submit, %LoginCode{} = code}, socket) do
    user = socket.assigns.current_user_record
    agent = socket.assigns.agent
    opts = [{:caller, self()} | ConnectAiLive.login_opts()]

    {:noreply,
     start_async(socket, :claude_submit, fn ->
       AgentHost.claude_login_submit(user, agent, code, opts)
     end)}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  @impl true
  def handle_async(
        :claude_link,
        result,
        %{assigns: %{claude: %{link: :loading} = claude}} = socket
      ) do
    claude =
      case result do
        {:ok, {:ok, url}} ->
          %{claude | url: url, link: :ready}

        {:ok, {:error, reason}} ->
          %{claude | url: nil, link: :unavailable, why: ConnectAiLive.claude_reason(reason)}

        {:exit, _} ->
          %{claude | url: nil, link: :unavailable, why: :server}
      end

    {:noreply, assign(socket, :claude, claude)}
  end

  def handle_async(
        :claude_submit,
        result,
        %{assigns: %{claude: %{status: :connecting} = claude}} = socket
      ) do
    case result do
      {:ok, {:ok, login}} ->
        {:noreply,
         socket
         |> assign(:claude, %{claude | status: :connected, login: login})
         |> assign(:connected_at, DateTime.utc_now())
         |> refresh()}

      other ->
        reason =
          case other do
            {:ok, {:error, reason}} -> reason
            {:exit, _} -> :server
          end

        # The submit ended the pending login: fetch a fresh link for "Open
        # Claude sign-in again".
        send(self(), :claude_login_start)

        claude = %{
          claude
          | status: {:failed, ConnectAiLive.submit_failure(reason)},
            opened?: false,
            link: :loading,
            url: nil
        }

        {:noreply, assign(socket, :claude, claude)}
    end
  end

  # Stale: a retry started before the host answered.
  def handle_async(_name, _result, socket), do: {:noreply, socket}

  defp idle_unless_failed({:failed, _} = status), do: status
  defp idle_unless_failed(_status), do: :idle

  defp step_two_active?(%{opened?: true}), do: true
  defp step_two_active?(%{status: {:failed, _}}), do: true
  defp step_two_active?(%{status: :connecting}), do: true
  defp step_two_active?(_claude), do: false

  # ── Render ───────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    ~H"""
    <div class="h-full overflow-y-auto bg-base-100">
      <div class="mx-auto w-full max-w-[560px] px-4 pt-10 pb-[calc(2.5rem+env(safe-area-inset-bottom))]">
        <.link
          navigate={~p"/control/#{@agent.slug}"}
          id="agent-claude-login-back"
          class="inline-flex min-h-11 items-center gap-1 text-sm text-subtle underline-offset-2 hover:underline"
        >
          <span class="hero-arrow-left size-4" aria-hidden="true" /> {@agent.name}
        </.link>

        <%!-- Task 01a285ef stage 2: a builder character carries its strip here
             until it runs. --%>
        <div :if={@character? and !@running?} class="mt-4">
          <PlatformWeb.ControlCenter.CharacterWays.strip
            id="agent-claude-login-strip"
            name={@agent.name}
            agent={@agent}
          />
        </div>

        <h1 id="agent-claude-login-heading" class="mt-4 text-2xl font-semibold text-base-content">
          Sign {@agent.name} in to Claude
        </h1>
        <p id="agent-claude-login-subhead" class="mt-1 text-base text-base-content">
          Use your Claude Pro or Max plan. No API key needed. {@agent.name} restarts signed in.
        </p>

        <p
          :if={!@host_connected?}
          id="agent-claude-login-host-offline"
          class="mt-4 flex items-start gap-2 rounded-box border border-warning/40 bg-warning/10 p-4 text-sm text-base-content"
        >
          <span class="hero-exclamation-triangle mt-0.5 size-4 shrink-0 text-warning" />
          <span>
            This install's agent host is offline, so there is nothing to sign in right now.
            Try again once it is back.
          </span>
        </p>

        <section :if={@running? and @claude.status != :connected} class="mt-6">
          <p
            id="agent-claude-login-running"
            class="flex items-center gap-2 text-base text-base-content"
          >
            <span class="hero-check-circle size-5 shrink-0 text-success" />
            <span class="font-medium text-success">{@agent.name} is signed in and running.</span>
          </p>
          <button
            id="connect-ai-claude-disconnect"
            type="button"
            phx-click="claude_disconnect"
            class="btn btn-ghost btn-sm mt-2 min-h-11"
          >
            Disconnect
          </button>
        </section>

        <section :if={!@running? or @claude.status == :connected} class="mt-6 space-y-4">
          <ConnectAiLive.claude_card claude={@claude} />
          <p
            :if={@login_reason}
            id="agent-claude-login-reason"
            class="flex items-start gap-2 text-base text-base-content"
          >
            <span class="hero-exclamation-triangle mt-0.5 size-5 shrink-0 text-warning" />
            <span>{@login_reason}</span>
          </p>
          <p
            :if={@claude.status == :connected and !@running? and is_nil(@login_reason)}
            id="agent-claude-login-starting"
            class="flex items-center gap-2 text-base text-base-content"
          >
            <span class="hero-arrow-path size-5 shrink-0 animate-spin text-info" />
            <span class="font-medium text-info">{@agent.name} is starting...</span>
          </p>
          <p
            :if={@claude.status == :connected and @running?}
            id="agent-claude-login-done"
            class="flex items-center gap-2 text-base text-base-content"
          >
            <span class="hero-check-circle size-5 shrink-0 text-success" />
            <span class="font-medium text-success">{@agent.name} is running.</span>
          </p>
        </section>
      </div>
    </div>
    """
  end
end
