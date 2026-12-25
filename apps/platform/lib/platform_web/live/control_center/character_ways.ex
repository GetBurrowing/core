defmodule PlatformWeb.ControlCenter.CharacterWays do
  @moduledoc """
  How a character will run (task 01a285ef stage 2; direction canvas
  01a285f7 rev 4): the ways this install offers this person, the "How
  <Name> will run" fieldset, the final button's label, and the character
  strip that rides across the top of every connect screen.

  ## Ways by install kind

  | Install                          | Ways, in preselection order        |
  |----------------------------------|------------------------------------|
  | hosted, credits on               | `metered`, `install`, `federate`   |
  | hosted, credits off              | `credits`, `install`               |
  | hosted, usage suspended          | none; the stopped row              |
  | self-hosted, agent host connected| `install`, `federate`              |
  | self-hosted, no agent host       | `federate`                         |

  `credits` (buy credits first, task 01a29583 stage 6) is offered only to whom
  `Platform.Hosting.CreditPurchases.offer_buy?/2` lets buy; while an unpaid invoice
  is what stands in the way, such a person gets the stopped row beside `install`.
  On a hosted install `install` is "Run it on a subscription": both of its ways run
  here, so where doesn't tell them apart.

  `install`, `metered` and `credits` need the agent host connected
  (`Platform.AgentHost.connected?/0`); without it they are not offered.
  Core has no desktop connect flow, so there is no desktop row. The
  install kind is `Platform.Hosting.AgentUsage.hosting_state/0`; `:pending`
  (credits on, no gateway token yet) reads as credits off.

  A person who may not add agents (`Access.Agents.may_add?/1` false, e.g.
  a member under "Admins only") is offered no way to run a new agent. For
  an agent that exists (`options/2` with the agent) the gate is
  `Access.Agents.may_connect?/2`: its owner may connect it under any
  setting, but `install` and `metered` also need `may_add?/1` (a native
  runtime spends the install's host and credits), so under "Admins only"
  a member owner is offered `federate` alone.

  Every way with a runtime ends in an agent its creator owns
  (`Platform.Agents.Character.create/3`), so the sign-in line is always the
  owned one ("uses your subscription").
  """
  use Phoenix.Component

  import PlatformWeb.AgentPortrait, only: [agent_portrait: 1]

  alias Platform.Access.Agents, as: AccessAgents
  alias Platform.Access.Scope
  alias Platform.AgentHost
  alias Platform.Hosting.{AgentUsage, CreditPurchases}
  alias PlatformWeb.AgentUsageCopy, as: Copy
  alias PlatformWeb.Components.CreditsCard
  alias PlatformWeb.ControlCenter.MeteredPicker
  alias PlatformWeb.CreditsBuying

  @type way :: String.t()

  @doc """
  The ways open to `scope` on this install: `%{ways: [way], stopped:
  nil | %{name: text, line: text, action: nil | %{label, href}}, admin?: boolean,
  may_add?: boolean, linked?: boolean, payment: state | nil}`. `admin?` is
  `Access.Agents.may_create_ownerless?/1` (who may "Save for later"); `linked?`
  picks the names of the ways. `payment` is the state of a payment under way where the
  `credits` way is open: it then says that, and offers nothing to buy. `store_app`: where the page runs, as for
  `CreditPurchases.offer_buy?/2`.
  """
  @spec options(Scope.t(), Platform.Agents.Agent.t() | nil, boolean() | nil) :: map()
  def options(scope, agent \\ nil, store_app \\ nil)

  def options(%Scope{} = scope, agent, store_app) do
    admin? = AccessAgents.may_create_ownerless?(scope)
    may_add? = may_open?(scope, agent)
    kind = AgentUsage.hosting_state()
    host? = AgentHost.connected?()
    off? = kind in [:credits_off, :pending]
    user_id = scope.actor && scope.actor.id
    buy? = off? and host? and CreditPurchases.buys_here?(user_id, store_app)
    purchase = CreditPurchases.view()

    invoice? =
      off? and host? and purchase.suspended? and
        CreditPurchases.may_buy?(user_id)

    {ways, stopped?} = ways_for(kind, host?, buy?)
    {ways, stopped?} = native_ways(scope, agent, ways, stopped? or invoice?)

    %{
      ways: if(may_add?, do: ways, else: []),
      stopped: if(may_add? and stopped?, do: stopped_line(kind, admin?), else: nil),
      admin?: admin?,
      may_add?: may_add?,
      linked?: kind != :self_hosted,
      payment: if(buy? and CreditPurchases.settling?(purchase.state), do: purchase.state)
    }
  end

  # A new agent answers to "who can add agents"; an agent that already
  # exists answers to `may_connect?/2`, so under "Admins only" its owner
  # still sees the ways to connect it (task 01a285ef stage 4).
  defp may_open?(scope, nil), do: AccessAgents.may_add?(scope)
  defp may_open?(scope, agent), do: AccessAgents.may_connect?(scope, agent)

  # Running an existing agent on this install spends the install's host and
  # credits, so it is adding too (`NativeAgents.connect/3` refuses it with
  # `:adding_restricted`): one who may connect the agent but not add agents
  # (a member owner under "Admins only") is offered only "Connect an agent
  # you run", and no install-run stop line.
  defp native_ways(_scope, nil, ways, stopped?), do: {ways, stopped?}

  defp native_ways(scope, _agent, ways, stopped?) do
    if AccessAgents.may_add?(scope),
      do: {ways, stopped?},
      else: {Enum.reject(ways, &(&1 in ["credits", "install", "metered"])), false}
  end

  @doc """
  True when `scope` may add an agent but the builder could not end in one
  for them: no way open, no stop to explain, and no "Save for later" (not
  an admin). Hosted with agent credits off and no agent host is the case.
  The Add entry is locked with `noway_entry_line/0` from the start rather
  than letting them walk the builder to a final step with no button (task
  01a285ef stage 4).
  """
  @spec builder_noway?(Scope.t()) :: boolean()
  def builder_noway?(%Scope{} = scope) do
    AccessAgents.may_add?(scope) and not AccessAgents.may_create_ownerless?(scope) and
      match?(%{ways: [], stopped: nil}, options(scope))
  end

  def builder_noway?(_), do: false

  @doc "The B-noway line on a locked Add entry, before any agent has a name."
  def noway_entry_line,
    do: "No way to run a new agent is open to you right now. Ask an admin to set one up."

  @doc """
  The ways an install kind offers, and whether its install-run way is stopped.
  `buy?`: whether credits are bought here (`CreditPurchases.buys_here?/2`).
  """
  @spec ways_for(atom(), boolean(), boolean()) :: {[way()], boolean()}
  def ways_for(:on, true, _buy?), do: {["metered", "install", "federate"], false}
  def ways_for(:on, false, _buy?), do: {["federate"], false}
  def ways_for(:suspended, _host?, _buy?), do: {[], true}

  def ways_for(kind, true, buy?) when kind in [:credits_off, :pending],
    do: {if(buy?, do: ["credits"], else: []) ++ ["install"], false}

  def ways_for(kind, false, _buy?) when kind in [:credits_off, :pending], do: {[], false}

  def ways_for(_self_hosted, true, _buy?), do: {["install", "federate"], false}
  def ways_for(_self_hosted, false, _buy?), do: {["federate"], false}

  # 01a22e24's stop line for this role. Suspension is the only stop known
  # without asking the gateway; the picker reads the balance's own stops.
  defp stopped_line(:suspended, true), do: %{name: way_name("install"), line: invoice_line()}
  # Where buying would be.
  defp stopped_line(_credits_off, true), do: %{name: way_name("credits"), line: invoice_line()}

  defp stopped_line(_kind, false),
    do: %{
      name: way_name("install"),
      line: Copy.stopped_line(:suspended, :unavailable, :member)
    }

  # No button: there is nowhere in Burrow to pay an invoice.
  defp invoice_line do
    {line, action} = Copy.panel_stop(:unavailable, nil, true)
    line <> " " <> Copy.ends_line(action)
  end

  @doc """
  The `Character.create/3` way of a way id (`"metered"` needs its model).
  `"credits"` saves the character without a runtime: it gets one after the purchase.
  """
  @spec to_way(String.t(), String.t() | nil) :: term()
  def to_way("install", _model), do: :native
  def to_way("federate", _model), do: :federate
  def to_way(w, _model) when w in ["none", "credits"], do: :none

  def to_way("metered", model) when is_binary(model) and model != "",
    do: {:native, :metered, model}

  def to_way(_, _), do: :invalid

  @doc "A way's name; `linked?` on an install linked to Burrow Cloud."
  def way_name(way, linked? \\ false)
  def way_name(w, _linked?) when w in ["credits", "metered"], do: "Run it on Burrow credits"
  def way_name("install", true), do: "Run it on a subscription"
  def way_name("install", false), do: "Run it on this install"
  def way_name("federate", _linked?), do: "Connect an agent you run"

  @doc "The line under a way. `payment`: the state of a payment under way (`options/3`)."
  def way_line(way, name, payment \\ nil)

  def way_line("credits", _name, payment) when not is_nil(payment),
    do: CreditsCard.payment_line(payment)

  def way_line("install", name, _payment),
    do: "Sign in with Claude next. #{name} uses your subscription."

  def way_line("credits", name, _payment), do: "Buy credits next, then pick a model for #{name}."

  def way_line("metered", name, _payment), do: "Pick a model next. " <> credits_line(name)

  def way_line("federate", name, _payment),
    do:
      "For an agent already running on your computer or server. It takes #{name}'s name and face."

  @doc "Who pays for an agent on credits; the agent's page says it too."
  def credits_line(name), do: "#{name} uses Burrow credits."

  @doc """
  The final button's label for the selected way (nil: Save for later, and so for credits
  while a payment is under way).
  """
  def button_label("install", _name), do: "Next: sign in"
  def button_label("credits", _name), do: "Next: buy credits"
  def button_label("metered", _name), do: "Next: pick a model"
  def button_label("federate", _name), do: "Next: connect your agent"
  def button_label(_none, name), do: "Save #{name} for later"

  @doc "The admin line when the install has no way to run agents."
  def none_line(name),
    do: "This install has no way to run agents yet. Set one up, then connect #{name}."

  @doc "The member line when no way is open to them (B-noway)."
  def noway_line(name),
    do: "No way to connect #{name} is open to you right now. Ask an admin to set one up."

  @doc """
  The federate result's WebSocket URL, from the endpoint's real URL config
  (`PlatformWeb.Endpoint.struct_url/0`: scheme, host, port and path), with
  http mapped to ws and https to wss. A default port is left out. Takes the
  `%URI{}` for tests.
  """
  @spec ws_url(URI.t()) :: String.t()
  def ws_url(uri \\ PlatformWeb.Endpoint.struct_url()) do
    base = String.trim_trailing(uri.path || "", "/")

    URI.to_string(%URI{
      scheme: if(uri.scheme == "https", do: "wss", else: "ws"),
      host: uri.host,
      port: uri.port,
      path: base <> "/runtime/ws"
    })
  end

  # ── Components ─────────────────────────────────────────────────────

  @doc """
  The character strip: the face and name just built, and "Not connected
  yet", on base-200. The face is decorative (`alt=""`); the name wraps.
  Pass `agent`, or a builder map `b` (and an upload `entry` if any).
  """
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :agent, :any, default: nil
  attr :portrait, :string, default: nil
  attr :color, :string, default: nil
  attr :status, :string, default: "Not connected yet"

  def strip(assigns) do
    ~H"""
    <div
      id={@id}
      tabindex="-1"
      data-role="character-strip"
      class="flex items-center gap-3 rounded-box bg-base-200 px-4 py-3 text-base-content"
    >
      <.agent_portrait
        agent={@agent}
        portrait={@portrait}
        color={@color}
        name=""
        size={40}
        class="shrink-0"
      />
      <div class="min-w-0 flex-1">
        <p data-role="character-strip-name" class="break-words font-medium">{@name}</p>
        <p data-role="character-strip-status" class="text-sm">{@status}</p>
      </div>
    </div>
    """
  end

  @doc """
  The "How <Name> will run" fieldset: one native radio per way, each
  described by its line, then the stopped row (aria-disabled, its line as
  the description, its action a separate button after it).
  """
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :ways, :list, required: true
  attr :selected, :string, default: nil
  attr :stopped, :map, default: nil
  attr :linked?, :boolean, default: false
  attr :payment, :atom, default: nil, doc: "`options/3`"

  def fieldset(assigns) do
    ~H"""
    <fieldset id={@id} data-role="character-ways" class="space-y-1 text-left text-base-content">
      <legend class="mb-1 text-base font-semibold">How {@name} will run</legend>
      <div :for={w <- @ways} class="flex items-start gap-3 py-1.5" data-way={w}>
        <input
          type="radio"
          name="way"
          value={w}
          id={"#{@id}-#{w}"}
          checked={w == @selected}
          aria-describedby={"#{@id}-#{w}-line"}
          class="radio radio-primary radio-sm mt-1 shrink-0"
        />
        <label for={"#{@id}-#{w}"} class="min-w-0 flex-1 cursor-pointer">
          <span class="block font-medium">{way_name(w, @linked?)}</span>
          <span id={"#{@id}-#{w}-line"} class="block text-sm">
            {way_line(w, @name, @payment)}
          </span>
        </label>
      </div>
      <div :if={@stopped} class="flex flex-wrap items-start gap-3 py-1.5" data-way="stopped">
        <input
          type="radio"
          name="way_stopped"
          value="stopped"
          id={"#{@id}-stopped"}
          disabled
          aria-disabled="true"
          aria-describedby={"#{@id}-stopped-line"}
          class="radio radio-sm mt-1 shrink-0"
        />
        <label for={"#{@id}-stopped"} class="min-w-0 flex-1">
          <span class="block font-medium">{@stopped.name}</span>
          <span id={"#{@id}-stopped-line"} class="block text-sm">{@stopped.line}</span>
        </label>
      </div>
    </fieldset>
    """
  end

  @doc """
  The metered model step: the gateway's offer (`MeteredPicker.model_list/1`,
  field `model`), then the picker's blocked line if any, and Retry where the models
  couldn't be loaded (`retry` is its event, `target` its component, `retry_class` its
  look). While a retry runs, the button stays, so that the focus has a place.
  """
  attr :id, :string, required: true
  attr :picker, :map, required: true
  attr :retry, :string, required: true
  attr :retry_class, :string, default: "btn btn-outline"
  attr :target, :any, default: nil

  def model_choices(assigns) do
    assigns = assign(assigns, :blocked, MeteredPicker.blocked_reason(assigns.picker))

    ~H"""
    <div data-role="character-models" class="space-y-1 text-left text-base-content">
      <MeteredPicker.model_list id={@id} name="model" picker={@picker}>
        <p :if={@picker.status == :loading} class="text-sm">Loading models…</p>
      </MeteredPicker.model_list>
      <div role="status">
        <p :if={@blocked && @picker.status != :loading} id={"#{@id}-blocked"} class="text-sm">
          {@blocked}
          <MeteredPicker.add_credits picker={@picker} />
          <MeteredPicker.contact_support picker={@picker} />
        </p>
      </div>
      <.retry
        :if={@picker.status == :failed or (@picker.status == :loading and @picker.retried?)}
        id={"#{@id}-retry"}
        event={@retry}
        class={@retry_class}
        busy?={@picker.status == :loading}
        target={@target}
      />
    </div>
    """
  end

  attr :id, :string, required: true
  attr :event, :string, required: true
  attr :class, :string, default: "btn btn-outline"
  attr :busy?, :boolean, required: true
  attr :target, :any, default: nil

  defp retry(assigns) do
    ~H"""
    <button
      id={@id}
      type="button"
      phx-click={@event}
      phx-target={@target}
      class={[@class, "min-h-11", @busy? && "btn-disabled"]}
      aria-disabled={@busy? && "true"}
    >
      Retry
    </button>
    """
  end

  @doc """
  The federate result: the strip, then the runtime id, the token (shown
  once) and the WebSocket URL, each with Copy, then Done.
  """
  attr :id, :string, required: true
  attr :agent, :any, required: true
  attr :runtime_id, :string, required: true
  attr :token, :string, required: true
  attr :ws_url, :string, required: true
  attr :done, :string, default: "character_connect_close"

  def federate_result(assigns) do
    ~H"""
    <div id={@id} class="space-y-4 text-base-content" data-role="character-federate-result">
      <.strip id={"#{@id}-strip"} name={@agent.name} agent={@agent} />
      <h2 class="text-lg font-semibold">Connect your agent</h2>
      <p class="text-sm">
        Give your agent these three values. When it connects, it takes {@agent.name}'s name and face.
      </p>
      <p class="rounded-box border border-warning/40 bg-warning/10 p-3 text-sm font-medium">
        Save the token now. It can't be shown again.
      </p>
      <.copy_field id={"#{@id}-runtime-id"} label="Runtime ID" value={@runtime_id} />
      <.copy_field id={"#{@id}-token"} label="Token" value={@token} />
      <.copy_field id={"#{@id}-ws-url"} label="WebSocket URL" value={@ws_url} />
      <button
        id={"#{@id}-done"}
        type="button"
        phx-click={@done}
        class="btn btn-primary min-h-11 w-full"
      >
        Done
      </button>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :value, :string, required: true

  defp copy_field(assigns) do
    ~H"""
    <div>
      <p id={"#{@id}-label"} class="text-sm font-semibold">{@label}</p>
      <div class="mt-1 flex items-center gap-2">
        <code
          id={@id}
          aria-labelledby={"#{@id}-label"}
          class="min-w-0 flex-1 select-all break-all rounded-lg bg-base-200 px-3 py-2 font-mono text-sm"
        >
          {@value}
        </code>
        <button
          type="button"
          id={"#{@id}-copy"}
          phx-hook="CopyToClipboard"
          data-clipboard-text={@value}
          class="btn btn-ghost btn-sm min-h-11 shrink-0"
          aria-label={"Copy #{@label}"}
        >
          Copy
        </button>
      </div>
    </div>
    """
  end

  @doc """
  The way chooser and its connect screens for a saved agent (B-choose),
  as a modal over the Control Center: `connect` is `%{phase: :choose |
  :pick_model | :federated, agent, ...}`.

  `buying` (`PlatformWeb.CreditsBuying`) puts the credits card above the ways: here
  it is how to buy, so there is no `credits` way beside it, and it says how a payment
  is going.
  """
  attr :connect, :map, required: true
  attr :buying, :map, default: nil

  def connect_modal(assigns) do
    ~H"""
    <div
      id="character-connect"
      class="fixed inset-0 z-50 flex items-end justify-center bg-base-content/40 sm:items-center"
      phx-window-keydown="character_connect_close"
      phx-key="Escape"
    >
      <div
        id="character-connect-dialog"
        role="dialog"
        aria-modal="true"
        aria-labelledby="character-connect-title"
        phx-hook="KeepFocus"
        data-focus="character-connect-model-form character-connect-strip"
        class="max-h-full w-full max-w-lg overflow-y-auto rounded-t-box bg-base-100 p-5 text-base-content sm:rounded-box"
      >
        <h2 id="character-connect-title" class="sr-only">Connect {@connect.agent.name}</h2>
        <%= case @connect.phase do %>
          <% :federated -> %>
            <.federate_result
              id="character-connect-federate"
              agent={@connect.agent}
              runtime_id={@connect.runtime_id}
              token={@connect.token}
              ws_url={@connect.ws_url}
            />
          <% :pick_model -> %>
            <form
              id="character-connect-model-form"
              phx-change="character_connect_model_pick"
              phx-submit="character_connect_model"
              tabindex="-1"
              class="space-y-4 outline-none"
            >
              <.strip id="character-connect-strip" name={@connect.agent.name} agent={@connect.agent} />
              <.model_choices
                id="character-connect-models"
                picker={@connect.picker}
                retry="character_connect_retry"
              />
              <div class="flex flex-wrap items-center justify-end gap-2">
                <button
                  id="character-connect-back"
                  type="button"
                  phx-click="character_connect_back"
                  class="btn btn-ghost min-h-11"
                >
                  Back
                </button>
                <button
                  id="character-connect-submit"
                  type="submit"
                  class={[
                    "btn btn-primary min-h-11",
                    MeteredPicker.blocked_reason(@connect.picker) && "btn-disabled"
                  ]}
                  aria-disabled={to_string(MeteredPicker.blocked_reason(@connect.picker) != nil)}
                >
                  Bring {@connect.agent.name} to life
                </button>
              </div>
            </form>
          <% :choose -> %>
            <form
              id="character-connect-form"
              phx-change="character_connect_pick"
              phx-submit="character_connect_submit"
              class="space-y-4"
            >
              <.strip id="character-connect-strip" name={@connect.agent.name} agent={@connect.agent} />
              <p :if={@connect.refusal} id="character-connect-refusal" role="alert" class="text-sm">
                {@connect.refusal}
              </p>
              <CreditsCard.card
                id="character-credits"
                buying={card_buying(@buying, @connect)}
                heading="h3"
                add?={false}
                focus="character-connect-strip"
                class="rounded-box border border-edge bg-base-100 p-4"
              />
              <%!-- Credits are on, their key isn't here yet. --%>
              <div :if={@connect.pending} id="character-connect-pending" class="space-y-2">
                <p role="status" class="text-sm text-base-content">
                  {if @connect.pending == :late, do: "Couldn't load models.", else: "Loading models…"}
                </p>
                <.retry
                  :if={@connect.pending == :late or @connect.retried?}
                  id="character-connect-pending-retry"
                  event="character_connect_retry"
                  busy?={@connect.pending != :late}
                />
              </div>
              <.fieldset
                :if={@connect.ways != [] or @connect.stopped}
                id="character-connect-ways"
                name={@connect.agent.name}
                ways={@connect.ways}
                selected={@connect.way}
                stopped={@connect.stopped}
                linked?={@connect.linked?}
              />
              <p
                :if={@connect.ways == [] and is_nil(@connect.stopped)}
                id="character-connect-noway"
                class="text-sm"
              >
                {noway_line(@connect.agent.name)}
              </p>
              <div class="flex flex-wrap items-center justify-end gap-2">
                <button
                  id="character-connect-back"
                  type="button"
                  phx-click="character_connect_close"
                  class="btn btn-ghost min-h-11"
                >
                  Back
                </button>
                <button
                  :if={@connect.way}
                  id="character-connect-submit"
                  type="submit"
                  class="btn btn-primary min-h-11"
                >
                  {button_label(@connect.way, @connect.agent.name)}
                </button>
              </div>
            </form>
        <% end %>
      </div>
    </div>
    """
  end

  # Buying is offered here where the `credits` way would be, and the way back from it
  # is this agent's chooser.
  defp card_buying(nil, _connect), do: nil

  defp card_buying(buying, %{agent: agent, buy?: buy?}) do
    %{
      buying
      | href: CreditsBuying.buy_href(chooser_path(agent)),
        offer?: if(buying.credits_on?, do: buying.offer?, else: buy?)
    }
  end

  @doc "The address of a saved agent's way chooser."
  def chooser_path(agent), do: "/control/#{agent.slug}?connect=1"

  @doc """
  The Not connected yet row on a saved character's detail (B-unconnected):
  the strip and, for whoever may connect it, Connect.
  """
  attr :agent, :any, required: true
  attr :can_connect?, :boolean, default: false

  def unconnected(assigns) do
    ~H"""
    <div id="character-unconnected" class="flex flex-wrap items-center gap-3">
      <div class="min-w-0 flex-1">
        <.strip id="character-unconnected-strip" name={@agent.name} agent={@agent} />
      </div>
      <button
        :if={@can_connect?}
        id="character-connect-open"
        type="button"
        phx-click="character_connect_open"
        class="btn btn-primary min-h-11 shrink-0"
      >
        Connect
      </button>
      <p :if={!@can_connect?} id="character-unconnected-line" class="w-full text-sm text-base-content">
        {@agent.name} can't reply until it's connected.
      </p>
    </div>
    """
  end
end
