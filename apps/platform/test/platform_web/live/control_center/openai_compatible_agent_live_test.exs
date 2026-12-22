defmodule PlatformWeb.ControlCenter.OpenaiCompatibleAgentLiveTest do
  @moduledoc """
  An `openai_compatible` native agent on Agent Resources (task 01a2337d
  stage 4): its harness named for what runs, its two conditions in words with
  what would change them, Restart through the existing path, and "Recent
  output" only through `Redact`.

  The agent host is THIS test process (`Reconciler.host_joined/2`): commands
  arrive as `{:agent_host_push, event, payload}`, observations go through
  `Reconciler.agent_state/2`, and the pane answer goes through the real
  channel handler (`PlatformWeb.AgentHostChannel.handle_in/3`).

  Mutants these name:

    * name the harness "Claude Code" (the old fallback) -> "the row and the
      header name the harness that runs";
    * drop `harness` in the channel's pane relay (it was dropped before this
      stage, so the endpoint rules never ran) -> "Recent output is redacted
      with the endpoint rules".
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.AgentHost.Reconciler
  alias Platform.Agents.NativeAgents
  alias Platform.Repo
  alias Platform.Tenancy.OrgMembership

  @proc "sandbox_unavailable: bwrap: Can't mount proc on /newroot/proc: Permission denied"

  defp member! do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "endpoint-cc-#{n}@example.com",
        name: "Endpoint CC #{n}",
        oidc_sub: "oidc-endpoint-cc-#{n}"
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

  defp observe!(agent, state, detail) do
    :ok =
      Reconciler.agent_state(self(), %{
        "agent_id" => agent.id,
        "state" => state,
        "detail" => detail
      })
  end

  setup %{conn: conn} do
    previous = Application.get_env(:platform, :agent_host_token)
    Application.put_env(:platform, :agent_host_token, "agent-host-token-01a2337d-s4-cc")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:platform, :agent_host_token, previous),
        else: Application.delete_env(:platform, :agent_host_token)
    end)

    :ok = Reconciler.host_joined(self(), %{"profile" => "full_machine"})
    owner = member!()

    {:ok, agent, runtime} =
      NativeAgents.create(owner.id, %{name: "Pia", harness: "openai_compatible"})

    {:ok, _} = NativeAgents.set_desired_state(runtime, "running")
    %{conn: init_test_session(conn, current_user_id: owner.id), agent: agent}
  end

  test "the row and the header name the harness that runs", %{conn: conn, agent: agent} do
    observe!(agent, "running", nil)

    {:ok, view, _html} = live(conn, ~p"/control")
    row = view |> element("#agent-row-#{agent.slug}") |> render()
    assert row =~ "OpenAI-compatible endpoint on this server"
    refute row =~ "Claude Code"
    refute has_element?(view, "#agent-row-#{agent.slug} [data-role=row-tag]")

    {:ok, view, _html} = live(conn, ~p"/control/#{agent.slug}")
    assert has_element?(view, "#native-agent-meta", "OpenAI-compatible endpoint on this server")
    refute view |> element("#native-agent-meta") |> render() =~ "Claude Code"
    refute has_element?(view, "#native-agent-condition")
    # No Claude login panel or summary for an agent that has no Claude login.
    refute render(view) =~ "Claude login"
    refute render(view) =~ "to Claude"
  end

  test "sandbox unavailable: tagged, explained with the reason and what would change it",
       %{conn: conn, agent: agent} do
    observe!(agent, "crashed", @proc)

    {:ok, view, _html} = live(conn, ~p"/control")

    assert has_element?(
             view,
             "#agent-row-#{agent.slug} [data-role=row-tag] .hero-exclamation-circle.text-error"
           )

    assert has_element?(
             view,
             "#agent-row-#{agent.slug} [data-role=row-tag]",
             "No sandbox"
           )

    assert has_element?(view, "#agent-row-#{agent.slug} [data-role=row-action]", "Restart")

    {:ok, view, _html} = live(conn, ~p"/control/#{agent.slug}")
    assert has_element?(view, "#native-agent-condition[data-condition=sandbox_unavailable]")

    explanation = view |> element("#native-agent-condition-explanation") |> render()
    assert explanation =~ "can&#39;t create the per-agent sandbox Pia runs in"
    assert explanation =~ "Can&#39;t mount proc on /newroot/proc: Permission denied"

    assert has_element?(
             view,
             "#native-agent-condition-fix",
             "This kind of agent runs on full-machine installs."
           )

    refute render(view) =~ "unmask"
    refute render(view) =~ "label=disable"
  end

  test "endpoint unreachable: running, a warning, the fix; Restart goes through restart_agent",
       %{conn: conn, agent: agent} do
    observe!(agent, "running", "endpoint_unreachable: connect ECONNREFUSED")

    {:ok, view, _html} = live(conn, ~p"/control")

    assert has_element?(
             view,
             "#agent-row-#{agent.slug} [data-role=row-tag].bg-warning",
             "Endpoint unreachable"
           )

    {:ok, view, _html} = live(conn, ~p"/control/#{agent.slug}")
    assert has_element?(view, "#native-agent-condition[data-condition=endpoint_unreachable]")
    assert has_element?(view, "#native-agent-condition-explanation", "connect ECONNREFUSED")
    assert has_element?(view, "#native-agent-condition-fix", "Check that the endpoint is up")

    # The existing Restart: an agent.restart for this agent reaches the host.
    agent_id = agent.id
    view |> element("#native-restart") |> render_click()
    assert_receive {:agent_host_push, "agent.restart", %{"agent_id" => ^agent_id}}, 2_000
  end

  test "Recent output is redacted with the endpoint rules", %{conn: conn, agent: agent} do
    observe!(agent, "running", nil)
    {:ok, view, _html} = live(conn, ~p"/control/#{agent.slug}")

    agent_id = agent.id

    click =
      Task.async(fn ->
        view |> element("#native-recent-output-load") |> render_click()
      end)

    assert_receive {:agent_host_push, "agent.pane", %{"agent_id" => ^agent_id, "ref" => ref}},
                   2_000

    # The host marks this harness's pane (services/agent-host host.ts).
    {:reply, :ok, _} =
      PlatformWeb.AgentHostChannel.handle_in(
        "agent.pane",
        %{
          "ref" => ref,
          "agent_id" => agent_id,
          "lines" => [
            "turn ok",
            ~s(request failed {"apiKey": "CANARY-JSON-0123456789"}),
            "token=CANARY-ENV-0123456789"
          ],
          "harness" => "openai_compatible"
        },
        %Phoenix.Socket{}
      )

    html = Task.await(click, 5_000)
    assert html =~ "turn ok"
    refute html =~ "CANARY-JSON-0123456789"
    refute html =~ "CANARY-ENV-0123456789"
    assert html =~ "[redacted]"
  end

  describe "a refused token and missing tools, on every harness (task 01a29e5b)" do
    for harness <- ~w(claude_code codex openai_compatible) do
      test "#{harness}: the tag, the words and Restart", %{conn: conn} do
        owner = member!()
        conn = init_test_session(conn, current_user_id: owner.id)

        {:ok, agent, runtime} =
          NativeAgents.create(owner.id, %{name: "Wren", harness: unquote(harness)})

        {:ok, _} = NativeAgents.set_desired_state(runtime, "running")
        observe!(agent, "crashed", "token_refused")
        {:ok, view, _html} = live(conn, ~p"/control/#{agent.slug}")
        row = "#agent-row-#{agent.slug}"

        assert has_element?(view, "#{row} [data-role=row-tag]", "Token refused")
        assert has_element?(view, "#native-agent-condition[data-condition=token_refused]")
        assert has_element?(view, "#native-agent-condition.border-error\\/40")

        assert has_element?(
                 view,
                 "#native-agent-condition-explanation",
                 "Wren was not started because Burrow refused its token."
               )

        assert has_element?(view, "#native-agent-condition-fix", "That gives it a new token.")

        agent_id = agent.id
        view |> element("#native-restart") |> render_click()
        assert_receive {:agent_host_push, "agent.restart", %{"agent_id" => ^agent_id}}, 2_000

        # The open page follows the host: waiting, then up without its tools, then well.
        observe!(agent, "starting", "waiting_for_burrow")
        assert has_element?(view, "#{row} [data-role=row-tag]", "Starting")
        refute has_element?(view, "#native-agent-condition")

        observe!(agent, "running", "burrow_tools_missing")
        assert has_element?(view, "#{row} [data-role=row-tag].bg-warning", "No Burrow tools")
        assert has_element?(view, "#{row} [data-role=row-action]", "Restart")
        assert has_element?(view, "#native-agent-condition[data-condition=burrow_tools_missing]")
        assert has_element?(view, "#native-agent-condition.border-warning\\/40")
        assert has_element?(view, "#native-agent-condition-fix", "Restart the agent.")
        assert has_element?(view, "#native-restart:not([disabled])")

        observe!(agent, "running", nil)
        refute has_element?(view, "#{row} [data-role=row-tag]")
        refute has_element?(view, "#native-agent-condition")
      end
    end
  end
end
