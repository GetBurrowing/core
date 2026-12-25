defmodule PlatformWeb.Components.ReplyFailureRow do
  @moduledoc """
  The chat row for a reply-failure notice (task 01a10322 stage 4): a
  `content_type: "system"` message with `metadata["kind"] == "reply_failure"`,
  posted by `Platform.Chat.ReplyFailure.notify/2` when an agent could not
  answer a message addressed to it.

  A system row, not a chat bubble (design canvas
  01a10325-8f2d-7001-b858-b92639451ceb): the agent's avatar at reduced
  opacity, the error icon, the notice's two lines, box radius, and `error` at
  low opacity as the ground tint.

  Everyone in the space sees both lines. What follows them depends on the
  viewer:

    * someone `Platform.Agents.NativeAgents.can_manage?/2` admits gets one
      action matching the cause (Log in / Start <Name> / Restart <Name> /
      Open <Name>), a link to the agent on Agent Resources, where the control
      itself is re-checked server-side;
    * everyone else reads "Someone who manages <Name> can fix this in Agent
      Resources."

  Restart is offered only when the agent's runtime is actually down (no
  heartbeat, `Platform.Chat.ReplyFailure.runtime_alive?/1` false) at render
  time. A runtime that is connected may be in the middle of long work, and a
  restart kills that work; such a row offers "Open <Name>" instead.

  A declined-chat notice (`cause: "chat_declined"`, task 01a1b20f) is one
  line, "<Name> doesn't take chat messages.", with no action and no
  hand-off: nothing is broken, so there is nothing to fix.
  """
  use Phoenix.Component
  use PlatformWeb, :verified_routes

  import Ecto.Query, only: [from: 2]
  import PlatformWeb.AvatarComponents, only: [agent_avatar: 1]

  alias Platform.Agents.{Agent, Burrow, NativeAgents}
  alias Platform.Chat.ReplyFailure
  alias Platform.Repo
  alias PlatformWeb.AgentUsageCopy

  @usage_causes Enum.map(ReplyFailure.usage_causes(), &Atom.to_string/1)

  attr :msg, :map, required: true
  # The viewing user's id; decides whether the action or the hand-off line
  # renders. A nil viewer (anonymous / embedded without a user) manages
  # nothing.
  attr :viewer_user_id, :string, default: nil
  # Whether the viewer is an install admin, from the page; nil asks here.
  attr :viewer_admin?, :boolean, default: nil

  # `PlatformWeb.CreditsOffer`'s value when the line is drawn. "Add credits" is drawn
  # unless it is nil. Whether it shows is up to `data-offer-credits` around the log: it
  # changes while the page is open, and the log's lines aren't drawn again for that.
  attr :offer_credits, :boolean, default: nil

  def row(assigns) do
    metadata = assigns.msg.metadata || %{}

    if metadata["cause"] in @usage_causes,
      do: usage_row(assigns),
      else: failure_row(assigns)
  end

  # A metered usage refusal (task 01a22e24 stage 4): ONE line, rendered for
  # the VIEWER's role from canvas 01a22e27 rev 9 ("Refusals in chat"). Only
  # root-org admins see amounts and the one action; members get the
  # ask-an-admin line. The posted content is the role-neutral record.
  defp usage_row(assigns) do
    metadata = assigns.msg.metadata || %{}
    agent = agent(assigns.msg, metadata["agent_id"])
    name = (agent && agent.name) || "This agent"
    cause = Enum.find(ReplyFailure.usage_causes(), &(Atom.to_string(&1) == metadata["cause"]))

    admin? =
      if is_nil(assigns.viewer_admin?),
        do: admin?(assigns.viewer_user_id),
        else: assigns.viewer_admin?

    copy =
      AgentUsageCopy.refusal(
        cause,
        name,
        if(admin?, do: :admin, else: :member),
        metadata["usage"] || %{}
      )

    assigns =
      assigns
      |> assign(:agent, agent)
      |> assign(:name, name)
      |> assign(:cause, metadata["cause"])
      |> assign(:copy, copy)
      |> assign(:admin?, admin?)
      |> assign(:action_label, AgentUsageCopy.action_label(copy.action))
      |> assign(
        :credits?,
        admin? and copy.action == :add_credits and not is_nil(assigns.offer_credits)
      )
      |> assign(
        :contact,
        if(copy.action == :contact_support, do: AgentUsageCopy.support_contact())
      )

    ~H"""
    <div
      data-role="reply-failure"
      data-cause={@cause}
      data-usage-role={if @admin?, do: "admin", else: "member"}
      role="status"
      class="my-1 flex items-start gap-3 rounded-box bg-error/10 px-3 py-3"
    >
      <div class="shrink-0 opacity-50">
        <.agent_avatar name={@name} avatar_url={@agent && @agent.avatar_url} size="md" />
      </div>
      <span class="hero-x-circle mt-0.5 size-5 shrink-0 text-error" aria-hidden="true" />
      <div class="min-w-0 flex-1 text-sm leading-5 text-base-content">
        <p class="font-semibold" data-role="usage-refusal-line">{@copy.text}</p>
        <p :if={@copy.note} data-role="usage-refusal-note">{@copy.note}</p>
        <.link
          :if={(@admin? && @copy.action in [:raise_limit, :resume]) || @credits?}
          navigate="/admin#agent-usage"
          data-role="usage-refusal-action"
          class={[
            "btn btn-sm btn-outline mt-2 min-h-11",
            @credits? && "hidden in-data-[offer-credits=true]:inline-flex"
          ]}
        >
          {@action_label}
        </.link>
        <a
          :if={@contact}
          href={@contact}
          data-role="usage-refusal-contact"
          class="btn btn-sm btn-outline mt-2 min-h-11"
        >
          {@action_label}
        </a>
      </div>
    </div>
    """
  end

  defp admin?(user_id) when is_binary(user_id), do: Platform.Tenancy.root_admin?(%{id: user_id})
  defp admin?(_), do: false

  defp failure_row(assigns) do
    metadata = assigns.msg.metadata || %{}
    agent = agent(assigns.msg, metadata["agent_id"])
    name = (agent && agent.name) || "This agent"
    cause = metadata["cause"]
    declined? = cause == "chat_declined"

    [line1, line2] =
      if declined?,
        do: [ReplyFailure.chat_declined_line(name), nil],
        else: lines(assigns.msg.content, name, cause)

    assigns =
      assigns
      |> assign(:agent, agent)
      |> assign(:name, name)
      |> assign(:cause, cause)
      |> assign(:line1, line1)
      |> assign(:line2, line2)
      |> assign(:declined?, declined?)
      |> assign(:can_manage?, NativeAgents.can_manage?(assigns.viewer_user_id, agent))
      |> assign(:native?, NativeAgents.managed?(agent))
      |> assign(:action_path, action_path(cause, agent))
      |> then(fn a ->
        # Only a manager's row has an action; only then is the runtime asked.
        down? = a.can_manage? and restart_cause?(cause) and not ReplyFailure.runtime_alive?(agent)
        assign(a, :runtime_down?, down?)
      end)

    ~H"""
    <div
      data-role="reply-failure"
      data-cause={@cause}
      role="status"
      class="my-1 flex items-start gap-3 rounded-box bg-error/10 px-3 py-3"
    >
      <div class="shrink-0 opacity-50">
        <.agent_avatar
          name={@name}
          avatar_url={@agent && @agent.avatar_url}
          size="md"
        />
      </div>
      <span class="hero-exclamation-circle mt-0.5 size-5 shrink-0 text-error" aria-hidden="true" />
      <div class="min-w-0 flex-1 text-sm leading-5 text-base-content">
        <p class="font-semibold">{@line1}</p>
        <p :if={@line2}>{@line2}</p>
        <.link
          :if={!@declined? && @can_manage? && @agent}
          navigate={@action_path}
          data-role="reply-failure-action"
          class={[
            "btn btn-sm mt-2",
            @cause in ["needs_login", "stopped"] && "btn-primary",
            @cause not in ["needs_login", "stopped"] && "btn-outline"
          ]}
        >
          {action_label(@cause, @name, @native?, @runtime_down?)}
        </.link>
        <p
          :if={!@declined? && !@can_manage?}
          data-role="reply-failure-handoff"
          class="mt-1 text-xs leading-4 text-subtle"
        >
          Someone who manages {@name} can fix this in Agents.
        </p>
      </div>
    </div>
    """
  end

  @doc """
  Where the action goes. Burrow's expired Claude login (`needs_login`) goes
  to `/setup/connect-ai`, the one screen that signs an agent in with a Claude
  Pro or Max plan (task 01a1b365); Agent Resources only takes an API key, so
  sending the owner there read as "the Anthropic login never comes up"
  (legacypie, 2026-11-11). Every other cause, and every other agent, goes to
  the agent on Agent Resources.
  """
  @spec action_path(String.t() | nil, Agent.t() | nil) :: String.t() | nil
  def action_path("needs_login", %Agent{} = agent) do
    if Burrow.burrow?(agent), do: ~p"/setup/connect-ai", else: ~p"/control/#{agent.slug}"
  end

  def action_path(_cause, %Agent{} = agent), do: ~p"/control/#{agent.slug}"
  def action_path(_cause, nil), do: nil

  @doc "The action a manager sees, by cause. Copy verbatim from the canvas."
  @spec action_label(String.t() | nil, String.t()) :: String.t()
  def action_label("needs_login", _name), do: "Log in"
  def action_label("stopped", name), do: "Start #{name}"
  def action_label("crashed", name), do: "Restart #{name}"
  def action_label(_unknown, name), do: "Open #{name}"

  @doc """
  The action for a native agent (`native? == true`): as `action_label/2`,
  except that an unknown cause offers Restart <Name>. A native agent that
  went silent with no cause anyone could name (stage 7 round 2, the no-reply
  watchdog) is fixed by a restart, which the install can do; "Open" named no
  fix. Deviation from the canvas's "Open Ada", recorded in the stage report.
  A federated agent keeps "Open <Name>": Burrow cannot restart it.
  """
  @spec action_label(String.t() | nil, String.t(), boolean()) :: String.t()
  def action_label(cause, name, true) when cause in ["needs_login", "stopped", "crashed"],
    do: action_label(cause, name)

  # A metered usage refusal (task 01a22e24 stage 3) is not fixed by a
  # restart; stage 4 renders its own action. Until then: Open <Name>.
  def action_label(cause, name, true) when cause in @usage_causes, do: action_label(cause, name)

  def action_label(_unknown, name, true), do: "Restart #{name}"
  def action_label(cause, name, _native?), do: action_label(cause, name)

  @doc """
  The action, given also whether the agent's runtime is down right now.
  A cause whose action would be Restart (`crashed`, or `unknown` for a native
  agent) offers "Open <Name>" while the runtime has a heartbeat: the agent
  may be busy, and a restart would kill its work in progress.
  """
  @spec action_label(String.t() | nil, String.t(), boolean(), boolean()) :: String.t()
  def action_label(cause, name, native?, runtime_down?) do
    case action_label(cause, name, native?) do
      "Restart " <> _ = restart -> if runtime_down?, do: restart, else: "Open #{name}"
      other -> other
    end
  end

  defp restart_cause?(cause),
    do: cause not in ["needs_login", "stopped", "chat_declined" | @usage_causes]

  # The posted text is the record of what was true when it was posted; fall
  # back to the canvas copy when the body is not the two-line shape.
  defp lines(content, name, cause) when is_binary(content) do
    case String.split(content, "\n", parts: 2) do
      [one, two] -> [one, two]
      _ -> canvas_lines(name, cause)
    end
  end

  defp lines(_content, name, cause), do: canvas_lines(name, cause)

  defp canvas_lines(name, cause) do
    cause_atom = Enum.find(ReplyFailure.causes(), :unknown, &(Atom.to_string(&1) == cause))
    [ReplyFailure.headline(name), ReplyFailure.cause_line(cause_atom, name)]
  end

  # `agent_id` is read from message metadata, which any message can carry, so
  # it is checked before it reaches Agent's strict UUIDv7 PK.
  # The log looks its agents up for all lines at once (`with_agents/1`).
  defp agent(%{notice_agent: %Agent{} = agent}, _id), do: agent
  defp agent(%{notice_agent: :gone}, _id), do: nil
  defp agent(_msg, id), do: load_agent(id)

  @doc "`messages` with the agent of each failure line, in one query, or none without any."
  @spec with_agents([Platform.Chat.Message.t()]) :: [Platform.Chat.Message.t()]
  def with_agents(messages) do
    ids =
      for %{metadata: %{"kind" => "reply_failure", "agent_id" => id}} <- messages,
          is_binary(id) and Platform.UUID.valid?(id),
          uniq: true,
          do: id

    if ids == [] do
      messages
    else
      agents = Map.new(Repo.all(from(a in Agent, where: a.id in ^ids)), &{&1.id, &1})

      Enum.map(messages, fn
        %{metadata: %{"kind" => "reply_failure"} = metadata} = msg ->
          %{msg | notice_agent: Map.get(agents, metadata["agent_id"], :gone)}

        msg ->
          msg
      end)
    end
  end

  defp load_agent(id) when is_binary(id) do
    if Platform.UUID.valid?(id), do: Repo.get(Agent, id)
  end

  defp load_agent(_), do: nil
end
