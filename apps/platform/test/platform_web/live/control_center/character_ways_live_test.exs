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

  import Platform.AgentUsageFixtures,
    only: [agent_host!: 0, link!: 0, link!: 2, link_gemini!: 0, unlink!: 0]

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

    test "hosted, credits on: metered then federate", %{conn: conn, admin: a} do
      host!()
      link!()
      n = name()
      view = reveal(conn, a, n)

      assert ways(view) == ["metered", "federate"]

      assert text(view, "#ba-ways-metered-line") ==
               "Pick a model next. #{n} uses this install's agent credits."

      assert has_element?(view, "#ba-life", "Next: pick a model")
    end

    test "hosted, credits off: Run it on this install with Claude sign-in only", %{
      conn: conn,
      admin: a
    } do
      host!()
      link!(%{agent_credits: false}, %{})
      view = reveal(conn, a, name())

      assert ways(view) == ["install"]
      assert has_element?(view, "#ba-life", "Next: sign in")
    end

    test "hosted, usage suspended: the stopped row, aria-disabled, its action apart", %{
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
      assert text(view, "#ba-ways-stopped-line") =~ "an invoice is unpaid"
      assert has_element?(view, ~s{a#ba-ways-stopped-action[href="/admin#agent-usage"]})
      # The action is not inside the radio's label.
      assert view |> q("label #ba-ways-stopped-action") |> Enum.count() == 0
      assert has_element?(view, "#ba-life", "Save #{n} for later")
      refute has_element?(view, "#ba-ways-none")

      mview = reveal(conn, m, name())

      assert text(mview, "#ba-ways-stopped-line") ==
               "New agents can't reply right now. Ask an admin."

      refute has_element?(mview, "#ba-ways-stopped-action")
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
      assert_patch(view, ~p"/control/#{agent.slug}")
    end

    test "metered: Google's models are offered by name alone, and one can be picked", %{
      conn: conn,
      admin: a
    } do
      agent_host!()
      link_gemini!()
      n = name()
      view = reveal(conn, a, n)
      life(view, "metered")
      _ = render_async(view)

      # The default is unchanged, and other providers still show a price.
      assert has_element?(view, "#ba-model-list input[value=fake-claude][checked]")
      assert text(view, "label[for=ba-model-list-fake-claude]") =~ "$"

      for {id, label} <- [
            {"gemini-helium", "Gemini Helium"},
            {"gemini-4-neon", "Gemini 4 Neon"},
            {"gemini-4-carbon", "Gemini 4 Carbon"}
          ],
          do: assert(text(view, "label[for=ba-model-list-#{id}]") == label)

      view |> form("#ba-models", %{"model" => "gemini-4-neon"}) |> render_submit()
      agent = Repo.get_by!(Agent, name: n)
      assert agent.metadata["usage"]["model"] == "gemini-4-neon"
      assert %{harness: "openai_compatible"} = Repo.get!(AgentRuntime, agent.runtime_id)
      # The start runs outside this test: it must be done before the test is.
      assert_receive {:host_push, "agent.start", %{"agent_id" => id}}, 2_000
      assert id == agent.id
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
