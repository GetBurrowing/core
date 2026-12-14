defmodule Platform.AgentHost.SignInNoticesTest do
  @moduledoc """
  The admins' sign-in renewal notice (task 01a27560 stage 3), driven through
  a real `PlatformWeb.AgentHostSocket` connection: the host's `agent.state`
  and `host.inventory` reports reach `Platform.AgentHost.Reconciler`, which
  calls `Platform.AgentHost.SignInNotices`.

  Pinned: one Inbox row per install admin per episode, however many messages
  and reports; nothing for a member; the renewal ends the episode; first-run
  login steps never notify; the row links to the agent's sign-in screen.
  """
  use PlatformWeb.ChannelCase, async: false

  import Ecto.Query

  alias Platform.Accounts
  alias Platform.Accounts.User
  alias Platform.AgentHost.SignInNotices
  alias Platform.Agents.{Burrow, NativeAgents}
  alias Platform.Chat
  alias Platform.Chat.ReplyFailure
  alias Platform.Inbox.Item
  alias Platform.Repo
  alias Platform.Tenancy
  alias Platform.Tenancy.OrgMembership

  @token "agent-host-token-01a27560-s3-sign-in"

  setup do
    previous = Application.get_env(:platform, :agent_host_token)
    Application.put_env(:platform, :agent_host_token, @token)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:platform, :agent_host_token, previous),
        else: Application.delete_env(:platform, :agent_host_token)
    end)

    admin1 = admin!("admin1")
    admin2 = admin!("admin2")
    member = member!("member")

    # Precondition: exactly the two admins are install admins here.
    assert Enum.sort(Enum.map(Accounts.install_admins(), & &1.id)) ==
             Enum.sort([admin1.id, admin2.id])

    n = System.unique_integer([:positive])

    owner =
      Repo.insert!(%User{
        email: "sign-in-owner-#{n}@example.com",
        name: "Owner #{n}",
        oidc_sub: "oidc-sign-in-owner-#{n}"
      })

    {:ok, agent, _runtime} =
      NativeAgents.create(owner.id, %{name: "Bea#{n}", harness: "claude_code"})

    channel = join_host!()

    %{
      admin1: admin1,
      admin2: admin2,
      member: member,
      owner: owner,
      agent: agent,
      channel: channel
    }
  end

  # ── fixtures ────────────────────────────────────────────────────────────

  defp user!(label) do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Accounts.find_or_create_from_oidc(%{
        sub: "sign-in-notices-#{label}-#{n}",
        email: "sign-in-notices-#{label}-#{n}@example.com",
        name: "#{String.capitalize(label)} #{n}"
      })

    user
  end

  defp admin!(label) do
    user = user!(label)
    {:ok, _} = Tenancy.promote_to_admin(user)
    user
  end

  defp member!(label) do
    user = user!(label)
    root = Tenancy.get_root_org()

    case Repo.get_by(OrgMembership, user_id: user.id, org_id: root.id) do
      nil ->
        %OrgMembership{}
        |> OrgMembership.changeset(%{user_id: user.id, org_id: root.id, role: "member"})
        |> Repo.insert!()

      %OrgMembership{} = membership ->
        membership
    end

    user
  end

  defp join_host! do
    {:ok, socket} =
      connect(PlatformWeb.AgentHostSocket, %{},
        connect_info: %{x_headers: [{"x-agent-host-token", @token}]}
      )

    {:ok, _reply, channel} = subscribe_and_join(socket, "agent_host:control", %{})
    channel
  end

  defp inventory!(channel, agents) do
    ref = push(channel, "host.inventory", %{"profile" => "contained", "agents" => agents})
    assert_reply ref, :ok
  end

  defp report!(channel, agent, state, detail \\ nil) do
    payload =
      %{"agent_id" => agent.id, "state" => state}
      |> then(&if(detail, do: Map.put(&1, "detail", detail), else: &1))

    ref = push(channel, "agent.state", payload)
    assert_reply ref, :ok
  end

  defp rows(agent) do
    Repo.all(
      from(i in Item,
        where: i.source_type == "agent_sign_in" and i.source_id == ^agent.id,
        order_by: i.inserted_at
      )
    )
  end

  defp live_rows(agent), do: Enum.filter(rows(agent), &is_nil(&1.dismissed_at))

  defp delivered!(%{owner: owner, agent: agent}, text) do
    n = System.unique_integer([:positive])
    {:ok, space} = Chat.create_space(%{name: "Sign-in", slug: "sign-in-#{n}", kind: "channel"})

    {:ok, user_p} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: owner.id,
        display_name: "Owner",
        joined_at: DateTime.utc_now()
      })

    {:ok, message} =
      Chat.post_message(%{
        space_id: space.id,
        participant_id: user_p.id,
        content_type: "text",
        content: text
      })

    :ok = ReplyFailure.remember_delivery(%{agent: agent, message: message, reason: :mention})
    message
  end

  # ── tests ───────────────────────────────────────────────────────────────

  # Mutant: delete the `active_source_row?` check in `deliver/1` → the
  # inventory report sends each admin a second row and this fails.
  test "two messages and repeated needs_login reports in one episode produce exactly one Inbox row per admin",
       ctx do
    %{channel: channel, agent: agent, admin1: admin1, admin2: admin2, member: member} = ctx

    inventory!(channel, [%{"agent_id" => agent.id, "state" => "running"}])
    _ = delivered!(ctx, "first question")
    _ = delivered!(ctx, "second question")

    # running -> needs_login -> needs_login, then a host reconnect's inventory.
    report!(channel, agent, "needs_login", "auth_error")
    report!(channel, agent, "needs_login", "auth_error")

    inventory!(channel, [
      %{"agent_id" => agent.id, "state" => "needs_login", "detail" => "auth_error"}
    ])

    found = rows(agent)
    assert length(found) == 2
    assert Enum.sort(Enum.map(found, & &1.user_id)) == Enum.sort([admin1.id, admin2.id])
    refute Enum.any?(found, &(&1.user_id == member.id))

    [row | _] = found
    assert row.kind == "agent_sign_in_expired"
    assert row.title == "#{agent.name}'s AI sign-in needs renewing"

    assert row.body ==
             "#{agent.name} can't answer messages until its Claude sign-in is renewed. " <>
               "People who message it are told it can't reply."
  end

  # Mutant: drop `resolve/1` (no dismissal on running) → the rows stay live
  # and the next expiry sends no new one; this fails.
  test "a renewed sign-in dismisses the rows and the next expiry notifies again", ctx do
    %{channel: channel, agent: agent} = ctx
    inventory!(channel, [%{"agent_id" => agent.id, "state" => "running"}])

    report!(channel, agent, "needs_login", "auth_error")
    assert length(live_rows(agent)) == 2

    report!(channel, agent, "running")
    assert live_rows(agent) == []
    assert length(rows(agent)) == 2

    # A new episode: each admin gets one NEW row.
    report!(channel, agent, "needs_login", "auth_error")
    assert length(live_rows(agent)) == 2
    assert length(rows(agent)) == 4
  end

  # Mutant: drop the detail == "auth_error" guard → a first-run step notifies
  # admins and this fails.
  test "a first-run login step does not notify admins", ctx do
    %{channel: channel, agent: agent} = ctx
    inventory!(channel, [%{"agent_id" => agent.id, "state" => "running"}])

    for step <- ~w(login login_method login_url not_logged_in device_code) do
      report!(channel, agent, "needs_login", step)
      assert rows(agent) == [], "first-run step #{step} notified admins"
      report!(channel, agent, "running")
    end

    inventory!(channel, [%{"agent_id" => agent.id, "state" => "needs_login", "detail" => "login"}])

    assert rows(agent) == []

    # POSITIVE CONTROL: the same transition with auth_error notifies.
    report!(channel, agent, "running")
    report!(channel, agent, "needs_login", "auth_error")
    assert length(rows(agent)) == 2
  end

  test "the row links to the agent's sign-in screen", ctx do
    %{agent: agent, admin1: admin1} = ctx

    assert SignInNotices.deliver(agent.id) == 2
    assert Enum.all?(rows(agent), &(&1.url == "/control/#{agent.slug}"))

    {:ok, burrow} = Burrow.ensure(admin1.id, "claude_code")
    assert Burrow.burrow?(burrow)
    assert SignInNotices.deliver(burrow.id) == 2
    assert Enum.all?(rows(burrow), &(&1.url == "/setup/connect-ai"))
  end
end
