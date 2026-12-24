defmodule PlatformWeb.AgentChatgptLoginLiveTest do
  @moduledoc """
  `/control/:agent_slug/chatgpt-login` (task 01a29f4c): any Codex agent this
  install runs signs in to ChatGPT, by whoever manages it, with the card
  Connect your AI has for Burrow; and every "Log in" leads there.

  The agent host is a process of this test: it forwards every push here and
  says what the test reports through it. All codes are fake.

  Mutants these name:

    * M1 drop `can_manage?/2` on mount, M2 ask it only on mount -> T3;
    * M3 put the code in the first HTML, M4 assign the host's raw entry -> T4;
    * M5 "Connected to ChatGPT" for any running agent, M6 a login the host does
      not name is no login -> T5;
    * M7 no limit on the wait, M8 "Try again" whatever is on the screen -> T6;
    * M9 drop the credits phase -> T8;
    * M10 the Codex panel after the operator one -> T11;
    * M11 the chat row's old path -> T9.

  M12 (the Claude line for a Codex agent) is in `Platform.Chat.ReplyFailureTest`.
  """
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import Platform.AsyncAssertions

  import Platform.LeaveCreditsFixtures,
    only: [
      host_joins!: 0,
      leave_credits_setup: 0,
      put_env!: 2,
      pushed_starts: 1,
      running_credits_agent!: 2,
      report!: 3
    ]

  alias Platform.Accounts.User
  alias Platform.AgentHost.Reconciler
  alias Platform.Agents.{Agent, Burrow, Character, NativeAgents}
  alias Platform.Chat.Message
  alias Platform.Inbox.Item
  alias Platform.Repo
  alias Platform.Tenancy.OrgMembership
  alias PlatformWeb.AgentChatgptLoginLive
  alias PlatformWeb.Components.ReplyFailureRow

  @url "https://auth.openai.com/codex/device"
  @code "ABCD-1F2G3"
  @new_code "WXYZ-9K8L7"

  setup do
    put_env!(:agent_host_token, "agent-host-token-01a29f4c")
    host_joins!()
    owner = member!("owner")
    %{owner: owner, agent: agent!(owner, "Cody")}
  end

  # ── The code ────────────────────────────────────────────────────────

  test "T1 a Codex agent's page shows its link and code, and follows a new code", %{
    conn: conn,
    owner: owner,
    agent: agent
  } do
    {:ok, view, _html} = open(conn, owner, agent)

    # Nothing from the host yet.
    assert has_element?(view, "#connect-ai-code-pending", "Getting a fresh code...")
    assert has_element?(view, "#agent-chatgpt-login-back[href='/control/#{agent.slug}']", "Cody")

    shows_code!(agent, @code)
    assert has_element?(view, "#agent-chatgpt-login-heading", "Sign Cody in to ChatGPT")

    assert has_element?(
             view,
             "#agent-chatgpt-login-subhead",
             "Use your ChatGPT account. No API key needed."
           )

    assert has_element?(view, "#connect-ai-code", @code)
    assert has_element?(view, "#connect-ai-code-copy[data-clipboard-text='#{@code}']", "Copy")

    assert has_element?(
             view,
             "a#connect-ai-codex-open[target=_blank][href='#{@url}']",
             "Open ChatGPT sign-in"
           )

    assert has_element?(view, "#agent-chatgpt-login-waiting", "Waiting for sign-in...")

    shows_code!(agent, @new_code)
    assert has_element?(view, "#connect-ai-code", @new_code)
    refute render(view) =~ @code

    # The person approved: the agent comes up, and the code is gone at once.
    report!(agent, "starting", %{})
    assert has_element?(view, "#agent-chatgpt-login-starting", "Cody is starting...")
    refute render(view) =~ @new_code

    report!(agent, "running", %{"login_kind" => "chatgpt"})
    assert has_element?(view, "#agent-chatgpt-login-connected", "Connected to ChatGPT")
    assert has_element?(view, "#agent-chatgpt-login-running", "Cody is running.")
    refute has_element?(view, "#connect-ai-codex-card")
  end

  test "T2 a Claude Code agent keeps the Claude panel and page", %{conn: conn, owner: owner} do
    claude = agent!(owner, "Ada", "claude_code")
    report!(claude, "needs_login", %{"login" => %{"step" => "login"}})

    {:ok, view, _html} = live(as(conn, owner), ~p"/control/#{claude.slug}")
    assert has_element?(view, "#native-login h2", "Log Ada in to Claude")
    assert has_element?(view, "#native-login-claude-login")
    assert has_element?(view, "#native-api-key-form")
    refute text_of(view, "#native-login") =~ "ChatGPT"

    {:ok, view, _html} = live(as(conn, owner), ~p"/control/#{claude.slug}/claude-login")
    assert has_element?(view, "#connect-ai-claude-card")

    assert sent_back(open(conn, owner, claude)) ==
             {"/control/#{claude.slug}", "Ada doesn't run Codex, so it has no ChatGPT sign-in."}
  end

  describe "T3 someone who can't manage the agent" do
    test "is sent back and never gets the code", %{conn: conn, agent: agent} do
      shows_code!(agent, @code)
      other = member!("other")

      assert sent_back(open(conn, other, agent)) ==
               {"/control/#{agent.slug}", "Only someone who manages Cody can sign it in."}

      # Not in the plain HTTP answer either.
      refute conn |> as(other) |> get(page(agent)) |> Map.get(:resp_body) =~ @code

      {:ok, view, html} = live(as(conn, other), ~p"/control/#{agent.slug}")
      refute html =~ @code
      refute html =~ @url
      assert has_element?(view, "#native-login", "Someone who manages Cody can log it in.")
      refute has_element?(view, "#native-login-chatgpt-login")
    end

    test "and an unknown agent leads back to the list", %{conn: conn, owner: owner} do
      assert {:error, {:live_redirect, %{to: "/control", flash: flash}}} =
               live(as(conn, owner), "/control/no-such-agent/chatgpt-login")

      assert flash["error"] == "That agent was not found."
    end

    test "an owner who hands the agent over loses the code at once", %{
      conn: conn,
      owner: owner,
      agent: agent
    } do
      shows_code!(agent, @code)
      {:ok, view, _html} = open(conn, owner, agent)
      assert has_element?(view, "#connect-ai-code", @code)

      {:ok, _runtime} = NativeAgents.transfer_owner(owner, agent, member!("heir").id)
      assert {_path, flash} = assert_redirect(view, 1_000)
      assert flash["error"] == "Only someone who manages Cody can sign it in."
    end

    test "an admin who stops being one loses it at the host's next word", %{
      conn: conn,
      agent: agent
    } do
      admin = admin!()
      shows_code!(agent, @code)
      {:ok, view, _html} = open(conn, admin, agent)
      assert has_element?(view, "#connect-ai-code", @code)

      demote!(admin)
      shows_code!(agent, @new_code)
      assert_redirect(view, "/control/#{agent.slug}", 1_000)
    end

    test "and no button works for them any more", %{conn: conn, agent: agent} do
      admin = admin!()
      report!(agent, "stopped", %{})
      _the_hosts_own_start = pushed_starts(agent)
      {:ok, view, _html} = open(conn, admin, agent)

      # What the host says after this reaches nobody: only the button asks.
      demote!(admin)
      render_click(element(view, "#agent-chatgpt-login-start"))
      assert_redirect(view, "/control/#{agent.slug}", 1_000)
      assert pushed_starts(agent) == []
    end
  end

  test "T4 the code is only on the live screen", %{conn: conn, owner: owner, agent: agent} do
    Process.flag(:trap_exit, true)
    shows_code!(agent, @code)

    first = conn |> as(owner) |> get(page(agent))
    assert first.status == 200
    assert first.resp_body =~ "Getting a fresh code..."
    refute first.resp_body =~ @code
    # Nor the module's name, which the phone header prints for a view it doesn't know.
    refute first.resp_body =~ "AgentChatgptLogin"

    log =
      capture_log(fn ->
        {:ok, view, _html} = open(conn, owner, agent)
        assert has_element?(view, "#connect-ai-code", @code)
        assert page_title(view) =~ "Cody · Sign in to ChatGPT"
        refute page_title(view) =~ @code

        # The process holds it where no print shows it, and nothing raw.
        printed = inspect(:sys.get_state(view.pid), limit: :infinity, printable_limit: :infinity)
        assert printed =~ "DeviceLogin"
        refute printed =~ @code

        render_hook(view, "made_up", %{"anything" => @code})

        # A crash report prints the whole state.
        ref = Process.monitor(view.pid)
        catch_exit(GenServer.call(view.pid, :no_such_call))
        assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 3_000
      end)

    assert log =~ "refused event"
    assert log =~ "terminating"
    refute log =~ @code

    for text <- Repo.all(from(m in Message, select: m.content)), do: refute(text =~ @code)

    for item <- Repo.all(Item),
        do: refute(inspect(Map.from_struct(item), limit: :infinity) =~ @code)
  end

  test "T5 ChatGPT is named only after the host reported that login", %{
    conn: conn,
    owner: owner,
    agent: agent
  } do
    {:ok, view, _html} = open(conn, owner, agent)

    for {kind, named?, card?} <- [
          {"chatgpt", true, false},
          {"api_key", false, false},
          {"unknown", false, false},
          # A host from before the field.
          {nil, false, false},
          # The login credits left behind: nobody is signed in to ChatGPT.
          {"relay", false, true}
        ] do
      report!(agent, "running", if(kind, do: %{"login_kind" => kind}, else: %{}))

      shown =
        {has_element?(view, "#agent-chatgpt-login-connected"),
         has_element?(view, "#connect-ai-codex-card")}

      assert {kind, shown} == {kind, {named?, card?}}
      assert has_element?(view, "#agent-chatgpt-login-running", "Cody is running.") == not card?
    end
  end

  # ── When nothing comes ──────────────────────────────────────────────

  test "T6 no code within the limit offers Try again, once", %{
    conn: conn,
    owner: owner,
    agent: agent
  } do
    put_env!(AgentChatgptLoginLive, code_wait_ms: 200)
    report!(agent, "needs_login", %{})
    _the_hosts_own_start = pushed_starts(agent)
    {:ok, view, _html} = open(conn, owner, agent)

    # Not before the limit, whoever sends it.
    render_click(view, "chatgpt_login_retry", %{})
    assert pushed_starts(agent) == []

    assert_eventually(fn -> has_element?(view, "#agent-chatgpt-login-retry") end, 3_000)

    assert has_element?(
             view,
             "#agent-chatgpt-login-late",
             "Burrow's agent server didn't answer in time. Try again."
           )

    view |> element("#agent-chatgpt-login-retry", "Try again") |> render_click()
    assert [{"agent.restart", _env}] = pushed_starts(agent)
    refute has_element?(view, "#agent-chatgpt-login-retry")

    # Still nothing: the offer comes back.
    assert_eventually(fn -> has_element?(view, "#agent-chatgpt-login-retry") end, 3_000)

    # A code somebody may be typing in is not taken away.
    shows_code!(agent, @code)
    refute has_element?(view, "#agent-chatgpt-login-retry")
    render_click(view, "chatgpt_login_retry", %{})
    assert pushed_starts(agent) == []
    assert has_element?(view, "#connect-ai-code", @code)
  end

  test "T7 host offline: no card, no code; back online: the code", %{
    conn: conn,
    owner: owner,
    agent: agent
  } do
    shows_code!(agent, @code)
    {:ok, view, _html} = open(conn, owner, agent)
    assert has_element?(view, "#connect-ai-code", @code)

    send(Reconciler.host_pid(), :stop)

    assert_eventually(fn -> has_element?(view, "#agent-chatgpt-login-host-offline") end, 3_000)
    assert text_of(view, "#agent-chatgpt-login-host-offline") =~ "there is nothing to sign in"
    refute has_element?(view, "#connect-ai-codex-card")
    refute render(view) =~ @code

    host_joins!()
    shows_code!(agent, @new_code)
    assert_eventually(fn -> has_element?(view, "#connect-ai-code", @new_code) end, 3_000)
  end

  test "T8 opening the page of a credits agent changes nothing", %{conn: conn} do
    %{admin: admin} = leave_credits_again()
    {agent, _key} = running_credits_agent!(admin, "fake-gpt")
    _its_start = pushed_starts(agent)
    before = {Repo.reload!(agent).metadata, credentials(agent)}

    {:ok, view, _html} = open(conn, admin, agent)

    assert text_of(view, "#agent-chatgpt-login-credits") ==
             PlatformWeb.ControlCenter.CharacterWays.credits_line(agent.name)

    refute has_element?(view, "#connect-ai-codex-card")
    refute has_element?(view, "#agent-chatgpt-login button")
    refute has_element?(view, "#agent-chatgpt-login-subhead")

    assert {Repo.reload!(agent).metadata, credentials(agent)} == before
    assert pushed_starts(agent) == []
  end

  # ── The ways in ─────────────────────────────────────────────────────

  test "T9 every Log in leads to the right page", %{conn: conn, agent: cody} do
    admin = admin!()
    ada = agent!(admin, "Ada", "claude_code")
    {:ok, burrow} = Burrow.ensure(admin.id, "codex")

    for {agent, state, list, panel_link} <- [
          {cody, code(@code), "/control/#{cody.slug}/chatgpt-login",
           "#native-login-chatgpt-login"},
          {ada, %{"login" => %{"step" => "login"}}, "/control/#{ada.slug}",
           "#native-login-claude-login"},
          {burrow, code(@new_code), "/setup/connect-ai", "#native-login-chatgpt-login"}
        ] do
      report!(agent, "needs_login", state)
      {:ok, view, html} = live(as(conn, admin), ~p"/control/#{agent.slug}")

      assert has_element?(
               view,
               ~s(#agent-row-#{agent.slug} a[data-role=row-action][href="#{list}"]),
               "Log in"
             )

      assert ReplyFailureRow.action_path("needs_login", agent) == list
      assert ReplyFailureRow.action_path("stopped", agent) == "/control/#{agent.slug}"

      link = if agent.id == ada.id, do: "/control/#{ada.slug}/claude-login", else: list
      assert has_element?(view, ~s(#{panel_link}[href="#{link}"]))
      # The page an agent is managed on never shows the code itself.
      refute html =~ @code
      refute html =~ @new_code
    end

    {:ok, burrow} = Burrow.ensure(admin.id, "claude_code")
    assert ReplyFailureRow.action_path("needs_login", burrow) == "/setup/connect-ai"
  end

  test "T11 operator mode doesn't change a Codex agent's panel", %{
    conn: conn,
    owner: owner,
    agent: agent
  } do
    shows_code!(agent, @code)
    api_key = panel_html(conn, owner, agent)
    put_env!(:native_agent_login, :operator)
    operator = panel_html(conn, owner, agent)

    for html <- [api_key, operator] do
      assert html =~ "Sign Cody in to ChatGPT"

      assert html =~
               "Cody runs Codex on this server. It can&#39;t answer until someone signs it in to ChatGPT."

      refute html =~ "Claude"
      refute html =~ "Anthropic"
      refute html =~ "docker exec"
      refute html =~ "<form"
    end
  end

  test "T13 two agents waiting at once: each page shows only its own code", %{
    conn: conn,
    owner: owner,
    agent: agent
  } do
    second = agent!(owner, "Dora")
    shows_code!(agent, @code)
    shows_code!(second, @new_code)

    {:ok, one, _html} = open(conn, owner, agent)
    {:ok, two, _html} = open(conn, owner, second)
    # Two managers of one agent see the same code.
    {:ok, admins, _html} = open(conn, admin!(), agent)

    assert has_element?(one, "#connect-ai-code", @code)
    assert has_element?(admins, "#connect-ai-code", @code)
    assert has_element?(two, "#connect-ai-code", @new_code)
    refute render(one) =~ @new_code
    refute render(two) =~ @code

    report!(agent, "running", %{"login_kind" => "chatgpt"})
    assert has_element?(admins, "#agent-chatgpt-login-connected")
    assert has_element?(two, "#connect-ai-code", @new_code)
  end

  test "T14 stopped and crashed: the button starts or restarts exactly once", %{
    conn: conn,
    owner: owner,
    agent: agent
  } do
    {:ok, view, _html} = open(conn, owner, agent)

    for {state, line, label, event} <- [
          {"stopped", "Cody is stopped.", "Start Cody", "agent.start"},
          {"crashed", "Cody stopped unexpectedly while starting.", "Restart Cody",
           "agent.restart"}
        ] do
      report!(agent, state, %{})
      _the_hosts_own_start = pushed_starts(agent)
      assert has_element?(view, "#agent-chatgpt-login-down", line)
      refute has_element?(view, "#connect-ai-codex-card")

      view |> element("#agent-chatgpt-login-start", label) |> render_click()
      # A second click that was already on its way.
      render_click(view, "chatgpt_login_start", %{})
      assert [{^event, _env}] = pushed_starts(agent)
      assert has_element?(view, "#connect-ai-code-pending")
    end

    # Task 01a2a006: the host could not clear the old login, and says so.
    report!(agent, "crashed", %{"detail" => "credits_login_left: not a plain file"})
    down = text_of(view, "#agent-chatgpt-login-down")
    assert down =~ "Cody can't start because its old Burrow credits login couldn't be removed."
    refute down =~ "plain file"
  end

  test "a character agent carries its strip until it runs", %{conn: conn, owner: owner} do
    {:ok, %{agent: agent}} =
      Character.create(%{Character.new("scout") | n: "Wren"}, owner, way: :native)

    {:ok, _runtime} = NativeAgents.set_harness(agent, "codex")
    shows_code!(agent, @code)
    {:ok, view, _html} = open(conn, owner, agent)
    assert has_element?(view, "#agent-chatgpt-login-strip", "Wren")

    report!(agent, "running", %{"login_kind" => "chatgpt"})
    refute has_element?(view, "#agent-chatgpt-login-strip")
  end

  # ── Fixtures ────────────────────────────────────────────────────────

  defp member!(label, role \\ "member") do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "chatgpt-login-#{label}-#{n}@example.com",
        name: "ChatGPT login #{label} #{n}",
        oidc_sub: "oidc-chatgpt-login-#{label}-#{n}"
      })

    %OrgMembership{}
    |> OrgMembership.changeset(%{
      user_id: user.id,
      org_id: Platform.TenancyFixtures.acme_org_id(),
      role: role
    })
    |> Repo.insert!()

    user
  end

  defp admin!, do: member!("admin", "admin")

  defp demote!(user) do
    {1, _} =
      Repo.update_all(from(m in OrgMembership, where: m.user_id == ^user.id),
        set: [role: "member"]
      )
  end

  defp agent!(owner, name, harness \\ "codex") do
    {:ok, agent, runtime} = NativeAgents.create(owner.id, %{name: name, harness: harness})
    {:ok, _runtime} = NativeAgents.set_desired_state(runtime, "running")
    agent
  end

  defp as(conn, user), do: Plug.Test.init_test_session(conn, %{"current_user_id" => user.id})
  defp page(%Agent{slug: slug}), do: ~p"/control/#{slug}/chatgpt-login"
  defp open(conn, user, agent), do: live(as(conn, user), page(agent))

  defp code(code),
    do: %{
      "detail" => "device_code",
      "login" => %{"step" => "device_code", "url" => @url, "code" => code}
    }

  defp shows_code!(agent, code), do: report!(agent, "needs_login", code(code))

  defp sent_back({:error, {:live_redirect, %{to: to, flash: flash}}}), do: {to, flash["error"]}

  defp text_of(view, selector) do
    view
    |> element(selector)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> squish()
  end

  defp squish(text), do: text |> String.split() |> Enum.join(" ")

  defp panel_html(conn, user, agent) do
    {:ok, view, _html} = live(as(conn, user), ~p"/control/#{agent.slug}")
    view |> element("#native-login") |> render() |> squish()
  end

  defp credentials(agent) do
    [scope: {:agent, agent.id}]
    |> Platform.Vault.list()
    |> Enum.map(&{&1.slug, &1.updated_at})
    |> Enum.sort()
  end

  # `leave_credits_setup/0` brings a host of its own; this file's goes first.
  defp leave_credits_again do
    ref = Process.monitor(Reconciler.host_pid())
    send(Reconciler.host_pid(), :stop)
    assert_receive {:DOWN, ^ref, :process, _pid, _reason}
    leave_credits_setup()
  end
end
