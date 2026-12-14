defmodule PlatformWeb.AgentClaudeLoginLiveTest do
  @moduledoc """
  `/control/:agent_slug/claude-login` (issue #405): any Claude Code agent this
  install runs signs in with a Claude Pro or Max plan, by its owner, with the
  same two steps Connect your AI gives Burrow. On legacypie (2026-12-14) a
  member's own agent could only take an API key.

  The agent host is `Platform.AgentHost.FakeHost`, as in
  `connect_ai_live_test.exs`: it answers `agent.claude_login_start` with a
  fake claude.com URL and accepts `FakeHost.claude_login_code/0`.

  Mutants these name:

    * drop the `can_manage?/2` check in `mount/3` → "a member who does not
      own the agent is sent back" fails;
    * drop the harness check → "a Codex agent has no Claude sign-in" fails;
    * assign the raw code anywhere → "the owner signs their agent in" fails
      on `state_text/1`.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Platform.AsyncAssertions

  alias Platform.Accounts.User
  alias Platform.AgentHost.{FakeHost, Reconciler}
  alias Platform.Agents.NativeAgents
  alias Platform.Repo
  alias Platform.Tenancy.OrgMembership

  defp member!(label) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "claude-login-#{label}-#{n}@example.com",
        name: "Claude login #{label} #{n}",
        oidc_sub: "oidc-claude-login-#{label}-#{n}"
      })

    %OrgMembership{}
    |> OrgMembership.changeset(%{
      user_id: user.id,
      org_id: Platform.TenancyFixtures.acme_org_id(),
      role: "member"
    })
    |> Repo.insert!()

    user
  end

  defp agent!(owner, name, harness \\ "claude_code") do
    {:ok, agent, runtime} = NativeAgents.create(owner.id, %{name: name, harness: harness})
    {:ok, _runtime} = NativeAgents.set_desired_state(runtime, "running")
    agent
  end

  defp as(conn, user), do: Plug.Test.init_test_session(conn, %{"current_user_id" => user.id})

  defp with_short_login_timeout(_context) do
    previous = Application.get_env(:platform, PlatformWeb.ConnectAiLive)

    Application.put_env(
      :platform,
      PlatformWeb.ConnectAiLive,
      Keyword.put(previous || [], :claude_login_timeout_ms, 300)
    )

    on_exit(fn ->
      if previous,
        do: Application.put_env(:platform, PlatformWeb.ConnectAiLive, previous),
        else: Application.delete_env(:platform, PlatformWeb.ConnectAiLive)
    end)

    :ok
  end

  # The whole LiveView process state, structs flattened, so a LoginCode's
  # redacted Inspect cannot hide one.
  defp state_text(view) do
    inspect(:sys.get_state(view.pid),
      limit: :infinity,
      printable_limit: :infinity,
      structs: false
    )
  end

  setup :with_short_login_timeout

  setup do
    fake = start_supervised!({FakeHost, report_after_ms: 0})
    assert_eventually(fn -> Reconciler.host_pid() == fake end, 3_000)
    owner = member!("owner")
    %{owner: owner, agent: agent!(owner, "Dough")}
  end

  test "the owner signs their agent in: open Claude, paste the code, Connected", %{
    conn: conn,
    owner: owner,
    agent: agent
  } do
    {:ok, view, html} = live(as(conn, owner), ~p"/control/#{agent.slug}/claude-login")

    assert html =~ "Sign Dough in to Claude"
    assert has_element?(view, "#agent-claude-login-back[href='/control/#{agent.slug}']", "Dough")

    # Step 1: the host's link, one click, a new tab; step 2 locked.
    assert_eventually(fn -> has_element?(view, "a#connect-ai-claude-open") end, 3_000)
    assert has_element?(view, "a#connect-ai-claude-open[target=_blank]", "Open Claude sign-in")
    assert has_element?(view, "#connect-ai-claude-locked", "Do step 1 first.")

    view |> element("a#connect-ai-claude-open") |> render_click()
    assert has_element?(view, "#connect-ai-claude-opened", "Opened in a new tab")

    # Step 2: the code is wrapped, cleared in the browser and never assigned.
    code = FakeHost.claude_login_code()
    html = view |> form("#connect-ai-claude-form", %{"code" => code}) |> render_submit()
    assert_push_event(view, "connect-ai-clear-code", %{})
    refute html =~ code
    state = state_text(view)
    assert state =~ agent.slug
    refute state =~ code
    refute state =~ "AgentHost.LoginCode"

    assert_eventually(
      fn ->
        has_element?(
          view,
          "#connect-ai-claude-connected .text-success",
          "Connected as owner@example.com · Claude Max"
        )
      end,
      3_000
    )

    refute render(view) =~ code
  end

  test "a bad code says so in plain words and offers a fresh link", %{
    conn: conn,
    owner: owner,
    agent: agent
  } do
    {:ok, view, _html} = live(as(conn, owner), ~p"/control/#{agent.slug}/claude-login")
    assert_eventually(fn -> has_element?(view, "a#connect-ai-claude-open") end, 3_000)
    view |> element("a#connect-ai-claude-open") |> render_click()

    view
    |> form("#connect-ai-claude-form", %{"code" => "not-the-code-" <> String.duplicate("x", 20)})
    |> render_submit()

    assert_eventually(
      fn -> has_element?(view, "#connect-ai-claude-error[data-reason=bad_code]") end,
      3_000
    )

    assert_eventually(fn -> has_element?(view, "a#connect-ai-claude-open") end, 3_000)
  end

  test "a member who does not own the agent is sent back to its page", %{
    conn: conn,
    agent: agent
  } do
    other = member!("other")

    assert {:error, {:live_redirect, %{to: to, flash: flash}}} =
             live(as(conn, other), ~p"/control/#{agent.slug}/claude-login")

    assert to == "/control/#{agent.slug}"
    assert flash["error"] =~ "Only someone who manages Dough"
  end

  test "a Codex agent has no Claude sign-in", %{conn: conn, owner: owner} do
    codex = agent!(owner, "Cody", "codex")

    assert {:error, {:live_redirect, %{to: to, flash: flash}}} =
             live(as(conn, owner), ~p"/control/#{codex.slug}/claude-login")

    assert to == "/control/#{codex.slug}"
    assert flash["error"] =~ "doesn't run Claude Code"
  end

  test "an unknown slug goes back to Agents", %{conn: conn, owner: owner} do
    assert {:error, {:live_redirect, %{to: "/control"}}} =
             live(as(conn, owner), ~p"/control/no-such-agent/claude-login")
  end
end
