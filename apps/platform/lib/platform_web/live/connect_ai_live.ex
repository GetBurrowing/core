defmodule PlatformWeb.ConnectAiLive do
  @moduledoc """
  `/setup/connect-ai`: "Connect your AI", the first screen a new install's
  owner sees after the hand-over's "Open Burrow" (task 01a10315 stage 5;
  design canvas 01a13c97-98c6-7000-91f3-96b8ccfe8af4, screen 3).

  The owner picks the subscription their agent uses, and the screen connects
  ONE native agent named Burrow (`Platform.Agents.Burrow`) with it, on the
  provider chosen here (task 01a19505). Both subscriptions are one card of two
  numbered steps (task 01a1b365; design canvas
  01a1b366-20c1-7000-955d-92234ae5dc57):

    * **ChatGPT (Codex)**: Codex's own device login. Step 1 opens OpenAI's
      sign-in page in a new tab; step 2 shows the one-time code the agent host
      read from `codex login --device-auth` (`NativeLogin.login_view/1`). The
      screen subscribes to agent-host state, so it turns to "connected" by
      itself: the person never comes back to press a button.
    * **Claude Pro or Max**: the owner's own Claude sign-in, for their own
      agent on this install. Choosing it starts the agent's own `claude auth
      login` on the agent host (`AgentHost.claude_login_start/3`), so step 1
      is one click on a plain link to Anthropic's page, in a new tab. Step 2
      takes the code that page shows: a `phx-submit`-only form (no keystroke
      reaches the server) whose masked field never has a `value`. The `code`
      param (filtered from logs by `:filter_parameters`) is wrapped in a
      `Platform.AgentHost.LoginCode` at once and never assigned, the field is
      cleared in the browser (`ConnectAiCode` hook), and
      `AgentHost.claude_login_submit/4` hands it to the pending login.
      The pending login is bound to the process that started it, so start and
      submit both name this view as the login's owner (`caller:`), each after
      the screen has rendered its "waiting" line (`send(self(), ...)`), while
      the wait for the host's answer (up to 35 s) runs in a `start_async`
      task: the view keeps answering clicks meanwhile. Every submit ends the
      pending login, so a failure fetches a fresh sign-in link. An agent with
      a saved API key stays on the key (`NativeLogin.login_view/2` answers
      `:api_key`).
    * **API key**: not one of the choices; a quiet "Have an API key instead?"
      link under them shows the form. An Anthropic API key is saved through
      `Platform.Agents.NativeLogin.put_api_key/3` exactly as the agent's
      Control Center pane does. The field has no `value` and the key never
      enters an assign; `api_key_shape/1` refuses anything else.

    * **OpenAI-compatible endpoint** (task 01a2337d stage 4): not one of the
      choices either; a quiet "Use your own model server instead?" link shows
      a form of base URL, model id and an optional key
      (`Platform.Agents.EndpointCheck.validate/1`: http/https only, no
      userinfo, trimmed). "Test connection" makes one real chat-completions
      request from core (`EndpointCheck.run/3`, in a `start_async` task) and
      shows the reply's length and latency, or a fixed, redacted reason.
      "Save and connect" is refused until a test of EXACTLY the submitted
      values passed: the view keeps only a salted MAC of what it tested,
      never the key. Then `Burrow.connect_endpoint/3` stores the endpoint on
      the runtime and the key in the Vault (`NativeLogin.put_endpoint_key/3`)
      and restarts Burrow. Like the API key, the key field never has a
      `value` and the key never enters an assign, a flash or a log line
      (`api_key` is in `:filter_parameters`). Offered only on a self-hosted
      install (`endpoint_offered?/0`): a hosted, credit-plan install meters
      agents through the usage gateway, which has no chat-completions wire
      for this harness yet.

  No provider page is ever framed (no iframe anywhere); sign-in opens in a new
  tab (`target="_blank" rel="noopener noreferrer"`). An event this page does
  not handle is refused, and only its name is logged.

  The option order is `config :platform, PlatformWeb.ConnectAiLive,
  provider_order:` (the experiment surface; default ChatGPT first). An
  `:api_key` entry is accepted and ignored for the choices.
  `claude_login_timeout_ms:` there shortens the waits on the agent host.

  While Burrow runs on the install's starter allowance
  (`Burrow.Starter.active?/1`) this page still shows the choices with none
  selected, and a link back to the conversation, and does NOT start anything
  on mount: only an
  explicit choice (`select`, `save_api_key`) calls `Burrow.ensure/2`, which
  retires the starter. Opening the page from the conversation must not swap
  Burrow off the allowance by itself.

  ## A hosted install leads with Burrow credits (task 01a29583 stage 5)

  On an install linked to Burrow Cloud the card "Burrow credits"
  (`PlatformWeb.Components.ConnectCredits`) comes first: buy, wait, pick a model,
  connected, in one place and without a reload. The other choices follow as plain
  rows. Nothing is selected and nothing starts by itself: opening the page is no
  choice. An agent that already runs on its owner's own plan keeps the "connected"
  page. "Connect" is `Burrow.connect_metered/2`.

  In a phone app with credits off there is no card and the page looks as it does
  on an install without Burrow Cloud (`CreditPurchases.offer_buy?/2`). Before the
  page has connected it isn't known where it runs, so it shows its heading alone.

  When the agent is first seen running,
  `Burrow.GettingStarted.ensure_getting_started/2`
  opens the "Getting started" space (once per agent) and the screen offers
  "Go to Getting started" as its next step.

  ## Authorization — defence in depth

  The route sits in the `:admin` live_session (`ModuleGate` maps this view to
  the `:admin` module), and the mount re-checks `Tenancy.root_admin?/1`, as
  the first user of a new install is (the bootstrap-admin fallback in
  `Platform.Tenancy`). `AgentHost` checks `NativeAgents.can_manage?/2` again
  on every Claude login call.
  """
  use PlatformWeb, :live_view

  require Logger

  alias Platform.AgentHost
  alias Platform.AgentHost.LoginCode
  alias Platform.AgentHost.Condition
  alias Platform.Agents.{AgentRuntime, Burrow, EndpointCheck, NativeAgents, NativeLogin}
  alias Platform.Agents.Burrow.{GettingStarted, Starter}
  alias Platform.Hosting.{AgentUsage, CloudLink}
  alias Platform.Tenancy
  alias PlatformWeb.Components.ConnectCredits
  alias PlatformWeb.ControlCenter.MeteredPicker
  alias PlatformWeb.CreditsBuying

  @default_order [:codex, :api_key, :claude_subscription, :openai_compatible]
  @choices [:codex, :claude_subscription]
  @device_url "https://auth.openai.com/codex/device"

  @labels %{
    codex: "ChatGPT (Codex)",
    api_key: "API key",
    claude_subscription: "Claude Pro or Max",
    openai_compatible: "OpenAI-compatible endpoint"
  }

  # The endpoint card's state (task 01a2337d stage 4). `base_url` and `model`
  # are re-rendered into the form; the key never is, and never sits here.
  # `check`: :idle, :testing, {:ok, %{latency_ms, reply_chars}} or
  # {:error, reason}. `tested` is the salted MAC of the values whose test
  # passed (`pending` while one runs); Save compares it with the submitted
  # values' MAC.
  @endpoint_idle %{
    base_url: "",
    model: "",
    errors: %{},
    check: :idle,
    tested: nil,
    pending: nil,
    saved?: false,
    save_error: nil
  }

  # The Claude card's state. `link`: :idle (no sign-in link asked for yet),
  # :loading, :ready or :unavailable, and `why` it is unavailable: a
  # `claude_reason/1` key (:host_outdated when the agent host predates Claude
  # login, :not_connected, :forbidden, :busy, :timeout, :refused, else
  # :server). `status`: :idle, :connecting, {:failed, key} with a
  # `claude_reason/1` key, or :connected. `login` is a submit's
  # `%{account, plan}`. Never the code.
  @claude_idle %{url: nil, link: :idle, why: :server, opened?: false, status: :idle, login: nil}

  @doc false
  def claude_idle, do: @claude_idle

  @doc "The configured option order, unknown entries dropped, missing ones appended."
  @spec provider_order() :: [atom()]
  def provider_order do
    configured =
      :platform
      |> Application.get_env(__MODULE__, [])
      |> Keyword.get(:provider_order, @default_order)
      |> Enum.filter(&(&1 in @default_order))
      |> Enum.uniq()

    configured ++ (@default_order -- configured)
  end

  @doc "The subscriptions offered as choices, in `provider_order/0`: never `:api_key`."
  @spec choices() :: [atom()]
  def choices, do: Enum.filter(provider_order(), &(&1 in @choices))

  @doc "An option's label."
  def label(option), do: Map.fetch!(@labels, option)

  @doc """
  Is the OpenAI-compatible endpoint offered on this install? Only on a
  self-hosted one: `Platform.Hosting.AgentUsage.hosting_state/0` is
  `:self_hosted` exactly when the install is not linked to Burrow Cloud. A
  hosted (credit-plan) install meters its agents through the usage gateway,
  whose only OpenAI-shaped route is the Responses wire Codex uses; metering
  this harness needs a chat-completions wire there first (a separate ticket).
  Never makes a request.
  """
  @spec endpoint_offered?() :: boolean()
  def endpoint_offered?, do: AgentUsage.hosting_state() == :self_hosted

  @impl true
  def mount(params, session, socket) do
    user = socket.assigns[:current_user_record]

    if Tenancy.root_admin?(user) do
      order = choices()
      agent = Burrow.get()
      offered? = endpoint_offered?()
      linked? = AgentUsage.hosting_state() != :self_hosted
      if connected?(socket), do: AgentHost.subscribe()
      # Credits may have been bought or switched on since the last poll.
      if connected?(socket) and linked?, do: CloudLink.refresh_async()

      socket =
        socket
        |> assign(:page_title, "Connect your AI")
        |> assign(:order, order)
        |> assign(:endpoint_offered?, offered?)
        |> assign(:linked?, linked?)
        |> assign(:connected?, connected?(socket))
        |> assign(:selected, initial_selection(agent, order, offered?, linked?))
        |> assign(:endpoint, saved_endpoint(agent))
        |> assign(:endpoint_salt, :crypto.strong_rand_bytes(32))
        |> assign(:agent, agent)
        |> assign(:key_error, nil)
        |> assign(:key_saved?, false)
        |> assign(:claude, @claude_idle)
        |> assign(:space, nil)
        |> assign(:passkey_url, passkey_url(session))
        |> assign(:picker, nil)
        |> assign(:connecting, nil)
        |> CreditsBuying.init(params, "/setup/connect-ai")
        |> load_models()
        |> refresh()

      {:ok, maybe_start_selected(socket)}
    else
      {:ok, redirect(socket, to: "/access-denied?module=admin")}
    end
  end

  # Stage 6 round 2: an owner who arrived through the hand-over link signed
  # in with pocket-id's one-time code and has no passkey yet. pocket-id has no
  # "add a passkey, then return" page (its add-passkey screen always ends on
  # its own /settings/account), so the hand-over lands HERE and this card
  # links to that page in a new tab, the only place a passkey for the
  # sign-in host can be created.
  @doc false
  def passkey_url(%{"signed_in_with_link" => true}) do
    case Application.get_env(:platform, :oidc, [])[:issuer] do
      issuer when is_binary(issuer) and issuer != "" ->
        String.trim_trailing(issuer, "/") <> "/settings/account"

      _ ->
        nil
    end
  end

  def passkey_url(_session), do: nil

  # An existing Burrow agent decides the option shown first; otherwise the
  # first choice. A Claude Code agent with a saved key shows the key, which
  # wins over a subscription.
  defp initial_selection(nil, _order, _offered?, true), do: nil
  defp initial_selection(nil, order, _offered?, false), do: hd(order)

  # On the starter allowance nothing is selected: a pre-checked radio would
  # swallow the owner's click on it (no change event), and nothing may start.
  # The same on agent credits (task 01a29eec): a selection calls
  # `Burrow.ensure/2`, which leaves them, and opening the page is no choice.
  # On a linked install only a running agent's own plan is shown, for the
  # "connected" page to name it.
  defp initial_selection(agent, order, offered?, linked?) do
    if Starter.active?(agent) or NativeLogin.metered?(agent) or
         (linked? and not Burrow.running?(agent)),
       do: nil,
       else: selection_for_harness(agent, order, offered?)
  end

  defp selection_for_harness(agent, order, offered?) do
    case Burrow.harness(agent) do
      "codex" ->
        :codex

      "claude_code" ->
        if NativeLogin.api_key_set?(agent), do: :api_key, else: :claude_subscription

      "openai_compatible" when offered? ->
        :openai_compatible

      _ ->
        hd(order)
    end
  end

  # Both subscriptions start the agent when shown on a connected mount: Codex
  # for its code, Claude for its sign-in link. An API key waits for the key.
  defp maybe_start_selected(%{assigns: %{selected: option}} = socket)
       when option in @choices do
    if connected?(socket),
      do: socket |> ensure_agent(option) |> maybe_start_claude(),
      else: socket
  end

  defp maybe_start_selected(socket), do: socket

  # The offer and this month's usage, beside the page. A list that is here stays
  # until the new one is, and for good if the read fails. Credits that are on
  # without their token (`:pending`) are about to work: still loading.
  defp load_models(%{assigns: %{buying: %{credits_on?: true, offer?: offer?}}} = socket) do
    # Before the balance is asked for: the card takes the balance as the newer.
    refusal = AgentUsage.last_refusal()

    picker =
      socket.assigns.picker || Map.put(MeteredPicker.loading(true, offer?), :refusal, refusal)

    socket = assign(socket, :picker, picker)

    if connected?(socket) and AgentUsage.hosting_state() != :pending,
      do:
        start_async(socket, :credit_models, fn ->
          Map.put(MeteredPicker.load(true, offer?), :refusal, refusal)
        end),
      else: socket
  end

  defp load_models(socket), do: assign(socket, :picker, nil)

  # The endpoint Burrow already runs on, to show in the form; never the key.
  defp saved_endpoint(agent) do
    case agent && Burrow.harness(agent) == "openai_compatible" &&
           AgentRuntime.endpoint(NativeAgents.get_managed_runtime(agent)) do
      %{"base_url" => base_url, "model" => model} ->
        %{@endpoint_idle | base_url: base_url, model: model}

      _ ->
        @endpoint_idle
    end
  end

  defp ensure_agent(socket, option) do
    user = socket.assigns.current_user_record

    case Burrow.ensure(user.id, Burrow.harness_for(option)) do
      {:ok, agent} -> socket |> assign(:agent, agent) |> refresh()
      {:error, _reason} -> assign(socket, :failure, :not_created)
    end
  end

  # Ask for a Claude sign-in link when the Claude card is showing, the agent
  # is not running and no link has been asked for. The start itself runs in
  # `handle_info(:claude_login_start, _)`, in this process (the pending login
  # is bound to it), after this render.
  defp maybe_start_claude(
         %{
           assigns: %{
             selected: :claude_subscription,
             running?: false,
             login: %{kind: :claude_subscription},
             claude: %{link: :idle} = claude
           }
         } = socket
       ) do
    send(self(), :claude_login_start)
    assign(socket, :claude, %{claude | link: :loading})
  end

  defp maybe_start_claude(socket), do: socket

  @impl true
  def handle_event("select", %{"provider" => provider}, socket) do
    case Enum.find(socket.assigns.order, &(Atom.to_string(&1) == provider)) do
      nil ->
        {:noreply, socket}

      option ->
        socket =
          socket
          |> assign(:selected, option)
          |> assign(:key_error, nil)
          |> assign(:claude, @claude_idle)
          |> ensure_agent(option)
          |> maybe_start_claude()

        {:noreply, socket}
    end
  end

  def handle_event("credits_model", params, %{assigns: %{picker: %{} = picker}} = socket),
    do: {:noreply, assign(socket, :picker, MeteredPicker.change(picker, params))}

  def handle_event(
        "credits_show_all",
        %{"provider" => provider},
        %{assigns: %{picker: %{} = picker}} = socket
      ),
      do: {:noreply, assign(socket, :picker, MeteredPicker.show_all(picker, provider))}

  def handle_event("credits_models_retry", _params, socket),
    do: {:noreply, socket |> assign(:picker, nil) |> load_models()}

  # "Connect": a model from the list this page shows, while it shows one.
  def handle_event("credits_connect", %{"model" => model}, socket) do
    %{buying: buying, agent: agent, picker: picker, connecting: connecting} = socket.assigns

    if connecting != :connecting and ConnectCredits.shown?(buying) and
         ConnectCredits.step(buying, agent, picker) == :pick and
         Enum.any?(picker.models, &(&1["model"] == model)) do
      user_id = socket.assigns.current_user_record.id

      {:noreply,
       socket
       |> assign(:connecting, :connecting)
       |> assign(:picker, %{picker | selected: model})
       |> start_async(:credits_connect, fn -> Burrow.connect_metered(user_id, model) end)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("show_api_key", _params, socket) do
    {:noreply, socket |> assign(:selected, :api_key) |> assign(:key_error, nil)}
  end

  def handle_event("save_api_key", params, socket) do
    value = get_in(params, ["api_key", "value"])
    user = socket.assigns.current_user_record

    # Refuse a non-key before creating anything.
    with :ok <- NativeLogin.api_key_shape(trim(value)),
         {:ok, agent} <- Burrow.ensure(user.id, "claude_code"),
         :ok <- NativeLogin.put_api_key(user.id, agent, value) do
      _ = AgentHost.restart_agent(agent)

      {:noreply,
       socket
       |> assign(:agent, agent)
       |> assign(:key_error, nil)
       |> assign(:key_saved?, true)
       |> refresh()}
    else
      {:error, :invalid_api_key} ->
        {:noreply,
         assign(
           socket,
           :key_error,
           "That is not an Anthropic API key. It starts with sk-ant- and has no spaces."
         )}

      {:error, _reason} ->
        {:noreply, assign(socket, :key_error, "Could not save the API key. Try again.")}
    end
  end

  def handle_event("show_endpoint", _params, %{assigns: %{endpoint_offered?: true}} = socket) do
    {:noreply, socket |> assign(:selected, :openai_compatible) |> assign(:key_error, nil)}
  end

  # The form, both buttons (`action` is the submitter's name). The key is
  # read from the params, used, and dropped: it is never assigned. Refused
  # outright on an install that does not offer the endpoint.
  def handle_event(
        "endpoint_submit",
        params,
        %{assigns: %{endpoint_offered?: true, selected: :openai_compatible}} = socket
      ) do
    fields = Map.get(params, "endpoint")
    fields = if is_map(fields), do: fields, else: %{}
    state = socket.assigns.endpoint

    shown = %{
      state
      | base_url: shown_url(text_field(fields, "base_url")),
        model: text_field(fields, "model"),
        save_error: nil
    }

    with false <- state.check == :testing,
         {:ok, endpoint, key} <- EndpointCheck.validate(fields) do
      shown = %{shown | errors: %{}}

      case Map.get(params, "action") do
        "save" -> {:noreply, endpoint_save(socket, shown, endpoint, key)}
        _test -> {:noreply, endpoint_test(socket, shown, endpoint, key)}
      end
    else
      true -> {:noreply, socket}
      {:error, errors} -> {:noreply, assign(socket, :endpoint, %{shown | errors: errors})}
    end
  end

  def handle_event("claude_opened", _params, socket) do
    claude = socket.assigns.claude

    claude =
      if claude.link == :ready,
        do: %{claude | opened?: true, status: idle_unless_failed(claude.status)},
        else: claude

    {:noreply, assign(socket, :claude, claude)}
  end

  # The pasted code. It is wrapped at once and handed to the submit in a
  # message (a LoginCode prints as `#LoginCode<redacted>`); the raw param goes
  # no further than `LoginCode.new/1` and is never assigned, logged or
  # rendered. The field is cleared in the browser whatever happens.
  def handle_event("claude_submit", params, socket) do
    claude = socket.assigns.claude
    socket = push_event(socket, "connect-ai-clear-code", %{})

    if claude_step_two_active?(claude) and claude.status != :connecting do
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

  def handle_event("claude_disconnect", _params, %{assigns: %{agent: %{} = agent}} = socket) do
    case AgentHost.claude_logout(socket.assigns.current_user_record, agent) do
      :ok ->
        {:noreply,
         socket
         |> assign(:claude, @claude_idle)
         |> refresh()
         |> maybe_start_claude()}

      {:error, reason} ->
        claude = socket.assigns.claude
        {:noreply, assign(socket, :claude, %{claude | status: {:failed, claude_reason(reason)}})}
    end
  end

  def handle_event("retry", _params, socket) do
    socket =
      case socket.assigns.agent do
        nil when is_nil(socket.assigns.selected) ->
          refresh(socket)

        nil ->
          ensure_agent(socket, socket.assigns.selected)

        agent ->
          _ = AgentHost.restart_agent(agent)
          refresh(socket)
      end

    {:noreply, socket}
  end

  # Any event this page does not handle is refused here, and only its NAME is
  # logged (the control_center_live.ex pattern). Without this clause an
  # unknown event crashed the view, and the crash report printed the event's
  # params verbatim, `:filter_parameters` notwithstanding: a Claude code sent
  # to a made-up event would have landed in the log.
  def handle_event(event, _params, socket) do
    Logger.warning("[ConnectAiLive] refused unknown event #{inspect(event)}")
    {:noreply, socket}
  end

  # One test, in a task: the view keeps answering meanwhile. The key goes into
  # the task's closure for that one request and nowhere else.
  defp endpoint_test(socket, state, endpoint, key) do
    mac = endpoint_mac(socket, endpoint, key)

    socket
    |> assign(:endpoint, %{state | check: :testing, tested: nil, pending: mac, saved?: false})
    |> start_async(:endpoint_test, fn -> EndpointCheck.run(endpoint, key) end)
  end

  # Save only what a passing test tested, value for value.
  defp endpoint_save(socket, state, endpoint, key) do
    mac = endpoint_mac(socket, endpoint, key)

    cond do
      not match?({:ok, _}, state.check) ->
        assign(socket, :endpoint, %{
          state
          | save_error: "Run Test connection first. Nothing is saved until the test passes."
        })

      state.tested != mac ->
        assign(socket, :endpoint, %{
          state
          | save_error: "The settings changed since the last test. Test the connection again."
        })

      true ->
        user = socket.assigns.current_user_record

        case Burrow.connect_endpoint(user.id, endpoint, key) do
          {:ok, agent} ->
            socket
            |> assign(:agent, agent)
            |> assign(:endpoint, %{state | saved?: true})
            |> refresh()

          {:error, _reason} ->
            assign(socket, :endpoint, %{
              state
              | save_error: "Could not save the endpoint. Try again."
            })
        end
    end
  end

  # A salted MAC of exactly what was tested. The salt is this view's own,
  # so the value means nothing outside it; the key itself is never kept.
  defp endpoint_mac(socket, endpoint, key) do
    :crypto.mac(
      :hmac,
      :sha256,
      socket.assigns.endpoint_salt,
      :erlang.term_to_binary({endpoint["base_url"], endpoint["model"], key})
    )
  end

  # A URL with userinfo is refused, and not echoed back into the field: the
  # part before the @ may be a password.
  defp shown_url(url) do
    case URI.parse(url) do
      %URI{userinfo: userinfo} when is_binary(userinfo) -> ""
      _ -> url
    end
  end

  defp text_field(fields, name) do
    case Map.get(fields, name) do
      value when is_binary(value) -> String.trim(value)
      _ -> ""
    end
  end

  @impl true
  def handle_info({:agent_host_status, _event}, socket) do
    # Read afresh where another admin may have put it on credits meanwhile.
    agent = if socket.assigns.linked?, do: Burrow.get(), else: socket.assigns.agent

    {:noreply,
     socket
     |> assign(:agent, agent || Burrow.get())
     |> refresh()
     |> maybe_start_claude()}
  end

  # Credits or a payment moved on (`CreditsBuying` has read it already).
  def handle_info(:hosting_entitlement, socket), do: {:noreply, load_models(socket)}

  # The host takes up to 35 s to answer a login start or a code (it runs
  # `claude auth login` as the agent). Waiting here blocked this process, so
  # the page could answer nothing meanwhile: picking another option did
  # nothing, and a reload restarted the wait (legacypie, 2026-11-12). The
  # wait runs in a task; this view stays the login's owner (`caller:`).
  def handle_info(
        :claude_login_start,
        %{assigns: %{selected: :claude_subscription, agent: %{} = agent}} = socket
      ) do
    user = socket.assigns.current_user_record
    opts = [{:caller, self()} | login_opts()]

    {:noreply,
     start_async(socket, :claude_link, fn -> AgentHost.claude_login_start(user, agent, opts) end)}
  end

  def handle_info(
        {:claude_submit, %LoginCode{} = code},
        %{assigns: %{selected: :claude_subscription, agent: %{} = agent}} = socket
      ) do
    user = socket.assigns.current_user_record
    opts = [{:caller, self()} | login_opts()]

    {:noreply,
     start_async(socket, :claude_submit, fn ->
       AgentHost.claude_login_submit(user, agent, code, opts)
     end)}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  # Credits went off meanwhile: no list.
  @impl true
  def handle_async(:credit_models, _result, %{assigns: %{picker: nil}} = socket),
    do: {:noreply, socket}

  def handle_async(:credit_models, result, %{assigns: %{picker: picker}} = socket) do
    picker =
      case {result, picker} do
        {{:ok, %{status: :failed} = loaded}, %{status: :ready}} -> keep_list(picker, loaded)
        {{:ok, loaded}, _} -> keep_choice(loaded, picker)
        {{:exit, _}, %{status: :ready}} -> picker
        {{:exit, _}, _} -> %{picker | status: :failed}
      end

    {:noreply, assign(socket, :picker, picker)}
  end

  def handle_async(:credits_connect, {:ok, {:ok, agent}}, socket) do
    {:noreply,
     socket
     |> assign(:connecting, nil)
     |> assign(:agent, agent)
     |> assign(:selected, nil)
     |> refresh()}
  end

  # The reason is for the log: the offer may have changed, so it is read again.
  def handle_async(:credits_connect, result, socket) do
    case result do
      {:ok, {:error, reason}} when is_atom(reason) ->
        Logger.warning("[ConnectAiLive] connecting to credits failed: #{reason}")

      _ ->
        Logger.warning("[ConnectAiLive] connecting to credits failed")
    end

    {:noreply, socket |> assign(:connecting, :failed) |> load_models()}
  end

  # A link answer lands only on a card still waiting for one: a switch to
  # another option (or a retry) in the meantime made it stale.
  def handle_async(
        :claude_link,
        result,
        %{assigns: %{selected: :claude_subscription, claude: %{link: :loading} = claude}} = socket
      ) do
    claude =
      case result do
        {:ok, {:ok, url}} ->
          %{claude | url: url, link: :ready}

        {:ok, {:error, reason}} ->
          %{claude | url: nil, link: :unavailable, why: claude_reason(reason)}

        {:exit, _} ->
          %{claude | url: nil, link: :unavailable, why: :server}
      end

    {:noreply, assign(socket, :claude, claude)}
  end

  def handle_async(
        :claude_submit,
        result,
        %{assigns: %{selected: :claude_subscription, claude: %{status: :connecting} = claude}} =
          socket
      ) do
    case result do
      {:ok, {:ok, login}} ->
        claude = %{claude | status: :connected, login: login}
        {:noreply, socket |> assign(:claude, claude) |> refresh()}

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
          | status: {:failed, submit_failure(reason)},
            opened?: false,
            link: :loading,
            url: nil
        }

        {:noreply, assign(socket, :claude, claude)}
    end
  end

  def handle_async(
        :endpoint_test,
        result,
        %{assigns: %{endpoint: %{check: :testing} = state}} = socket
      ) do
    state =
      case result do
        {:ok, {:ok, outcome}} -> %{state | check: {:ok, outcome}, tested: state.pending}
        {:ok, {:error, reason}} -> %{state | check: {:error, reason}, tested: nil}
        _exit -> %{state | check: {:error, :unreachable}, tested: nil}
      end

    {:noreply, assign(socket, :endpoint, %{state | pending: nil})}
  end

  # Stale: the card moved on (another option picked, a retry started) before
  # the host answered.
  def handle_async(_name, _result, socket), do: {:noreply, socket}

  # The models couldn't be read again; what was read of the balance still counts.
  defp keep_list(picker, %{usage: usage, refusal: refusal}),
    do: %{picker | refusal: refusal, usage: if(is_map(usage), do: usage, else: picker.usage)}

  defp keep_choice(loaded, %{selected: selected, expanded: expanded}),
    do: MeteredPicker.change(%{loaded | expanded: expanded}, %{"model" => selected})

  # `claude_login_timeout_ms:` in this module's config shortens the wait on
  # the agent host (tests); otherwise `AgentHost`'s own defaults apply.
  @doc false
  def login_opts do
    case Keyword.get(Application.get_env(:platform, __MODULE__, []), :claude_login_timeout_ms) do
      ms when is_integer(ms) and ms > 0 -> [timeout: ms]
      _ -> []
    end
  end

  @doc false
  def submit_failure(reason), do: claude_reason(reason)

  # From an `AgentHost` Claude login error (start, submit or logout) to the
  # key `claude_failure_text/1` says it with. Shared by this screen and
  # `PlatformWeb.AgentClaudeLoginLive`. Anything not named here, a host
  # `:failed` included, is `:server`.
  @doc false
  def claude_reason(reason) when reason in [:bad_code, :no_session], do: :bad_code

  def claude_reason(reason)
      when reason in [
             :no_subscription,
             :host_outdated,
             :not_connected,
             :busy,
             :timeout,
             :refused,
             :forbidden
           ],
      do: reason

  def claude_reason(reason) when reason in [:not_managed, :unsupported_harness], do: :forbidden
  def claude_reason(_reason), do: :server

  defp idle_unless_failed({:failed, _} = status), do: status
  defp idle_unless_failed(_status), do: :idle

  defp claude_step_two_active?(%{opened?: true}), do: true
  defp claude_step_two_active?(%{status: {:failed, _}}), do: true
  defp claude_step_two_active?(%{status: :connecting}), do: true
  defp claude_step_two_active?(_claude), do: false

  defp trim(value) when is_binary(value), do: String.trim(value)
  defp trim(value), do: value

  # Everything the page shows about the agent, read fresh. On the first
  # observation of `running`, the Getting started space is ensured.
  defp refresh(socket) do
    agent = socket.assigns.agent
    observed = agent && AgentHost.status(agent)
    running? = match?(%{state: :running}, observed)

    socket
    |> assign(:observed, observed)
    |> assign(:condition, Condition.of(observed))
    |> assign(:host_connected?, AgentHost.connected?())
    |> assign(:running?, running?)
    |> assign(:login, agent && NativeLogin.login_view(agent, socket.assigns.claude.login))
    |> assign(:failure, failure(agent, observed))
    |> maybe_getting_started(agent, running?)
  end

  defp failure(nil, _observed), do: if(AgentHost.connected?(), do: nil, else: :host_offline)

  defp failure(_agent, observed) do
    cond do
      not AgentHost.connected?() ->
        :host_offline

      match?(%{state: :crashed}, observed) ->
        # An openai_compatible agent that could not start says why (task 01a2337d).
        case Condition.of(observed) do
          {kind, reason} -> {:condition, kind, reason}
          nil -> {:crashed, observed[:detail]}
        end

      true ->
        nil
    end
  end

  defp maybe_getting_started(socket, agent, true) do
    case socket.assigns[:space] do
      nil ->
        # Seat Burrow in Help & feedback once it runs (task 01a1b678 stage 3).
        # A no-op on an install without that channel.
        _ = Platform.Sharing.HelpChannel.ensure_agent(agent)

        case GettingStarted.ensure_getting_started(agent, socket.assigns.current_user_record) do
          {:ok, space} -> assign(socket, :space, space)
          {:error, _} -> socket
        end

      _space ->
        socket
    end
  end

  defp maybe_getting_started(socket, _agent, _running?), do: socket

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign(:agent_name, (assigns.agent && assigns.agent.name) || Burrow.name())
      |> assign(:starter?, Starter.active?(assigns.agent))
      |> assign(:credits?, ConnectCredits.shown?(assigns.buying))

    assigns =
      assign(
        assigns,
        :done?,
        assigns.running? and not is_nil(assigns.space) and not assigns.starter? and
          is_nil(assigns.condition) and
          not (assigns.credits? and NativeLogin.metered?(assigns.agent))
      )

    ~H"""
    <div class="h-full overflow-y-auto bg-base-100">
      <div class="mx-auto w-full max-w-[560px] px-4 pt-10 pb-[calc(2.5rem+env(safe-area-inset-bottom))]">
        <div
          :if={@passkey_url}
          id="connect-ai-passkey"
          class="mb-6 space-y-2 rounded-box border border-edge p-4"
        >
          <p class="flex items-center gap-2 text-base font-semibold text-base-content">
            <span class="hero-finger-print size-5 shrink-0" /> Sign in faster next time
          </p>
          <p class="text-sm text-subtle">
            Use Face ID, Touch ID or your device unlock to sign in next time.
          </p>
          <a
            id="connect-ai-passkey-link"
            href={@passkey_url}
            target="_blank"
            rel="noopener noreferrer"
            class="btn btn-outline min-h-11"
          >
            Set up Face ID or device unlock
          </a>
        </div>
        <div :if={@done?} id="connect-ai-connected" class="space-y-4">
          <h1 class="text-2xl font-semibold text-base-content">Your AI is connected</h1>
          <p id="connect-ai-status" class="flex items-center gap-2 text-base text-base-content">
            <span class="hero-check-circle size-5 shrink-0 text-neutral" />
            {@agent_name} is connected.
          </p>
          <.claude_connected
            :if={@selected == :claude_subscription and match?(%{kind: :claude_subscription}, @login)}
            login={@login}
          />
          <p
            :if={@selected == :openai_compatible}
            id="connect-ai-endpoint-connected"
            class="flex items-center gap-2 text-base"
          >
            <span class="hero-check-circle size-5 shrink-0 text-success" />
            <span class="font-medium text-success">
              Connected to {@endpoint.model} at {endpoint_host(@endpoint.base_url)}
            </span>
          </p>
          <p
            :if={@selected == :codex}
            id="connect-ai-codex-connected"
            class="flex items-center gap-2 text-base"
          >
            <span class="hero-check-circle size-5 shrink-0 text-success" />
            <span class="font-medium text-success">Connected to ChatGPT</span>
          </p>
          <p class="text-base text-subtle">
            {@agent_name} is waiting for you in Getting started, to help you finish setting up.
          </p>
          <.link
            id="connect-ai-getting-started"
            navigate={~p"/chat/#{@space.slug}"}
            class="btn btn-primary min-h-11"
          >
            Go to Getting started
          </.link>
        </div>

        <%!-- Until the page has connected it isn't known what it may offer. --%>
        <div :if={!@done? and @linked? and !@connected?} class="space-y-6">
          <h1 class="text-2xl font-semibold text-base-content">Connect your AI</h1>
          <p id="connect-ai-loading" role="status" class="text-base text-secondary">Loading…</p>
        </div>

        <div :if={!@done? and (@connected? or !@linked?)} class="space-y-6">
          <h1 :if={@credits?} class="text-2xl font-semibold text-base-content">Connect your AI</h1>
          <h1 :if={!@credits?} class="text-base font-semibold text-base-content">
            Which subscription do you use?
          </h1>
          <.link
            :if={@starter? and @space}
            id="connect-ai-back-to-getting-started"
            navigate={~p"/chat/#{@space.slug}"}
            class="text-sm text-base-content underline underline-offset-2 hover:no-underline"
          >
            Back to Getting started
          </.link>

          <ConnectCredits.card
            :if={@credits?}
            buying={@buying}
            agent={@agent}
            picker={@picker}
            connecting={@connecting}
            space={@space}
          />
          <p :if={@credits?} id="connect-ai-or" class="text-sm text-secondary">
            Or use something you already have
          </p>

          <div class="space-y-2">
            <form
              :if={@credits?}
              id="connect-ai-options"
              phx-change="select"
              class="divide-y divide-edge border-y border-edge"
            >
              <label
                :for={option <- @order}
                id={"connect-ai-option-#{option}"}
                data-provider={option}
                class="flex min-h-11 cursor-pointer items-center gap-3 rounded-sm px-1 py-2 text-base text-base-content has-focus-visible:outline-2 has-focus-visible:outline-base-content"
              >
                <input
                  type="radio"
                  name="provider"
                  value={option}
                  checked={@selected == option}
                  class="sr-only"
                />
                <span class={["min-w-0 flex-1", @selected == option && "font-semibold"]}>
                  {label(option)}
                </span>
                <span
                  class={[
                    "size-5 shrink-0",
                    if(@selected == option, do: "hero-chevron-down", else: "hero-chevron-right")
                  ]}
                  aria-hidden="true"
                />
              </label>
            </form>
            <form :if={!@credits?} id="connect-ai-options" phx-change="select" class="space-y-3">
              <label
                :for={option <- @order}
                id={"connect-ai-option-#{option}"}
                data-provider={option}
                class={[
                  "flex min-h-11 cursor-pointer items-center gap-3 rounded-box border bg-base-100 p-4 text-base text-base-content",
                  if(@selected == option,
                    do: "border-primary ring-2 ring-primary",
                    else: "border-edge"
                  )
                ]}
              >
                <input
                  type="radio"
                  name="provider"
                  value={option}
                  checked={@selected == option}
                  class="radio radio-primary"
                />
                <span>{label(option)}</span>
              </label>
            </form>
            <button
              :if={@selected != :api_key}
              id="connect-ai-api-key-link"
              type="button"
              phx-click="show_api_key"
              class="min-h-11 cursor-pointer text-sm text-base-content underline underline-offset-2 hover:no-underline"
            >
              Have an API key instead?
            </button>
            <button
              :if={@endpoint_offered? and @selected != :openai_compatible}
              id="connect-ai-endpoint-link"
              type="button"
              phx-click="show_endpoint"
              class="block min-h-11 cursor-pointer text-sm text-base-content underline underline-offset-2 hover:no-underline"
            >
              Use your own model server instead?
            </button>
          </div>

          <.failure_block
            :if={@failure && (@selected || @agent || !@linked?)}
            failure={@failure}
            agent_name={@agent_name}
          />

          <section :if={@selected == :codex} id="provider-panel-codex" class="space-y-4">
            <ol
              id="connect-ai-codex-card"
              class="divide-y divide-edge overflow-hidden rounded-box border border-edge bg-base-100"
            >
              <li id="connect-ai-codex-step-1" class="flex">
                <.step_rail n={1} />
                <div class="min-w-0 flex-1 space-y-2 p-4">
                  <p class="text-base font-medium text-base-content">Sign in to ChatGPT.</p>
                  <a
                    id="connect-ai-codex-open"
                    href={device_href(@login)}
                    target="_blank"
                    rel="noopener noreferrer"
                    class={["btn", if(@credits?, do: "btn-outline", else: "btn-primary"), "min-h-11"]}
                  >
                    Open ChatGPT sign-in
                  </a>
                  <p class="text-sm text-subtle">Opens in a new tab.</p>
                </div>
              </li>
              <li id="connect-ai-codex-step-2" class="flex">
                <.step_rail n={2} />
                <div class="min-w-0 flex-1 space-y-2 p-4">
                  <p class="text-base font-medium text-base-content">Enter this code there:</p>
                  <div
                    id="connect-ai-code-callout"
                    class="flex items-center gap-2 rounded-box border border-info/40 bg-info/10 p-4 text-base-content"
                  >
                    <%= if code = device_code(@login) do %>
                      <span
                        id="connect-ai-code"
                        class="min-w-0 flex-1 font-mono text-sm tracking-widest"
                      >
                        {code}
                      </span>
                      <button
                        type="button"
                        id="connect-ai-code-copy"
                        phx-hook="CopyToClipboard"
                        data-clipboard-text={code}
                        class="btn btn-ghost btn-sm min-h-11 shrink-0"
                      >
                        Copy
                      </button>
                    <% else %>
                      <span id="connect-ai-code-pending" class="flex-1 text-sm text-base-content">
                        Getting a fresh code...
                      </span>
                    <% end %>
                  </div>
                  <p class="text-sm text-subtle">
                    A code lasts 15 minutes. A new one appears here by itself if it runs out.
                  </p>
                  <.status_line :if={is_nil(@failure)} running?={@running?} agent_name={@agent_name} />
                </div>
              </li>
            </ol>
          </section>

          <section :if={@selected == :api_key} id="provider-panel-api_key" class="space-y-3">
            <p class="text-base text-base-content">
              Paste an Anthropic API key. {@agent_name} uses it to run Claude Code.
            </p>
            <form
              id="connect-ai-api-key-form"
              phx-submit="save_api_key"
              autocomplete="off"
              class="space-y-2"
            >
              <label class="block">
                <span class="mb-1 block text-sm font-medium text-base-content">API key</span>
                <%!-- No `value`, ever: the key is never sent back to the page. --%>
                <input
                  id="connect-ai-api-key-input"
                  type="password"
                  name="api_key[value]"
                  autocomplete="off"
                  spellcheck="false"
                  class="input input-bordered w-full min-h-11 font-mono"
                  required
                />
              </label>
              <p :if={@key_error} id="connect-ai-api-key-error" class="text-sm text-error">
                {@key_error}
              </p>
              <p class="text-xs text-subtle">Stored encrypted.</p>
              <button id="connect-ai-api-key-save" type="submit" class="btn btn-primary min-h-11">
                Save and connect
              </button>
            </form>
            <.status_line
              :if={@key_saved? and is_nil(@failure)}
              running?={@running?}
              agent_name={@agent_name}
            />
          </section>

          <.endpoint_panel
            :if={@selected == :openai_compatible and @endpoint_offered?}
            endpoint={@endpoint}
            condition={@condition}
            failure={@failure}
            running?={@running?}
            agent_name={@agent_name}
          />

          <section
            :if={@selected == :claude_subscription}
            id="provider-panel-claude_subscription"
            class="space-y-4"
          >
            <div class="space-y-1">
              <h2
                id="connect-ai-claude-heading"
                class="text-base font-semibold text-base-content"
              >
                Connect your Claude subscription
              </h2>
              <p id="connect-ai-claude-subhead" class="text-base text-base-content">
                Use your Claude Pro or Max plan. No API key needed.
              </p>
            </div>
            <%= case @login do %>
              <% %{kind: :claude_subscription} -> %>
                <.claude_card claude={@claude} />
              <% :api_key -> %>
                <p id="connect-ai-claude-uses-key" class="text-base text-base-content">
                  {@agent_name} is using the API key you saved, so it doesn't need your Claude plan.
                </p>
              <% _ -> %>
                <p id="connect-ai-claude-preparing" class="text-sm text-subtle">
                  Getting {@agent_name} ready...
                </p>
            <% end %>
          </section>
        </div>
      </div>
    </div>
    """
  end

  attr(:endpoint, :map, required: true)
  attr(:condition, :any, required: true)
  attr(:failure, :any, required: true)
  attr(:running?, :boolean, required: true)
  attr(:agent_name, :string, required: true)

  defp endpoint_panel(assigns) do
    assigns =
      assigns
      |> assign(:testing?, assigns.endpoint.check == :testing)
      |> assign(:passed?, match?({:ok, _}, assigns.endpoint.check))

    ~H"""
    <section id="provider-panel-openai_compatible" class="space-y-4">
      <div class="space-y-1">
        <h2 id="connect-ai-endpoint-heading" class="text-base font-semibold text-base-content">
          Connect an OpenAI-compatible endpoint
        </h2>
        <p class="text-base text-base-content">
          {@agent_name} runs on a model server you already have, through its OpenAI-compatible chat API. Nothing is saved until the connection test passes.
        </p>
      </div>
      <%!-- phx-submit only: no keystroke reaches the server. The key field
           never has a `value`; base URL and model are re-rendered. --%>
      <form
        id="connect-ai-endpoint-form"
        phx-submit="endpoint_submit"
        autocomplete="off"
        class="space-y-3"
      >
        <label class="block">
          <span class="mb-1 block text-sm font-medium text-base-content">Base URL</span>
          <input
            id="connect-ai-endpoint-base-url"
            type="url"
            name="endpoint[base_url]"
            value={@endpoint.base_url}
            placeholder="https://models.example.com/v1"
            autocomplete="off"
            spellcheck="false"
            class="input input-bordered w-full min-h-11 font-mono"
          />
          <span
            :if={@endpoint.errors[:base_url]}
            id="connect-ai-endpoint-base-url-error"
            class="mt-1 block text-sm text-error"
          >
            {@endpoint.errors[:base_url]}
          </span>
        </label>
        <label class="block">
          <span class="mb-1 block text-sm font-medium text-base-content">Model id</span>
          <input
            id="connect-ai-endpoint-model"
            type="text"
            name="endpoint[model]"
            value={@endpoint.model}
            placeholder="my-model"
            autocomplete="off"
            autocapitalize="off"
            spellcheck="false"
            class="input input-bordered w-full min-h-11 font-mono"
          />
          <span
            :if={@endpoint.errors[:model]}
            id="connect-ai-endpoint-model-error"
            class="mt-1 block text-sm text-error"
          >
            {@endpoint.errors[:model]}
          </span>
        </label>
        <label class="block">
          <span class="mb-1 block text-sm font-medium text-base-content">
            API key <span class="font-normal text-subtle">(optional)</span>
          </span>
          <%!-- No `value`, ever: the key is never sent back to the page.
               `phx-update="ignore"` keeps what the person typed across the
               re-render a Test causes, so Save submits the key that was
               tested; without it the patch empties the field. --%>
          <div id="connect-ai-endpoint-key-wrap" phx-update="ignore">
            <input
              id="connect-ai-endpoint-key"
              type="password"
              name="endpoint[api_key]"
              autocomplete="off"
              spellcheck="false"
              class="input input-bordered w-full min-h-11 font-mono"
            />
          </div>
          <span
            :if={@endpoint.errors[:api_key]}
            id="connect-ai-endpoint-key-error"
            class="mt-1 block text-sm text-error"
          >
            {@endpoint.errors[:api_key]}
          </span>
          <span class="mt-1 block text-xs text-subtle">
            Leave it empty if your endpoint needs none. Stored encrypted, never shown again.
          </span>
        </label>
        <div class="flex flex-wrap gap-2">
          <button
            id="connect-ai-endpoint-test"
            type="submit"
            name="action"
            value="test"
            class="btn btn-outline min-h-11"
            disabled={@testing?}
          >
            Test connection
          </button>
          <button
            id="connect-ai-endpoint-save"
            type="submit"
            name="action"
            value="save"
            class="btn btn-primary min-h-11"
            disabled={@testing? or not @passed?}
          >
            Save and connect
          </button>
        </div>
      </form>
      <p
        :if={@testing?}
        id="connect-ai-endpoint-testing"
        class="flex items-center gap-2 text-sm text-info"
      >
        <span class="hero-arrow-path size-4 shrink-0 animate-spin" /> Testing the connection...
      </p>
      <p
        :if={@passed?}
        id="connect-ai-endpoint-passed"
        class="flex items-start gap-2 text-sm text-success"
      >
        <span class="hero-check-circle mt-0.5 size-4 shrink-0" />
        <span>{endpoint_passed_text(@endpoint.check)}</span>
      </p>
      <p
        :if={match?({:error, _}, @endpoint.check)}
        id="connect-ai-endpoint-failed"
        data-reason={endpoint_reason_name(@endpoint.check)}
        class="flex items-start gap-2 text-sm text-error"
      >
        <span class="hero-exclamation-circle mt-0.5 size-4 shrink-0" />
        <span>{endpoint_failed_text(@endpoint.check)}</span>
      </p>
      <p
        :if={@endpoint.save_error}
        id="connect-ai-endpoint-save-error"
        class="flex items-start gap-2 text-sm text-error"
      >
        <span class="hero-exclamation-circle mt-0.5 size-4 shrink-0" />
        <span>{@endpoint.save_error}</span>
      </p>
      <p
        :if={@endpoint.saved? and is_nil(@failure) and is_nil(@condition)}
        id="connect-ai-endpoint-saved"
        class="flex items-center gap-2 text-base text-base-content"
      >
        <%= if @running? do %>
          <span class="hero-check-circle size-5 shrink-0 text-neutral" />
          {@agent_name} is connected.
        <% else %>
          <span class="hero-arrow-path size-5 shrink-0 animate-spin text-info" />
          <span class="font-medium text-info">Saved. {@agent_name} is starting...</span>
        <% end %>
      </p>
      <div
        :if={match?({:endpoint_unreachable, _}, @condition)}
        id="connect-ai-endpoint-unreachable"
        class="space-y-1 rounded-box border border-warning/40 bg-warning/10 p-4 text-sm text-base-content"
      >
        <p class="flex items-start gap-2">
          <span class="hero-exclamation-triangle mt-0.5 size-4 shrink-0 text-warning" />
          <span>{condition_text(@condition, @agent_name)}</span>
        </p>
      </div>
    </section>
    """
  end

  attr(:n, :integer, required: true)

  @doc false
  def step_rail(assigns) do
    ~H"""
    <div class="flex w-12 shrink-0 justify-center bg-base-200 pt-4" aria-hidden="true">
      <span class="flex size-7 items-center justify-center rounded-full border border-edge bg-base-100 text-sm font-semibold text-base-content">
        {@n}
      </span>
    </div>
    """
  end

  attr(:claude, :map, required: true)

  # Public (`@doc false`) so `PlatformWeb.AgentClaudeLoginLive` renders the
  # same two steps for any other Claude Code agent (issue #405): one card,
  # one set of ids, one `ConnectAiCode` hook. The state it reads is
  # `claude_idle/0` as the handlers here advance it.
  @doc false
  def claude_card(%{claude: %{status: :connected}} = assigns) do
    ~H"""
    <div id="connect-ai-claude-card" class="rounded-box border border-edge bg-base-100">
      <.claude_connected login={@claude.login} class="p-4" />
    </div>
    """
  end

  def claude_card(assigns) do
    assigns =
      assigns
      |> assign(:active?, claude_step_two_active?(assigns.claude))
      |> assign(:connecting?, assigns.claude.status == :connecting)
      |> assign(:failed, failed_reason(assigns.claude.status))

    ~H"""
    <ol
      id="connect-ai-claude-card"
      class="divide-y divide-edge overflow-hidden rounded-box border border-edge bg-base-100"
    >
      <li id="connect-ai-claude-step-1" class="flex">
        <.step_rail n={1} />
        <div class="min-w-0 flex-1 space-y-2 p-4">
          <p class="text-base font-medium text-base-content">Sign in to Claude</p>
          <p class="text-sm text-base-content">
            Opens claude.ai in a new tab. Sign in with the account that has your Pro or Max plan.
          </p>
          <%= cond do %>
            <% @claude.opened? and @claude.link == :ready -> %>
              <p
                id="connect-ai-claude-opened"
                class="flex flex-wrap items-center gap-x-2 text-sm text-base-content"
              >
                <span class="hero-check size-4 shrink-0" /> Opened in a new tab
                <a
                  id="connect-ai-claude-open-again"
                  href={@claude.url}
                  target="_blank"
                  rel="noopener noreferrer"
                  phx-click="claude_opened"
                  class="inline-flex min-h-11 items-center underline underline-offset-2"
                >
                  Open it again
                </a>
              </p>
            <% @claude.link == :ready -> %>
              <a
                id="connect-ai-claude-open"
                href={@claude.url}
                target="_blank"
                rel="noopener noreferrer"
                phx-click="claude_opened"
                class="btn btn-primary min-h-11"
              >
                Open Claude sign-in ↗
              </a>
            <% @claude.link == :unavailable -> %>
              <p id="connect-ai-claude-link-error" class="flex items-start gap-2 text-sm text-error">
                <span class="hero-exclamation-circle mt-0.5 size-4 shrink-0" />
                <span>{claude_failure_text(@claude.why)}</span>
              </p>
              <button
                id="connect-ai-claude-retry-link"
                type="button"
                phx-click="claude_retry_link"
                class="btn btn-outline min-h-11"
              >
                Try again
              </button>
            <% true -> %>
              <span
                id="connect-ai-claude-open-pending"
                class="btn btn-primary btn-disabled min-h-11"
                aria-disabled="true"
              >
                Open Claude sign-in ↗
              </span>
          <% end %>
        </div>
      </li>
      <li id="connect-ai-claude-step-2" class={["flex", !@active? && "opacity-60"]}>
        <.step_rail n={2} />
        <div class="min-w-0 flex-1 space-y-2 p-4">
          <p class="text-base font-medium text-base-content">Paste the code Claude shows you</p>
          <p :if={!@active?} id="connect-ai-claude-locked" class="text-sm text-base-content">
            Do step 1 first.
          </p>
          <%!-- phx-submit only: no phx-change, so no keystroke reaches the
               server. The field never has a `value`; ConnectAiCode does the
               show toggle and clears it, in the browser. --%>
          <form
            id="connect-ai-claude-form"
            phx-submit="claude_submit"
            phx-hook="ConnectAiCode"
            autocomplete="off"
            class="space-y-2"
          >
            <div class="flex flex-wrap gap-2">
              <label class="input input-bordered flex min-h-11 min-w-0 flex-1 basis-48 items-center gap-2">
                <span class="sr-only">Code from Claude</span>
                <input
                  id="connect-ai-claude-code"
                  type="password"
                  name="code"
                  autocomplete="off"
                  autocapitalize="off"
                  autocorrect="off"
                  spellcheck="false"
                  class="min-w-0 grow font-mono"
                  disabled={!@active? or @connecting?}
                  required
                />
                <button
                  id="connect-ai-claude-code-toggle"
                  type="button"
                  data-code-toggle
                  aria-controls="connect-ai-claude-code"
                  aria-pressed="false"
                  class="btn btn-ghost btn-xs shrink-0"
                  disabled={!@active? or @connecting?}
                >
                  Show
                </button>
              </label>
              <button
                id="connect-ai-claude-connect"
                type="submit"
                class="btn btn-primary min-h-11"
                disabled={!@active? or @connecting?}
              >
                Connect
              </button>
            </div>
            <p id="connect-ai-claude-reassurance" class="text-sm text-base-content">
              The code goes straight to your Burrow and is not kept.
            </p>
          </form>
          <p
            :if={@active? and @claude.status == :idle}
            id="connect-ai-claude-waiting"
            class="flex items-center gap-2 text-sm text-info"
          >
            <span class="hero-arrow-path size-4 shrink-0 animate-spin" /> Waiting for the code…
          </p>
          <p
            :if={@connecting?}
            id="connect-ai-claude-connecting"
            class="flex items-center gap-2 text-sm text-info"
          >
            <span class="hero-arrow-path size-4 shrink-0 animate-spin" /> Connecting…
          </p>
          <p
            :if={@failed}
            id="connect-ai-claude-error"
            data-reason={@failed}
            class="flex items-start gap-2 text-sm text-error"
          >
            <span class="hero-exclamation-circle mt-0.5 size-4 shrink-0" />
            <span>{claude_failure_text(@failed)}</span>
          </p>
        </div>
      </li>
    </ol>
    """
  end

  attr(:login, :map, required: true)
  attr(:class, :string, default: nil)

  @doc false
  def claude_connected(assigns) do
    ~H"""
    <div
      id="connect-ai-claude-connected"
      class={["flex flex-wrap items-center gap-x-3 gap-y-1", @class]}
    >
      <p class="flex items-center gap-2 text-base">
        <span class="hero-check-circle size-5 shrink-0 text-success" />
        <span class="font-medium text-success">{claude_connected_text(@login)}</span>
      </p>
      <button
        id="connect-ai-claude-disconnect"
        type="button"
        phx-click="claude_disconnect"
        class="btn btn-ghost btn-sm min-h-11"
      >
        Disconnect
      </button>
    </div>
    """
  end

  attr(:running?, :boolean, required: true)
  attr(:agent_name, :string, required: true)

  defp status_line(assigns) do
    ~H"""
    <p
      :if={!@running?}
      id="connect-ai-status"
      class="flex items-center gap-2 text-base text-base-content"
    >
      <span class="hero-arrow-path size-5 shrink-0 animate-spin text-info" />
      <span class="font-medium text-info">Waiting for sign-in...</span>
    </p>
    <p
      :if={@running?}
      id="connect-ai-status"
      class="flex items-center gap-2 text-base text-base-content"
    >
      <span class="hero-check-circle size-5 shrink-0 text-neutral" />
      {@agent_name} is connected.
    </p>
    """
  end

  attr(:failure, :any, required: true)
  attr(:agent_name, :string, required: true)

  defp failure_block(assigns) do
    ~H"""
    <div
      id="connect-ai-failed"
      class="rounded-box border border-error/40 bg-error/10 p-4 text-base-content"
    >
      <p class="flex items-start gap-2 text-base">
        <span class="hero-exclamation-circle mt-0.5 size-5 shrink-0 text-error" />
        <span>{failure_text(@failure, @agent_name)}</span>
      </p>
      <button
        id="connect-ai-retry"
        type="button"
        phx-click="retry"
        class="btn btn-outline mt-3 min-h-11"
      >
        Retry
      </button>
    </div>
    """
  end

  @doc false
  def failure_text(:host_offline, _name),
    do: "Burrow isn't answering right now, so your AI can't connect yet."

  def failure_text(:not_created, _name), do: "Your AI couldn't be set up. Try again."

  def failure_text({:crashed, _detail}, name),
    do: "#{name} stopped unexpectedly while starting."

  def failure_text({:condition, kind, reason}, name),
    do: condition_text({kind, reason}, name)

  @doc false
  def condition_text({kind, reason}, name),
    do: Condition.explanation(kind, reason, name) <> " " <> Condition.fix(kind)

  @doc "The endpoint card's line for a passing test: latency and reply length."
  def endpoint_passed_text({:ok, %{latency_ms: ms, reply_chars: chars}}),
    do:
      "Connected. The model answered in #{ms} ms (#{chars} #{if chars == 1, do: "character", else: "characters"}). " <>
        "You can save it now."

  @doc "The endpoint card's line for a failed test (`EndpointCheck.reason_text/1`)."
  def endpoint_failed_text({:error, reason}), do: EndpointCheck.reason_text(reason)

  defp endpoint_reason_name({:error, {:status, status}}), do: "status_#{status}"
  defp endpoint_reason_name({:error, reason}) when is_atom(reason), do: reason

  # Only the host (and port) of the base URL, for the connected line.
  defp endpoint_host(base_url) do
    case URI.parse(base_url || "") do
      %URI{host: host, port: port, scheme: scheme} when is_binary(host) ->
        if port in [nil, URI.default_port(scheme)], do: host, else: "#{host}:#{port}"

      _ ->
        "your endpoint"
    end
  end

  @doc "What the Claude card says when a sign-in fails, by reason."
  def claude_failure_text(:bad_code),
    do:
      "That code didn't work. Codes expire after a few minutes. Open Claude sign-in again and paste the new code."

  def claude_failure_text(:no_subscription),
    do:
      "This account doesn't have a Claude Pro, Max, Team or Enterprise plan. Sign in with the account that does."

  def claude_failure_text(:server),
    do: "Burrow didn't answer. Try again in a minute. If it keeps happening, ask Burrow support."

  def claude_failure_text(:not_connected),
    do:
      "Burrow's agent server is offline, so it can't sign this agent in right now. Ask your admin to check it."

  def claude_failure_text(:forbidden),
    do: "You can't sign this agent in. Ask its owner or an admin."

  def claude_failure_text(:busy),
    do: "Someone else is signing this agent in right now. Try again once they're done."

  def claude_failure_text(:timeout),
    do: "Burrow's agent server didn't answer in time. Try again."

  def claude_failure_text(:refused),
    do:
      "This agent couldn't start its Claude sign-in. Try again in a minute. If it keeps happening, ask your admin."

  def claude_failure_text(:host_outdated),
    do:
      "This install's agent host is older than Claude sign-in, so it can't make a sign-in link yet. " <>
        "Ask whoever runs this install to update its agent host, then try again."

  @doc "The Claude card's connected line: the account and plan when a submit returned them."
  def claude_connected_text(%{account: account} = login) when is_binary(account) do
    case plan_label(Map.get(login, :plan)) do
      nil -> "Connected as #{account}"
      plan -> "Connected as #{account} · #{plan}"
    end
  end

  def claude_connected_text(_login), do: "Connected to Claude"

  defp plan_label(plan) when is_binary(plan) and plan != "",
    do: "Claude " <> String.capitalize(plan)

  defp plan_label(_plan), do: nil

  defp failed_reason({:failed, reason}), do: reason
  defp failed_reason(_status), do: nil

  defp device_code(%{kind: :device_code, code: code}) when is_binary(code), do: code
  defp device_code(_), do: nil

  # The URL the host read from `codex login --device-auth`, else OpenAI's
  # measured device page, so step 1 works before the code has arrived.
  defp device_href(%{kind: :device_code, url: href}) when is_binary(href), do: href
  defp device_href(_), do: @device_url
end
