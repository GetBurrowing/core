defmodule PlatformWeb.Components.ReplyFailureRowTest do
  @moduledoc """
  The reply-failure chat row (task 01a10322 stage 4): a system row, not a
  bubble, whose action depends on who is reading. A viewer
  `NativeAgents.can_manage?/2` admits sees the cause's action, linking to the
  agent on Agent Resources; anyone else reads the hand-off line.

  Mutants these name:

    * render the action for every viewer → the non-manager case fails;
    * route the notice through the ordinary bubble → the dispatch case fails
      (no `data-role="reply-failure"`, a hover toolbar present).
  """
  use Platform.DataCase, async: false

  import Phoenix.Component
  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.Agents.NativeAgents
  alias Platform.Chat.ReplyFailure
  alias Platform.Repo
  alias Platform.Tenancy.OrgMembership
  alias PlatformWeb.Components.ReplyFailureRow

  defp user!(label, role) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "rf-row-#{label}-#{n}@example.com",
        name: "RF #{label} #{n}",
        oidc_sub: "oidc-rf-row-#{label}-#{n}"
      })

    if role do
      %OrgMembership{}
      |> OrgMembership.changeset(%{
        user_id: user.id,
        org_id: Platform.TenancyFixtures.acme_org_id(),
        role: role
      })
      |> Repo.insert!()
    end

    user
  end

  defp notice(agent, cause) do
    cause_atom = String.to_existing_atom(cause)

    %{
      id: Ecto.UUID.generate(),
      space_id: Ecto.UUID.generate(),
      participant_id: "p-system",
      content:
        ReplyFailure.headline(agent.name) <>
          "\n" <> ReplyFailure.cause_line(cause_atom, agent.name),
      content_type: "system",
      canvas_id: nil,
      inserted_at: ~U[2026-10-09 10:00:00.000000Z],
      day_label: nil,
      reactions: [],
      versions_count: 1,
      corrects_message_id: nil,
      metadata: %{
        "kind" => "reply_failure",
        "agent_id" => agent.id,
        "message_id" => Ecto.UUID.generate(),
        "cause" => cause
      }
    }
  end

  defp row_html(msg, viewer) do
    render_component(&ReplyFailureRow.row/1, msg: msg, viewer_user_id: viewer && viewer.id)
  end

  setup do
    owner = user!("owner", "member")
    {:ok, agent, _runtime} = NativeAgents.create(owner.id, %{name: "Ada", harness: "claude_code"})
    %{owner: owner, agent: agent}
  end

  test "a manager sees the action matching each cause", %{owner: owner, agent: agent} do
    for {cause, label, line2} <- [
          {"needs_login", "Log in", "Ada's Claude login has expired."},
          {"stopped", "Start Ada", "Ada is stopped."},
          {"crashed", "Restart Ada", "Ada stopped unexpectedly while replying."},
          # Stage 7 round 2: a NATIVE agent's unknown cause (the no-reply
          # watchdog's) offers Restart, which the install can do. The canvas's
          # "Open Ada" stays for agents Suite cannot restart.
          {"unknown", "Restart Ada", "Something went wrong before Ada could reply."}
        ] do
      doc = notice(agent, cause) |> row_html(owner) |> LazyHTML.from_fragment()

      assert LazyHTML.text(doc) =~ "Ada couldn't reply to this message."
      assert LazyHTML.text(doc) =~ line2

      [action] = doc |> LazyHTML.query(~s([data-role="reply-failure-action"])) |> Enum.to_list()
      assert String.trim(LazyHTML.text(action)) == label
      assert LazyHTML.attribute(action, "href") == ["/control/#{agent.slug}"]
      assert doc |> LazyHTML.query(~s([data-role="reply-failure-handoff"])) |> Enum.empty?()
    end
  end

  # legacypie, 2026-11-11: Burrow's Claude login expired and "Log in" sent the
  # owner to Agent Resources, which only takes an API key, so no Anthropic
  # page ever opened. Burrow's needs_login goes to /setup/connect-ai, the
  # screen that signs it in with a Claude plan (task 01a1b365). Mutant: route
  # every needs_login there → the Ada case above (an agent that is not
  # Burrow) fails.
  test "Burrow's expired Claude login goes to Connect your AI", %{owner: owner} do
    {:ok, burrow} = Platform.Agents.Burrow.ensure(owner.id, "claude_code")
    assert Platform.Agents.Burrow.burrow?(burrow)

    doc = notice(burrow, "needs_login") |> row_html(owner) |> LazyHTML.from_fragment()
    [action] = doc |> LazyHTML.query(~s([data-role="reply-failure-action"])) |> Enum.to_list()
    assert String.trim(LazyHTML.text(action)) == "Log in"
    assert LazyHTML.attribute(action, "href") == ["/setup/connect-ai"]

    # Any other cause still goes to the agent on Agent Resources.
    doc = notice(burrow, "crashed") |> row_html(owner) |> LazyHTML.from_fragment()
    [action] = doc |> LazyHTML.query(~s([data-role="reply-failure-action"])) |> Enum.to_list()
    assert LazyHTML.attribute(action, "href") == ["/control/#{burrow.slug}"]
  end

  # Task 01a29f4c. A notice whose stored text is not the two lines falls back
  # to the copy, which has to name the right sign-in too.
  test "T10 a Codex agent's row names ChatGPT and leads to its sign-in page", %{owner: owner} do
    {:ok, cody, _rt} = NativeAgents.create(owner.id, %{name: "Cody", harness: "codex"})
    msg = %{notice(cody, "needs_login") | content: "one line"}

    doc = msg |> row_html(owner) |> LazyHTML.from_fragment()
    assert LazyHTML.text(doc) =~ "Cody isn't signed in to ChatGPT."
    refute LazyHTML.text(doc) =~ "Claude"
    [action] = doc |> LazyHTML.query(~s([data-role="reply-failure-action"])) |> Enum.to_list()
    assert String.trim(LazyHTML.text(action)) == "Log in"
    assert LazyHTML.attribute(action, "href") == ["/control/#{cody.slug}/chatgpt-login"]

    # Whoever can't manage it reads the line, without the way in.
    doc = msg |> row_html(user!("other", "member")) |> LazyHTML.from_fragment()
    assert LazyHTML.text(doc) =~ "Cody isn't signed in to ChatGPT."
    assert doc |> LazyHTML.query(~s([data-role="reply-failure-action"])) |> Enum.empty?()
  end

  # The reported bug: people pressed Restart on an agent that was only busy,
  # and the restart killed its work in progress. Restart is offered only
  # while the runtime is down; a connected runtime gets "Open <Name>".
  # Mutant: drop the heartbeat check → the alive half fails; offer Open
  # always → the test above (runtime down) fails.
  test "Restart only while the runtime is down; a connected agent gets Open", %{
    owner: owner,
    agent: agent
  } do
    presence =
      Process.whereis(Platform.Federation.RuntimePresence) ||
        start_supervised!(Platform.Federation.RuntimePresence)

    Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), presence)
    runtime = Platform.Federation.get_runtime_for_agent(agent)
    Platform.Federation.RuntimePresence.track(runtime.runtime_id)
    on_exit(fn -> Platform.Federation.RuntimePresence.untrack(runtime.runtime_id) end)

    for cause <- ["crashed", "unknown"] do
      doc = notice(agent, cause) |> row_html(owner) |> LazyHTML.from_fragment()
      [action] = doc |> LazyHTML.query(~s([data-role="reply-failure-action"])) |> Enum.to_list()
      assert String.trim(LazyHTML.text(action)) == "Open Ada"
    end

    # Causes whose action is not a restart are unchanged.
    doc = notice(agent, "stopped") |> row_html(owner) |> LazyHTML.from_fragment()
    [action] = doc |> LazyHTML.query(~s([data-role="reply-failure-action"])) |> Enum.to_list()
    assert String.trim(LazyHTML.text(action)) == "Start Ada"

    Platform.Federation.RuntimePresence.untrack(runtime.runtime_id)
    doc = notice(agent, "unknown") |> row_html(owner) |> LazyHTML.from_fragment()
    [action] = doc |> LazyHTML.query(~s([data-role="reply-failure-action"])) |> Enum.to_list()
    assert String.trim(LazyHTML.text(action)) == "Restart Ada"
  end

  test "an admin who does not own the agent is a manager too", %{agent: agent} do
    admin = user!("admin", "admin")
    html = row_html(notice(agent, "stopped"), admin)
    assert html =~ ~s(data-role="reply-failure-action")
  end

  test "a non-manager reads the hand-off line, with no action", %{agent: agent} do
    other = user!("other", "member")

    for viewer <- [other, nil] do
      doc = notice(agent, "stopped") |> row_html(viewer) |> LazyHTML.from_fragment()

      assert LazyHTML.text(doc) =~ "Ada couldn't reply to this message."

      assert LazyHTML.text(doc) =~
               "Someone who manages Ada can fix this in Agents."

      assert doc |> LazyHTML.query(~s([data-role="reply-failure-action"])) |> Enum.empty?()
    end
  end

  # Task 01a1b20f: an agent with accepts_chat false. The fallback copy
  # ("couldn't reply" / "Something went wrong") would misreport a choice as a
  # failure, and an action would offer a fix for nothing broken.
  test "a declined-chat notice is one line with no action and no hand-off", %{
    owner: owner,
    agent: agent
  } do
    msg =
      agent
      |> notice("unknown")
      |> Map.put(:content, ReplyFailure.chat_declined_line(agent.name))
      |> put_in([:metadata, "cause"], "chat_declined")

    for viewer <- [owner, user!("bystander", "member"), nil] do
      doc = msg |> row_html(viewer) |> LazyHTML.from_fragment()
      text = LazyHTML.text(doc)

      assert text =~ "Ada doesn't take chat messages."
      refute text =~ "couldn't reply"
      refute text =~ "Something went wrong"
      assert doc |> LazyHTML.query(~s([data-role="reply-failure-action"])) |> Enum.empty?()
      assert doc |> LazyHTML.query(~s([data-role="reply-failure-handoff"])) |> Enum.empty?()
    end
  end

  test "the row is the canvas's system row: dimmed avatar, error icon, error tint", %{
    owner: owner,
    agent: agent
  } do
    doc = notice(agent, "crashed") |> row_html(owner) |> LazyHTML.from_fragment()

    [row] = doc |> LazyHTML.query(~s([data-role="reply-failure"])) |> Enum.to_list()
    class = row |> LazyHTML.attribute("class") |> hd()
    assert class =~ "rounded-box"
    assert class =~ "bg-error/10"
    refute doc |> LazyHTML.query(".opacity-50") |> Enum.empty?()
    refute doc |> LazyHTML.query(".hero-exclamation-circle.text-error") |> Enum.empty?()
  end

  test "ChatMessage renders a notice as the system row, not a bubble", %{
    owner: owner,
    agent: agent
  } do
    assigns = %{msg: notice(agent, "stopped"), viewer: owner.id}

    html =
      rendered_to_string(~H"""
      <PlatformWeb.Components.ChatMessage.chat_message
        dom_id="row-1"
        msg={@msg}
        current_participant={nil}
        agent_participant_ids={MapSet.new()}
        participants_map={%{}}
        quick_emojis={[]}
        pinned_message_ids={MapSet.new()}
        canvases_by_id={%{}}
        attachments_map={%{}}
        thread_previews={%{}}
        expanded_threads={MapSet.new()}
        inline_thread_messages={%{}}
        viewer_user_id={@viewer}
      />
      """)

    assert html =~ ~s(id="row-1")
    assert html =~ ~s(data-role="reply-failure")
    assert html =~ "Start Ada"
    refute html =~ "message-row-inner"
  end

  describe "metered usage refusals (task 01a22e24 stage 4)" do
    defp usage_notice(agent, cause, ctx) do
      msg = notice(agent, cause)
      %{msg | metadata: Map.put(msg.metadata, "usage", ctx)}
    end

    defp text(html), do: html |> LazyHTML.from_fragment() |> LazyHTML.text()

    test "an admin reads the amount and the one action; a member asks an admin", %{agent: agent} do
      admin = user!("admin", "admin")
      member = user!("member", "member")

      ctx = %{
        "code" => "monthly_cap_reached",
        "limit_millicredits" => 50_000,
        "at_ceiling" => false
      }

      admin_html = agent |> usage_notice("monthly_cap_reached", ctx) |> row_html(admin)
      assert text(admin_html) =~ "Ada can't reply: this install reached its $50 monthly limit."
      assert admin_html =~ ~s(data-usage-role="admin")
      doc = LazyHTML.from_fragment(admin_html)
      [action] = doc |> LazyHTML.query(~s([data-role="usage-refusal-action"])) |> Enum.to_list()
      assert String.trim(LazyHTML.text(action)) == "Raise limit"
      assert LazyHTML.attribute(action, "href") == ["/admin#agent-usage"]
      # Never Restart: a restart cannot fix a limit.
      refute text(admin_html) =~ "Restart"

      member_html = agent |> usage_notice("monthly_cap_reached", ctx) |> row_html(member)
      assert text(member_html) =~ "Ada can't reply. Ask an admin about the monthly limit."
      refute text(member_html) =~ "$"
      refute member_html =~ "usage-refusal-action"
    end

    test "at the ceiling the admin gets the ceiling clause, not Raise limit", %{agent: agent} do
      admin = user!("admin", "admin")

      ctx = %{
        "code" => "monthly_cap_reached",
        "limit_millicredits" => 50_000,
        "at_ceiling" => true
      }

      html = agent |> usage_notice("monthly_cap_reached", ctx) |> row_html(admin)

      assert text(html) =~ "Ask the install's owner to raise the ceiling."
      refute html =~ "usage-refusal-action"
    end

    test "every usage cause renders a system line with the error mark, for both roles", %{
      agent: agent
    } do
      admin = user!("admin", "admin")
      member = user!("member", "member")

      for cause <- Enum.map(ReplyFailure.usage_causes(), &Atom.to_string/1),
          viewer <- [admin, member] do
        html = agent |> usage_notice(cause, %{"code" => cause}) |> row_html(viewer)
        assert html =~ ~s(data-role="reply-failure"), cause
        assert html =~ "hero-x-circle", cause
        refute text(html) =~ "couldn't reply to this message", cause
        if viewer == member, do: refute(text(html) =~ "$", cause)
      end

      # The model service is down: no action at all (a retry cannot succeed).
      html = agent |> usage_notice("gateway_provider_unavailable", %{}) |> row_html(admin)
      refute html =~ "usage-refusal-action"
      refute text(html) =~ "Retry"
    end
  end
end
