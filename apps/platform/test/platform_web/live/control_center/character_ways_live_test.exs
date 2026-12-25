defmodule PlatformWeb.ControlCenter.CharacterWaysLiveTest do
  @moduledoc """
  Task 01a285ef stage 2: the builder's final step names how the agent will
  run, and the connect screens carry the character (direction canvas
  01a285f7 rev 4).

  Install kinds: the Burrow Cloud link is `GatewayStub` (`link!/2`,
  `unlink!/0`); the agent host is this test process
  (`Reconciler.host_joined/2`).

  Mutants these name:

    * map builder way `:none` to `may_add?` (put `:builder_none` in the
      owned paths) -> "a member's forged Save for later writes no row" goes
      red;
    * re-add the "is alive" flash -> "no is-alive flash" goes red;
    * drop the member unlock (builder `can_create?` back to
      `may_create_ownerless?`) -> "a member under everyone federates their
      own agent" goes red;
    * drop the stage 4 lock (`builder_noway?/1` always false) -> "with no
      way open, a member's Add entry is locked from the start" goes red;
    * build the WebSocket URL from the host alone again -> the ws_url
      tests go red.
  """
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest
  import Platform.AsyncAssertions
  import Platform.AgentUsageFixtures, only: [link!: 0, link!: 2, unlink!: 0]

  alias Platform.Access.Agents, as: AccessAgents
  alias Platform.Access.Scope
  alias Platform.AgentHost.Reconciler
  alias Platform.Agents.{AddPolicy, Agent, AgentRuntime, Character}
  alias Platform.ExternalUserFixtures, as: World
  alias Platform.Repo
  alias Platform.Tenancy.Org
  alias PlatformWeb.ControlCenter.{CharacterBuilder, CharacterWays}

  setup do
    previous = Application.get_env(:platform, :agent_host_token)
    Application.put_env(:platform, :agent_host_token, "agent-host-token-01a285ef-s2")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:platform, :agent_host_token, previous),
        else: Application.delete_env(:platform, :agent_host_token)
    end)

    admin = Platform.TenancyFixtures.root_admin!()
    member = World.create_user!()
    World.plain_member!(member, Repo.get!(Org, Platform.TenancyFixtures.acme_org_id()))
    unlink!()
    %{admin: admin, member: member}
  end

  defp as(conn, user), do: init_test_session(conn, current_user_id: user.id)
  defp host!, do: :ok = Reconciler.host_joined(self(), %{"profile" => "contained"})

  defp set!(who, admin),
    do: {:ok, _} = AddPolicy.update(admin, %{who_can_add: who})

  defp agents, do: Repo.aggregate(Agent, :count)

  defp q(view, selector),
    do: view |> render() |> LazyHTML.from_document() |> LazyHTML.query(selector)

  defp text(view, selector),
    do: view |> q(selector) |> LazyHTML.text() |> String.split() |> Enum.join(" ")

  defp ways(view), do: view |> q("#ba-ways [data-way]") |> LazyHTML.attribute("data-way")

  defp reveal(conn, user, name) do
    {:ok, view, _html} = live(as(conn, user), "/control?create=1&step=name")
    view |> form("#ba-name-form") |> render_change(%{"n" => name})
    for _ <- 1..5, do: view |> element("#ba-next") |> render_click()
    assert has_element?(view, "#ba-life-form")
    view
  end

  defp life(view, way), do: view |> form("#ba-life-form", %{"way" => way}) |> render_submit()

  defp name, do: "Wren #{System.unique_integer([:positive])}"

  # ── Ways per install kind ───────────────────────────────────────────

  describe "ways per install kind" do
    test "self-hosted, no agent host: Connect an agent you run only", %{conn: conn, admin: a} do
      n = name()
      view = reveal(conn, a, n)

      assert ways(view) == ["federate"]
      assert text(view, "#ba-ways legend") == "How #{n} will run"
      assert has_element?(view, "#ba-ways-federate[type=radio][checked]")

      assert text(view, "#ba-ways-federate-line") ==
               "For an agent already running on your computer or server. It takes #{n}'s name and face."

      assert view |> q("#ba-ways-federate") |> LazyHTML.attribute("aria-describedby") ==
               ["ba-ways-federate-line"]

      assert has_element?(view, "#ba-life", "Next: connect your agent")
    end

    test "self-hosted with an agent host: Run it on this install first, then federate", %{
      conn: conn,
      admin: a
    } do
      host!()
      n = name()
      view = reveal(conn, a, n)

      assert ways(view) == ["install", "federate"]
      assert has_element?(view, "#ba-ways-install[checked]")
      assert text(view, "#ba-ways-install + label span.font-medium") == "Run it on this install"

      assert text(view, "#ba-ways-install-line") ==
               "Sign in with Claude next. #{n} uses your subscription."

      refute render(view) =~ "ChatGPT"
      assert has_element?(view, "#ba-life", "Next: sign in")

      view |> form("#ba-life-form") |> render_change(%{"way" => "federate"})
      assert has_element?(view, "#ba-life", "Next: connect your agent")
    end

    test "hosted, credits on: metered, then the subscription, then federate", %{
      conn: conn,
      admin: a
    } do
      host!()
      link!()
      n = name()
      view = reveal(conn, a, n)

      assert ways(view) == ["metered", "install", "federate"]
      assert text(view, "#ba-ways-metered + label span.font-medium") == "Run it on Burrow credits"
      assert text(view, "#ba-ways-install + label span.font-medium") == "Run it on a subscription"

      assert text(view, "#ba-ways-metered-line") ==
               "Pick a model next. #{n} uses Burrow credits."

      assert has_element?(view, "#ba-life", "Next: pick a model")
    end

    test "hosted, credits off, before the page says where it runs: the subscription only", %{
      conn: conn,
      admin: a
    } do
      host!()
      link!(%{agent_credits: false}, %{})
      view = reveal(conn, a, name())

      assert ways(view) == ["install"]
      assert has_element?(view, "#ba-life", "Next: sign in")
    end

    test "hosted, usage suspended: the stopped row, aria-disabled, without a button", %{
      conn: conn,
      admin: a,
      member: m
    } do
      host!()
      link!(%{ai_usage_suspended: true}, %{})
      n = name()
      view = reveal(conn, a, n)

      assert ways(view) == ["stopped"]
      assert has_element?(view, ~s{#ba-ways-stopped[aria-disabled="true"][disabled]})

      # No button to pay: there is nowhere in Burrow to pay an invoice.
      assert text(view, "#ba-ways-stopped-line") ==
               "Agent usage is off for this install because an invoice is unpaid. " <>
                 "Agents and transcription are stopped. They start again once it's paid."

      refute render(view) =~ "Pay invoice"
      assert has_element?(view, "#ba-life", "Save #{n} for later")
      refute has_element?(view, "#ba-ways-none")

      mview = reveal(conn, m, name())

      assert text(mview, "#ba-ways-stopped-line") ==
               "New agents can't reply right now. Ask an admin."

      refute has_element?(mview, "#ba-life")
    end

    test "no way at all: the admin none line, Save for later and the setup link", %{
      conn: conn,
      admin: a
    } do
      link!(%{agent_credits: false}, %{})
      n = name()
      view = reveal(conn, a, n)

      refute has_element?(view, "#ba-ways")
      assert text(view, "#ba-ways-none") == CharacterWays.none_line(n)
      assert has_element?(view, "#ba-ways-setup", "Set up how agents run")
      assert has_element?(view, "#ba-life", "Save #{n} for later")

      before = agents()
      view |> element("#ba-life-form") |> render_submit()
      agent = Repo.get_by!(Agent, name: n)
      assert agents() == before + 1
      assert agent.runtime_type == "built_in"
      assert_patch(view, ~p"/control/#{agent.slug}")

      # B-unconnected on its detail: the strip and Connect.
      assert has_element?(view, "#character-unconnected-strip", n)
      assert has_element?(view, "#character-unconnected-strip", "Not connected yet")
      assert has_element?(view, "#character-connect-open", "Connect")
    end

    test "the setup link opens the Advanced chooser", %{conn: conn, admin: a} do
      link!(%{agent_credits: false}, %{})
      view = reveal(conn, a, name())
      view |> element("#ba-ways-setup") |> render_click()
      refute has_element?(view, "#character-builder")
      assert has_element?(view, "#choose-federate")
    end
  end

  # ── Hand-offs, each with the character strip ─────────────────────────

  describe "hand-offs" do
    test "federate: the result screen under the strip shows runtime id, token and ws URL", %{
      conn: conn,
      admin: a
    } do
      n = name()
      view = reveal(conn, a, n)
      before = agents()
      life(view, "federate")

      agent = Repo.get_by!(Agent, name: n)
      assert agents() == before + 1
      [runtime] = Repo.all(from(r in AgentRuntime, where: r.agent_id == ^agent.id))
      assert runtime.owner_user_id == a.id

      assert has_element?(view, "#character-connect-federate-strip", n)
      assert has_element?(view, "#character-connect-federate-strip", "Not connected yet")

      assert view
             |> q("#character-connect-federate-strip img, #character-connect-federate-strip svg")
             |> Enum.count() == 1

      assert text(view, "#character-connect-federate-runtime-id") == runtime.runtime_id
      token = text(view, "#character-connect-federate-token")
      assert AgentRuntime.hash_token(token) == runtime.auth_token_hash
      assert text(view, "#character-connect-federate-ws-url") == CharacterWays.ws_url()

      assert view
             |> q("#character-connect-federate-token-copy")
             |> LazyHTML.attribute("data-clipboard-text") ==
               [token]

      view |> element("#character-connect-federate-done") |> render_click()
      refute has_element?(view, "#character-connect")
    end

    test "Run it on this install: saved native and owned, then the Claude sign-in with the strip",
         %{conn: conn, admin: a} do
      host!()
      n = name()
      view = reveal(conn, a, n)
      life(view, "install")

      agent = Repo.get_by!(Agent, name: n)
      runtime = Platform.Agents.NativeAgents.get_managed_runtime(agent)
      assert runtime.owner_user_id == a.id
      assert runtime.harness == "claude_code"

      path = ~p"/control/#{agent.slug}/claude-login"
      assert_redirect(view, path)

      {:ok, login, _html} = live(as(conn, a), path)
      assert has_element?(login, "#agent-claude-login-strip", n)
      assert has_element?(login, "#agent-claude-login-strip", "Not connected yet")
      assert login |> q("#agent-claude-login-strip img") |> Enum.count() == 0
    end

    test "metered: the model step with the strip, then Bring to life", %{conn: conn, admin: a} do
      host!()
      link!()
      n = name()
      view = reveal(conn, a, n)
      before = agents()
      life(view, "metered")
      assert agents() == before

      assert has_element?(view, "#ba-models-strip", n)
      _ = render_async(view)
      assert has_element?(view, "#ba-model-list input[value=fake-claude][checked]")

      view |> form("#ba-models", %{"model" => "fake-claude-big"}) |> render_submit()
      agent = Repo.get_by!(Agent, name: n)
      assert agent.metadata["usage"]["model"] == "fake-claude-big"
      # The builder's message starts the agent before the page moves on, which can
      # take longer than the default 100 ms.
      assert_patch(view, ~p"/control/#{agent.slug}", 2_000)
    end

    test "no is-alive flash on any way", %{conn: conn, admin: a} do
      n = name()
      view = reveal(conn, a, n)
      life(view, "federate")
      html = render(view)
      refute html =~ "is alive"
      refute html =~ "#{n} is alive"
      refute has_element?(view, "#flash-info")
    end
  end

  # ── Members ──────────────────────────────────────────────────────────

  describe "members" do
    test "a member under everyone federates their own agent", %{conn: conn, member: m} do
      n = name()
      view = reveal(conn, m, n)
      refute has_element?(view, "#ba-life-locked")
      assert ways(view) == ["federate"]
      life(view, "federate")

      agent = Repo.get_by!(Agent, name: n)
      [runtime] = Repo.all(from(r in AgentRuntime, where: r.agent_id == ^agent.id))
      assert runtime.owner_user_id == m.id
      assert has_element?(view, "#character-connect-federate-runtime-id")
    end

    test "with no way open, a member's Add entry is locked from the start", %{
      conn: conn,
      member: m
    } do
      # Hosted, agent credits off, no agent host: the builder could only
      # end on a final step with no button (stage 4 closes that dead end).
      link!(%{agent_credits: false}, %{})
      {:ok, view, _html} = live(as(conn, m), ~p"/control")

      assert has_element?(view, ~s{#add-agent-btn-sidebar[aria-disabled="true"]})
      refute has_element?(view, "#add-agent-btn-sidebar[phx-click]")
      assert text(view, "#add-agent-restricted-line") == CharacterWays.noway_entry_line()

      # A forged open and ?create=1 open nothing.
      render_hook(view, "open_onboarding_chooser", %{})
      refute has_element?(view, "#character-builder")
      {:ok, view, _html} = live(as(conn, m), "/control?create=1&step=name")
      refute has_element?(view, "#character-builder")
    end

    test "with no way open, an admin still gets the builder and Save for later", %{
      conn: conn,
      admin: a
    } do
      link!(%{agent_credits: false}, %{})
      {:ok, view, _html} = live(as(conn, a), ~p"/control")
      refute has_element?(view, ~s{#add-agent-btn-sidebar[aria-disabled="true"]})
      view = reveal(conn, a, name())
      assert has_element?(view, "#ba-life")
    end

    test "a member's forged Save for later writes no row and says why", %{conn: conn, member: m} do
      view = reveal(conn, m, name())
      before = agents()
      view |> with_target("#character-builder") |> render_click("life", %{"way" => "none"})
      assert agents() == before

      assert text(view, "#ba-life-refused") ==
               AccessAgents.ownerless_locked_message(:builder_none)
    end

    test "a forged life on an early step is refused visibly", %{conn: conn, member: m, admin: a} do
      set!("admins", a)
      {:ok, view, _html} = live(as(conn, m), "/control?create=1")
      before = agents()
      view |> with_target("#character-builder") |> render_click("life", %{"way" => "federate"})
      assert agents() == before
      assert text(view, "#ba-life-refused") == "Only admins can add agents on this install."
    end

    test "under admins only, the member's final step explains the restriction", %{
      conn: conn,
      member: m,
      admin: a
    } do
      set!("admins", a)
      view = reveal(conn, m, name())
      refute has_element?(view, "#ba-ways")
      assert has_element?(view, ~s{#ba-life[aria-disabled="true"]})
      assert text(view, "#ba-life-locked") == "Only admins can add agents on this install."
      assert CharacterBuilder.locked_line() == AccessAgents.add_restricted_message()

      before = agents()
      view |> with_target("#character-builder") |> render_click("life", %{"way" => "federate"})
      assert agents() == before
    end

    test "under admins only, a member's forged life with every runtime way writes no row", %{
      conn: conn,
      member: m,
      admin: a
    } do
      host!()
      set!("admins", a)
      view = reveal(conn, m, name())
      before = {agents(), Repo.aggregate(AgentRuntime, :count)}

      for way <- ~w(install federate metered) do
        view
        |> with_target("#character-builder")
        |> render_click("life", %{"way" => way, "model" => "anthropic/claude-sonnet-4-5"})

        assert {agents(), Repo.aggregate(AgentRuntime, :count)} == before,
               "forged life way=#{way} wrote a row"
      end
    end

    test "a forged choose_onboarding federate does not open the form under admins only", %{
      conn: conn,
      member: m,
      admin: a
    } do
      set!("admins", a)
      {:ok, view, _html} = live(as(conn, m), ~p"/control")
      render_hook(view, "choose_onboarding", %{"flow" => "federate"})
      refute has_element?(view, "#federate-form")
      refute render(view) =~ "Federate an Agent"
    end
  end

  # ── Burrow credits first (task 01a29583 stage 6) ─────────────────────

  describe "Burrow credits" do
    alias Platform.Hosting.{CloudLink, GatewayRoute}
    alias Platform.Hosting.AgentUsage.GatewayStub

    @off %{agent_credits: false, token: nil}
    @on %{agent_credits: true, token: "bgw_ways-test-0123"}
    @prepaid %{"mode" => "prepaid", "balance_millicredits" => 25_000}

    setup context do
      Req.Test.set_req_test_to_shared(context)
      unless context[:no_host], do: host!()
      :ok
    end

    defp purchase(state, seconds \\ 0),
      do: %{id: "p1", state: state, since: DateTime.add(DateTime.utc_now(), -seconds, :second)}

    defp news!(changes) do
      GatewayStub.set(Map.merge(GatewayStub.state(), changes))
      GatewayRoute.broadcast()
    end

    # A signed-in browser that says where it runs, as app.js does.
    defp at(user, store_app),
      do: put_connect_params(as(build_conn(), user), %{"store_app" => store_app})

    defp open_path!(user, path, store_app \\ false) do
      {:ok, view, _html} = live(at(user, store_app), path)
      view
    end

    defp built(user, name, store_app \\ false) do
      view = open_path!(user, "/control?create=1&step=name", store_app)
      view |> form("#ba-name-form") |> render_change(%{"n" => name})
      for _ <- 1..5, do: view |> element("#ba-next") |> render_click()
      view
    end

    defp saved!(admin) do
      {:ok, %{agent: agent}} = Character.create(%{Character.new("scout") | n: name()}, admin)
      agent
    end

    defp chooser!(user, agent, more \\ "", store_app \\ false),
      do: open_path!(user, "/control/#{agent.slug}?connect=1" <> more, store_app)

    defp chooser_ways(view),
      do: view |> q("#character-connect-ways [data-way]") |> LazyHTML.attribute("data-way")

    defp card(view) do
      {text(view, "#character-credits"),
       view
       |> q("#character-credits a, #character-credits button")
       |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))}
    end

    # T1. Mutants: credits for everyone; no install beside credits that are on -> red.
    @tag :no_host
    test "the ways and their order for every install kind, role and credits state", %{
      admin: a,
      member: m
    } do
      unpaid = Map.put(@off, :ai_usage_suspended, true)
      pending = %{agent_credits: true, token: nil}
      all = ["metered", "install", "federate"]

      check = fn state, host?, admin, member ->
        if state, do: link!(state, %{}), else: unlink!()

        for {who, user, expected} <- [{:admin, a, admin}, {:member, m, member}] do
          opts = CharacterWays.options(Scope.for_user(user), nil, false)
          got = opts.ways ++ if(opts.stopped, do: [:stopped], else: [])
          assert {state, host?, who, got} == {state, host?, who, expected}
          assert opts.linked? == (state != nil)
        end
      end

      check.(nil, false, ["federate"], ["federate"])
      check.(@off, false, [], [])
      check.(unpaid, false, [], [])
      check.(@on, false, ["federate"], ["federate"])

      host!()
      check.(nil, true, ["install", "federate"], ["install", "federate"])
      check.(@off, true, ["credits", "install"], ["install"])
      check.(pending, true, ["credits", "install"], ["install"])
      check.(unpaid, true, ["install", :stopped], ["install"])
      check.(@on, true, all, all)
      check.(Map.put(@on, :ai_usage_suspended, true), true, [:stopped], [:stopped])
    end

    # The person with an unpaid invoice reads why, where they would buy.
    test "an unpaid invoice stands where buying would", %{admin: a} do
      link!(Map.put(@off, :ai_usage_suspended, true), %{})
      view = built(a, name())
      assert ways(view) == ["install", "stopped"]
      assert text(view, "#ba-ways-stopped + label span.font-medium") == "Run it on Burrow credits"

      assert text(view, "#ba-ways-stopped-line") ==
               "Agent usage is off for this install because an invoice is unpaid. " <>
                 "Agents and transcription are stopped. They start again once it's paid."

      refute render(view) =~ "buy credits"
      refute render(view) =~ "Pay invoice"

      chooser = chooser!(a, saved!(a))
      assert chooser_ways(chooser) == ["install", "stopped"]
      assert card(chooser) == {"", []}
    end

    # T2. Mutant: renamed everywhere -> red.
    test "an unlinked install keeps its names", %{admin: a} do
      view = built(a, name())
      assert ways(view) == ["install", "federate"]
      assert text(view, "#ba-ways-install + label span.font-medium") == "Run it on this install"
      refute render(view) =~ "subscription</span>"
      refute render(view) =~ "Burrow credits"

      chooser = chooser!(a, saved!(a))
      assert chooser_ways(chooser) == ["install", "federate"]
      refute has_element?(chooser, "#character-credits")
      refute render(chooser) =~ "Burrow credits"
    end

    # T3. Mutant: root_admin? alone; the page's own place not asked -> red.
    test "neither a support-session admin nor a phone app is offered the credits way", %{
      admin: a
    } do
      link!(@off, %{})
      agent = saved!(a)

      vendor =
        Platform.TenancyFixtures.root_admin!()
        |> Ecto.Changeset.change(support_vendor: true)
        |> Repo.update!()

      assert CharacterWays.options(Scope.for_user(vendor), nil, false).ways == ["install"]
      assert CharacterWays.options(Scope.for_user(vendor), agent, false).ways == ["install"]
      # Nor is anybody before the page has said where it runs.
      assert CharacterWays.options(Scope.for_user(a), nil, nil).ways == ["install"]

      view = built(a, name(), true)
      assert ways(view) == ["install"]
      assert has_element?(view, "#ba-life", "Next: sign in")

      chooser = chooser!(a, agent, "", true)
      assert card(chooser) == {"", []}
      assert has_element?(chooser, "#character-connect-ways-install[checked]")

      # A press that the page never offered saves nothing and leads nowhere.
      before = agents()
      view |> with_target("#character-builder") |> render_click("life", %{"way" => "credits"})
      assert agents() == before

      assert ways(built(a, name())) == ["credits", "install"]
    end

    # T4. Mutant: off to buy before the character is saved -> red.
    test "buying saves one character, unconnected, and returns to its chooser", %{admin: a} do
      link!(@off, %{})
      n = name()
      view = built(a, n)
      assert has_element?(view, "#ba-ways-credits[checked]")

      assert text(view, "#ba-ways-credits-line") ==
               "Buy credits next, then pick a model for #{n}."

      assert text(view, "#ba-ways-credits + label span.font-medium") == "Run it on Burrow credits"
      assert has_element?(view, "#ba-life", "Next: buy credits")

      before = agents()
      life(view, "credits")
      agent = Repo.get_by!(Agent, name: n)
      assert agents() == before + 1
      assert Platform.Agents.StartState.of(agent) == :unconnected

      # The chooser's address first: the browser's Back leads there, not to an empty
      # builder.
      assert_patch(view, "/control/#{agent.slug}?connect=1", 2_000)
      {to, _flash} = assert_redirect(view, 2_000)

      back =
        "/hosting/credits/returned?" <> URI.encode_query(to: "/control/#{agent.slug}?connect=1")

      assert to == "/hosting/credits/buy?" <> URI.encode_query(return_to: back)

      # Left without paying: the ordinary card, and the other way to run it.
      chooser = chooser!(a, agent)

      assert has_element?(chooser, "#character-connect-strip", n)
      assert has_element?(chooser, "#character-connect-strip", "Not connected yet")

      assert card(chooser) ==
               {"Burrow credits Buy credits, then pick a model. Buy Burrow credits",
                ["Buy Burrow credits"]}

      assert chooser |> q("[data-role=credits-buy]") |> LazyHTML.attribute("href") == [to]
      assert chooser_ways(chooser) == ["install"]
      refute has_element?(chooser, "#character-connect-submit")
      chooser |> form("#character-connect-form") |> render_change(%{"way" => "install"})
      assert has_element?(chooser, "#character-connect-submit", "Next: sign in")

      # Buying from here is for the same character; a new one is still a new one.
      assert agents() == before + 1
      chooser |> element("#character-connect-back") |> render_click()
      chooser |> element("#add-agent-btn-sidebar") |> render_click()
      assert has_element?(chooser, "#character-builder")
      for _ <- 1..6, do: chooser |> element("#ba-next") |> render_click()
      refute text(chooser, "#ba-ways legend") == "How #{n} will run"
      life(chooser, "credits")
      assert agents() == before + 2
    end

    # T5. Mutant: no guard on the press -> red.
    test "pressing twice makes one character", %{admin: a} do
      link!(@off, %{})

      # The second press is there before the page has heard of the first and closed the
      # builder, so the component gets both.
      {:ok, socket} = CharacterBuilder.mount(%Phoenix.LiveView.Socket{})

      {:ok, socket} =
        CharacterBuilder.update(
          %{id: "character-builder", current_user_id: a.id, store_app: false, agents: []},
          socket
        )

      before = agents()
      press = &CharacterBuilder.handle_event("life", %{"way" => "credits"}, &1)
      {:noreply, socket} = press.(socket)
      assert_received {:character_builder, {:created, %Agent{}, %{way: "credits"}}}
      {:noreply, _socket} = press.(socket)
      refute_received {:character_builder, _}
      assert agents() == before + 1
    end

    # T6. Mutant: the news ignored -> red.
    test "credits arriving keep the typed name and offer the models", %{admin: a, member: m} do
      for {user, first} <- [{a, "credits"}, {m, "install"}] do
        link!(@off, %{})
        n = name()
        view = built(user, n)
        assert has_element?(view, "#ba-ways-#{first}[checked]")

        news!(@on)
        assert text(view, "#ba-ways legend") == "How #{n} will run"
        assert ways(view) == ["metered", "install", "federate"]
      end

      # Chosen by hand before: it stays.
      link!(@off, %{})
      view = built(a, name())
      view |> form("#ba-life-form") |> render_change(%{"way" => "install"})
      news!(@on)
      assert has_element?(view, "#ba-ways-install[checked]")
    end

    test "after a purchase the chooser opens the models by itself", %{admin: a} do
      link!(@off, @prepaid)
      agent = saved!(a)
      view = chooser!(a, agent, "&credits=returned")

      news!(%{credit_purchase: purchase(:confirming)})
      waiting = "Burrow credits Confirming your payment. This page updates by itself."
      assert card(view) == {waiting, []}
      assert chooser_ways(view) == ["install"]
      refute has_element?(view, "#character-connect-submit")

      # Credits are on, this payment isn't through yet: it goes on saying so.
      news!(@on)
      assert card(view) == {waiting, []}
      assert chooser_ways(view) == ["metered", "install", "federate"]

      news!(%{credit_purchase: purchase(:credited)})
      _ = render_async(view)

      assert has_element?(
               view,
               "#character-connect-model-form #character-connect-strip",
               agent.name
             )

      assert has_element?(view, "#character-connect-models input[value=fake-claude][checked]")

      # Chosen, then more news: the choice stays.
      view
      |> form("#character-connect-model-form")
      |> render_change(%{"model" => "fake-claude-big"})

      news!(%{credit_purchase: purchase(:closed)})
      _ = render_async(view)
      assert has_element?(view, "#character-connect-models input[value=fake-claude-big][checked]")

      # Back leads to the ways, not round in a circle.
      view |> element("#character-connect-back") |> render_click()
      assert has_element?(view, "#character-connect-ways-metered[checked]")
      news!(%{credit_purchase: purchase(:open)})
      assert has_element?(view, "#character-connect-ways")
    end

    test "credits that were there before the person was back: the models at once", %{admin: a} do
      link!(Map.put(@on, :credit_purchase, purchase(:credited)), @prepaid)
      agent = saved!(a)
      view = chooser!(a, agent, "&credits=returned")
      assert has_element?(view, "#character-connect-model-form")

      # Without coming from a purchase, the ways.
      view = chooser!(a, agent)
      assert has_element?(view, "#character-connect-ways-metered[checked]")
    end

    test "another way chosen by hand isn't taken away by the credits", %{admin: a} do
      link!(Map.put(@off, :credit_purchase, purchase(:confirming)), @prepaid)
      view = chooser!(a, saved!(a))
      view |> form("#character-connect-form") |> render_change(%{"way" => "install"})
      news!(Map.put(@on, :credit_purchase, purchase(:credited)))
      assert has_element?(view, "#character-connect-ways-install[checked]")
      refute has_element?(view, "#character-connect-model-form")
    end

    test "the chooser says how the payment went", %{admin: a} do
      link!(@off, %{})
      agent = saved!(a)

      alone =
        "We don't know yet if your payment went through. Don't pay again. Check back in a few minutes."

      for {state, said, buttons} <- [
            {purchase(:confirming, 60),
             "Your payment is taking longer than usual. Don't pay again.", ["Check again"]},
            {purchase(:unresolved), alone, ["Check again"]},
            {purchase(:failed), "Your payment didn't go through.", ["Buy Burrow credits"]}
          ] do
        link!(Map.put(@off, :credit_purchase, state), %{})
        view = chooser!(a, agent)
        assert card(view) == {Enum.join(["Burrow credits", said | buttons], " "), buttons}
        assert chooser_ways(view) == ["install"]
      end

      # The purchase page couldn't be opened: said here, and the way to try again.
      link!(@off, %{})

      assert card(chooser!(a, agent, "&credits=unreachable")) ==
               {"Burrow credits Couldn't open the purchase page. Try again in a minute. Buy Burrow credits",
                ["Buy Burrow credits"]}
    end

    # Credits are on, their key isn't here yet: nothing to buy, nothing to pick. Mutants:
    # it waits for ever; Retry asks nobody; the late key doesn't open the models -> red.
    test "credits on without their key: it loads, says when that fails, and goes on", %{
      admin: a
    } do
      before = Application.fetch_env(:platform, :credits_key_wait_ms)
      Application.put_env(:platform, :credits_key_wait_ms, 60_000)

      on_exit(fn ->
        case before do
          {:ok, ms} -> Application.put_env(:platform, :credits_key_wait_ms, ms)
          :error -> Application.delete_env(:platform, :credits_key_wait_ms)
        end
      end)

      pending = "#character-connect-pending"
      link!(%{agent_credits: true, token: nil}, @prepaid)
      agent = saved!(a)
      view = chooser!(a, agent)
      assert text(view, pending) == "Loading models…"
      news!(@on)
      assert has_element?(view, "#character-connect-model-form")

      # It doesn't come: said, with a way to ask again, and the other way is there.
      Application.put_env(:platform, :credits_key_wait_ms, 0)
      link!(%{agent_credits: true, token: nil}, @prepaid)
      view = chooser!(a, agent)
      assert_eventually(fn -> text(view, pending) == "Couldn't load models. Retry" end, 3_000)
      assert has_element?(view, "#character-connect-ways-install")
      # Other news doesn't start the wait anew.
      news!(%{credit_purchase: purchase(:open)})
      assert text(view, pending) == "Couldn't load models. Retry"

      Application.put_env(:platform, :credits_key_wait_ms, 60_000)
      test = self()

      Req.Test.stub(CloudLink, fn conn ->
        send(test, {:cloud, conn.request_path})
        Plug.Conn.send_resp(conn, 500, "")
      end)

      Application.put_env(:platform, :burrow_cloud_link, url: "https://c.test", token: "t-key")
      on_exit(fn -> Application.delete_env(:platform, :burrow_cloud_link) end)
      start_supervised!({CloudLink, poll_ms: 3_600_000})
      _ = :sys.get_state(CloudLink)
      assert_received {:cloud, _}

      view |> element("#character-connect-pending-retry") |> render_click()
      assert text(view, pending) == "Loading models… Retry"
      assert has_element?(view, "#character-connect-pending-retry.btn-disabled")
      assert_receive {:cloud, "/api/installs/v1/link"}, 5_000

      # Late, but there. The person asked for it, so the focus goes to the models.
      news!(@on)
      assert has_element?(view, "[role=dialog][phx-hook=KeepFocus] #character-connect-model-form")
      _ = render_async(view, 2_000)
      assert focused(view, "#character-connect-models") == ["fake-claude"]

      # Late without Retry: the focus stays where it is.
      Application.put_env(:platform, :credits_key_wait_ms, 0)
      link!(%{agent_credits: true, token: nil}, @prepaid)
      view = chooser!(a, agent)
      assert_eventually(fn -> has_element?(view, pending <> "-retry") end, 3_000)
      news!(@on)
      _ = render_async(view, 2_000)
      assert has_element?(view, "#character-connect-models input[checked]")
      assert focused(view, "#character-connect-models") == []
    end

    # Mutants: no way to load them again; the button goes while it loads; it looks
    # available without models; the focus isn't moved, or is without Retry -> red.
    test "models that can't be loaded can be asked for again", %{admin: a} do
      link!(@on, @prepaid)
      body = Platform.AgentUsageFixtures.models_body()
      test = self()
      answers = :atomics.new(1, [])

      # 0: fails; 1: waits for the test, then answers.
      Req.Test.stub(Platform.Hosting.AgentUsage, fn conn ->
        cond do
          :atomics.get(answers, 1) == 0 ->
            Plug.Conn.send_resp(conn, 500, "")

          String.ends_with?(conn.request_path, "/models") ->
            send(test, {:models, self()})

            receive do
              :go -> Req.Test.json(conn, body)
            end

          true ->
            Req.Test.json(conn, @prepaid)
        end
      end)

      builder = built(a, name())
      life(builder, "metered")
      chooser = chooser!(a, saved!(a), "&credits=returned")

      for {view, list, submit, look} <- [
            {builder, "#ba-model-list", "#ba-models-submit", ".ba-btn"},
            {chooser, "#character-connect-models", "#character-connect-submit",
             ".btn.btn-outline"}
          ] do
        :atomics.put(answers, 1, 0)
        Platform.Hosting.AgentUsage.reset_cache()
        _ = render_async(view, 2_000)
        assert text(view, list <> "-blocked") == "Couldn't load models."
        assert has_element?(view, "[role=status] > #{list}-blocked")
        assert has_element?(view, "#{list}-retry#{look}.min-h-11:not([aria-disabled])")
        assert unavailable?(view, submit)

        # Fails again: the button is still there, and it asks once more.
        view |> element(list <> "-retry") |> render_click()
        _ = render_async(view, 2_000)
        assert text(view, list <> "-blocked") == "Couldn't load models."

        :atomics.put(answers, 1, 1)
        Platform.Hosting.AgentUsage.reset_cache()
        view |> element(list <> "-retry") |> render_click()
        assert_receive {:models, asker}, 2_000
        # The focus has a place while it loads.
        assert has_element?(view, "#{list}-retry[aria-disabled=true]")
        assert unavailable?(view, submit)
        refute has_element?(view, list <> "-blocked")
        send(asker, :go)
        _ = render_async(view, 2_000)

        refute has_element?(view, list <> "-retry")
        refute unavailable?(view, submit)
        assert focused(view, list) == ["fake-claude"]
        assert has_element?(view, "#{list} input[value=fake-claude][checked]")
      end

      # Without Retry nothing takes the focus.
      :atomics.put(answers, 1, 1)
      Platform.Hosting.AgentUsage.reset_cache()
      chooser = chooser!(a, saved!(a), "&credits=returned")
      assert_receive {:models, asker}, 2_000
      refute has_element?(chooser, "#character-connect-models-retry")
      send(asker, :go)
      _ = render_async(chooser, 2_000)
      assert has_element?(chooser, "#character-connect-models input[checked]")
      assert focused(chooser, "#character-connect-models") == []
    end

    # Looks it (`btn-disabled`, or `.ba-btn[aria-disabled]` in app.css) and says it.
    defp unavailable?(view, submit) do
      has_element?(view, ~s(#{submit}.btn-disabled[aria-disabled="true"])) or
        has_element?(view, ~s(#{submit}.ba-btn[aria-disabled="true"]))
    end

    # The models that take the focus when they appear.
    defp focused(view, list) do
      view |> q(list <> " input[phx-mounted*=focus]") |> LazyHTML.attribute("value")
    end

    # T7. Mutant: asked at the page's arrival only -> red.
    test "opening the builder or the chooser asks Burrow Cloud once", %{admin: a, member: m} do
      test = self()

      Req.Test.stub(CloudLink, fn conn ->
        send(test, {:cloud, conn.request_path})
        Plug.Conn.send_resp(conn, 500, "")
      end)

      Application.put_env(:platform, :burrow_cloud_link, url: "https://c.test", token: "t-ways")
      on_exit(fn -> Application.delete_env(:platform, :burrow_cloud_link) end)
      start_supervised!({CloudLink, poll_ms: 3_600_000})
      _ = :sys.get_state(CloudLink)
      assert_received {:cloud, _}

      # Each time the last look is a minute old.
      later = fn ->
        :sys.replace_state(CloudLink, &%{&1 | polled_at: &1.polled_at - 60_000})
      end

      once = fn ->
        assert_receive {:cloud, "/api/installs/v1/link"}, 5_000
        refute_receive {:cloud, _}, 200
        later.()
      end

      later.()

      link!(@off, %{})
      agent = saved!(a)

      for user <- [a, m] do
        view = open_path!(user, "/control")
        once.()
        view |> element("#add-agent-btn-sidebar") |> render_click()
        once.()
      end

      # Opened by the address: arriving and opening are one.
      _ = open_path!(a, "/control?create=1")
      once.()
      view = chooser!(a, agent)
      once.()
      view |> element("#character-connect-back") |> render_click()
      view |> element("#character-connect-open") |> render_click()
      once.()

      # Without Burrow Cloud nobody is asked.
      unlink!()
      _ = open_path!(a, "/control?create=1")
      refute_receive {:cloud, _}, 200
    end

    # Mutants: the old line; the old button; only the first of the states -> red.
    test "while a payment is under way, the last step offers nothing to buy", %{admin: a} do
      other = Platform.TenancyFixtures.root_admin!()
      dont = "We don't know yet if your payment went through. Don't pay again. "

      for {payment, contact, said} <- [
            {purchase(:confirming), nil, "Confirming your payment. This page updates by itself."},
            {purchase(:confirming, 60), nil,
             "Your payment is taking longer than usual. Don't pay again."},
            {purchase(:unresolved), nil, dont <> "Check back in a few minutes."},
            # There is no "Contact support" here, so the line doesn't ask for it.
            {purchase(:unresolved), "mailto:help@example.test",
             dont <> "Check back in a few minutes."}
          ],
          admin <- [a, other] do
        link!(Map.merge(@off, %{credit_purchase: payment, support_contact: contact}), %{})
        n = name()
        view = built(admin, n)
        assert ways(view) == ["credits", "install"]

        assert text(view, "#ba-ways-credits + label span.font-medium") ==
                 "Run it on Burrow credits"

        assert text(view, "#ba-ways-credits-line") == said
        assert text(view, "#ba-life") == "Save #{n} for later"
        assert has_element?(view, ~s(#ba-life[phx-disable-with="Save #{n} for later"]))
        refute text(view, "#ba-life-form") =~ ~r/buy/i

        # The other way is still there, with its own button.
        view |> form("#ba-life-form", %{"way" => "install"}) |> render_change()
        assert text(view, "#ba-life") == "Next: sign in"
      end
    end

    # Mutant: the builder isn't told of the payment's state -> red.
    test "the last step follows the payment by itself", %{admin: a} do
      link!(Map.put(@off, :credit_purchase, purchase(:confirming, 28)), %{})
      n = name()
      view = built(a, n)
      line = fn -> text(view, "#ba-ways-credits-line") end
      assert line.() =~ "Confirming your payment."
      assert_eventually(fn -> line.() =~ "taking longer than usual" end, 5_000)

      news!(%{credit_purchase: purchase(:failed)})
      assert line.() == "Buy credits next, then pick a model for #{n}."
      assert text(view, "#ba-life") == "Next: buy credits"

      news!(%{credit_purchase: purchase(:confirming)})
      assert text(view, "#ba-life") == "Save #{n} for later"

      news!(Map.put(@on, :credit_purchase, purchase(:credited)))
      assert text(view, "#ba-ways-metered-line") =~ "Pick a model next."
      assert text(view, "#ba-life") == "Next: pick a model"
    end

    # T8. Mutant: always off to buy -> red.
    test "a settling payment shows its state instead of a second trip to buy", %{admin: a} do
      for {state, said} <- [
            {Map.put(@off, :credit_purchase, purchase(:confirming)),
             "Confirming your payment. This page updates by itself."},
            {Map.put(@off, :credit_purchase, purchase(:unresolved)), "Don't pay again."}
          ] do
        link!(state, %{})
        n = name()
        view = built(a, n)
        life(view, "credits")
        agent = Repo.get_by!(Agent, name: n)
        assert_patch(view, "/control/#{agent.slug}?connect=1", 2_000)
        assert text(view, "#character-credits") =~ said
        refute has_element?(view, "[data-role=credits-buy]")
      end
    end

    # T9. Mutant: no install once credits are on -> red.
    test "with credits on, the subscription way leads to an agent with no credits setting", %{
      admin: a
    } do
      link!(@on, @prepaid)
      n = name()
      view = built(a, n)
      life(view, "install")
      agent = Repo.get_by!(Agent, name: n)
      refute Map.has_key?(agent.metadata || %{}, "usage")
      assert Platform.Agents.NativeAgents.get_managed_runtime(agent)

      # And one that was on credits leaves them.
      saved = saved!(a)
      chooser = chooser!(a, saved)
      chooser |> form("#character-connect-form", %{"way" => "install"}) |> render_submit()
      refute Map.has_key?(Repo.reload!(saved).metadata || %{}, "usage")
    end

    test "no price, and members read nothing of a payment", %{admin: a, member: m} do
      link!(Map.put(@off, :credit_purchase, purchase(:confirming)), %{})

      {:ok, %{agent: agent}} =
        Character.create(%{Character.new("scout") | n: name()}, m, way: :federate)

      refute render(chooser!(a, saved!(a))) =~ "$"
      view = open_path!(m, "/control/#{agent.slug}?connect=1")
      refute render(view) =~ "Confirming your payment"
    end
  end

  # ── The federate result's WebSocket URL (stage 4) ───────────────────

  describe "ws_url/1" do
    test "keeps a non-default port and maps http to ws" do
      assert CharacterWays.ws_url(URI.parse("http://localhost:4071")) ==
               "ws://localhost:4071/runtime/ws"
    end

    test "maps https to wss and leaves the default port out" do
      assert CharacterWays.ws_url(URI.parse("https://burrow.example.com")) ==
               "wss://burrow.example.com/runtime/ws"

      assert CharacterWays.ws_url(URI.parse("https://burrow.example.com:8443")) ==
               "wss://burrow.example.com:8443/runtime/ws"
    end

    test "keeps the endpoint's path prefix" do
      assert CharacterWays.ws_url(URI.parse("https://example.com/burrow/")) ==
               "wss://example.com/burrow/runtime/ws"
    end

    test "defaults to the endpoint's own URL config" do
      expected =
        PlatformWeb.Endpoint.struct_url()
        |> Map.update!(:scheme, &if(&1 == "https", do: "wss", else: "ws"))
        |> Map.put(:path, "/runtime/ws")
        |> URI.to_string()

      assert CharacterWays.ws_url() == expected
    end
  end

  # ── The gate table ───────────────────────────────────────────────────

  test "the builder's two entries in the one gate table", %{member: m, admin: a} do
    assert AccessAgents.builder_path(:none) == :builder_none

    for way <- [:native, :federate, {:native, :metered, "x"}],
        do: assert(AccessAgents.builder_path(way) == :builder)

    assert :builder in AccessAgents.owned_create_paths()
    assert :builder_none in AccessAgents.ownerless_create_paths()
    assert AccessAgents.may_create?(Scope.for_user(m), :builder)
    refute AccessAgents.may_create?(Scope.for_user(m), :builder_none)
    assert AccessAgents.may_create?(Scope.for_user(a), :builder_none)
  end

  # ── B-choose: a saved agent chooses a way ───────────────────────────

  describe "B-choose" do
    setup %{admin: a} do
      {:ok, %{agent: agent}} =
        Character.create(%{Character.new("scout") | n: name()}, a)

      %{saved: agent}
    end

    test "an admin connects a saved agent with federate; Back returns", %{
      conn: conn,
      admin: a,
      saved: agent
    } do
      {:ok, view, _html} = live(as(conn, a), ~p"/control/#{agent.slug}")
      view |> element("#character-connect-open") |> render_click()

      assert has_element?(view, "#character-connect-strip", agent.name)
      assert has_element?(view, "#character-connect-ways-federate[checked]")
      assert has_element?(view, "#character-connect-submit", "Next: connect your agent")
      refute render(view) =~ "for later"

      view |> element("#character-connect-back") |> render_click()
      refute has_element?(view, "#character-connect")

      view |> element("#character-connect-open") |> render_click()
      view |> form("#character-connect-form", %{"way" => "federate"}) |> render_submit()

      [runtime] = Repo.all(from(r in AgentRuntime, where: r.agent_id == ^agent.id))
      assert runtime.owner_user_id == a.id
      assert text(view, "#character-connect-federate-runtime-id") == runtime.runtime_id
      assert has_element?(view, "#character-connect-federate-strip", agent.name)
    end

    test "a member sees no Connect on an ownerless saved agent", %{
      conn: conn,
      member: m,
      saved: agent
    } do
      {:ok, view, _html} = live(as(conn, m), ~p"/control/#{agent.slug}")
      refute has_element?(view, "#character-connect-open")
      before = Repo.aggregate(AgentRuntime, :count)
      render_hook(view, "character_connect_open", %{})
      refute has_element?(view, "#character-connect")
      assert Repo.aggregate(AgentRuntime, :count) == before
    end
  end

  # ── Install starts the agent before its sign-in ─────────────────────

  # Task 01a289c9 stage 1: the host creates the agent's user on agent.start,
  # and the Claude sign-in runs as that user. `require_start: true` makes
  # the fake host answer a login start for a never-started agent `failed`,
  # as the real one does, so the sign-in link only appears if the install
  # way started the agent.
  describe "install starts the agent" do
    setup do
      host = start_supervised!({Platform.FakeAgentHost, require_start: true})
      %{host: host}
    end

    defp signs_in!(conn, user, agent, host) do
      {:ok, login, _html} = live(as(conn, user), ~p"/control/#{agent.slug}/claude-login")
      assert_eventually(fn -> has_element?(login, "a#connect-ai-claude-open") end, 3_000)
      assert agent.id in Platform.FakeAgentHost.started(host)
    end

    test "an admin's Run it on this install lands on a ready Claude sign-in", %{
      conn: conn,
      admin: a,
      host: host
    } do
      n = name()
      view = reveal(conn, a, n)
      life(view, "install")

      agent = Repo.get_by!(Agent, name: n)
      assert_redirect(view, ~p"/control/#{agent.slug}/claude-login")
      signs_in!(conn, a, agent, host)
    end

    test "a member under everyone runs it on the install and gets a ready sign-in", %{
      conn: conn,
      admin: a,
      member: m,
      host: host
    } do
      set!("everyone", a)
      n = name()
      view = reveal(conn, m, n)
      assert "install" in ways(view)
      life(view, "install")

      agent = Repo.get_by!(Agent, name: n)
      assert Platform.Agents.NativeAgents.get_managed_runtime(agent).owner_user_id == m.id
      assert_redirect(view, ~p"/control/#{agent.slug}/claude-login")
      signs_in!(conn, m, agent, host)
    end

    test "a saved character connected later with install gets a ready sign-in", %{
      conn: conn,
      admin: a,
      host: host
    } do
      {:ok, %{agent: saved}} = Character.create(%{Character.new("scout") | n: name()}, a)

      {:ok, view, _html} = live(as(conn, a), ~p"/control/#{saved.slug}")
      view |> element("#character-connect-open") |> render_click()
      view |> form("#character-connect-form", %{"way" => "install"}) |> render_submit()

      assert_redirect(view, ~p"/control/#{saved.slug}/claude-login")
      signs_in!(conn, a, Repo.get!(Agent, saved.id), host)
    end
  end
end
