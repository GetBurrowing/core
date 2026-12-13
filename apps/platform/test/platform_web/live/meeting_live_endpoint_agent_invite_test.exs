defmodule PlatformWeb.MeetingLiveEndpointAgentInviteTest do
  @moduledoc """
  A meeting invite to an `openai_compatible` agent is refused with the
  existing honest message (task 01a2337d stage 4).

  The agent's bridge joins with `client_info.features` as a LIST without
  `meeting_voice` (burrow-cli `src/pi/bridge.ts` `JOIN_FEATURES`, stage 2),
  so `Meetings.join_capability/1` reads `:incapable`: the People tab lists the
  agent as "Text only, can't join calls" (task 01a23353) with no control, and a forged invite
  event dispatches nothing.

  Its positive control is the same agent with `meeting_voice` declared: it
  gets a button. Without it, "no button" would also pass for an agent the
  list never showed.

  Mutant this names: drop the `:incapable` case from `MeetingLive.invite_rows/2`
  (offer it like an undeclared agent) -> the row has a button.
  """
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.Agents.NativeAgents
  alias Platform.Chat
  alias Platform.Federation
  alias Platform.Meetings.Meeting
  alias Platform.Meetings.Participant, as: MeetingParticipant
  alias Platform.Repo
  alias Platform.Tasks.Project
  alias Platform.Tenancy.OrgMembership

  # What the stage 2 bridge declares when it joins (bridge.ts JOIN_FEATURES).
  @bridge_client_info %{
    "product" => "openai_compatible_channel",
    "version" => "0.24.0",
    "harness" => "openai_compatible",
    "features" => ["system_event_prompt"]
  }

  defp user!(label) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "endpoint-invite-#{label}-#{n}@example.com",
        name: "Endpoint Invite #{label} #{n}",
        oidc_sub: "oidc-endpoint-invite-#{label}-#{n}"
      })

    Repo.insert!(
      OrgMembership.changeset(%OrgMembership{}, %{
        user_id: user.id,
        org_id: Platform.TenancyFixtures.acme_org_id(),
        role: "member"
      })
    )

    user
  end

  defp meeting!(space) do
    n = System.unique_integer([:positive])

    project =
      Repo.insert!(
        Project.changeset(%Project{}, %{
          name: "Endpoint Invite Project #{n}",
          slug: "endpoint-invite-project-#{n}",
          org_id: Platform.TenancyFixtures.acme_org_id()
        })
      )

    meeting_id = Platform.Types.UUIDv7.generate()

    {:ok, meeting} =
      %Meeting{id: meeting_id}
      |> Meeting.changeset(%{
        project_id: project.id,
        chat_space_id: space.id,
        slug: "endpoint-invite-meeting-#{n}",
        name: "Endpoint Invite #{n}",
        livekit_room_name: "meeting-#{meeting_id}"
      })
      |> Repo.insert()

    meeting
  end

  # A native openai_compatible agent whose runtime carries what its bridge
  # declared on join.
  defp endpoint_agent!(owner, space, client_info) do
    {:ok, agent, runtime} =
      NativeAgents.create(owner.id, %{
        name: "Endpoint Agent #{System.unique_integer([:positive])}",
        harness: "openai_compatible"
      })

    {:ok, _} = Federation.update_metadata(runtime, %{"client_info" => client_info})
    {:ok, _} = Chat.ensure_space_agent(space.id, agent.id, role: "member")
    agent
  end

  defp invite_row(html, agent_id) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s([data-role="meeting-agent-invite-row"][data-agent-id="#{agent_id}"]))
  end

  defp squish(text), do: text |> String.replace(~r/\s+/, " ") |> String.trim()

  setup do
    Platform.Repo.query!("UPDATE agents SET status = 'paused' WHERE slug = 'meeting-assistant'")
    original = Application.get_env(:platform, :livekit, [])

    Application.put_env(:platform, :livekit,
      api_key: "test-livekit-key",
      api_secret: "test-livekit-secret-0123456789abcdef",
      url: "wss://livekit.test"
    )

    on_exit(fn -> Application.put_env(:platform, :livekit, original) end)

    {:ok, space} =
      Chat.create_space(%{
        name: "Endpoint Invite Space #{System.unique_integer([:positive])}",
        slug: "endpoint-invite-space-#{System.unique_integer([:positive])}",
        kind: "channel"
      })

    %{space: space, meeting: meeting!(space), owner: user!("owner")}
  end

  test "an openai_compatible agent is listed as unable to join, and a forged invite dispatches nothing",
       %{conn: conn, space: space, meeting: meeting, owner: owner} do
    agent = endpoint_agent!(owner, space, @bridge_client_info)
    # Positive control: the same kind of agent, declaring voice, is offered.
    voiced =
      endpoint_agent!(owner, space, %{
        @bridge_client_info
        | "features" => ["system_event_prompt", "meeting_voice"]
      })

    viewer = user!("viewer")

    {:ok, _} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: viewer.id,
        joined_at: DateTime.utc_now()
      })

    {:ok, view, html} =
      conn |> init_test_session(current_user_id: viewer.id) |> live(~p"/meetings/#{meeting.slug}")

    row = invite_row(html, agent.id)
    assert Enum.count(row) == 1
    assert LazyHTML.attribute(row, "data-invite-state") == ["incapable"]

    assert row
           |> LazyHTML.query(~s([data-role="invite-reason"]))
           |> LazyHTML.text()
           |> squish() == "Text only, can't join calls"

    refute LazyHTML.to_html(row) =~ "<button"

    refute has_element?(
             view,
             ~s([data-role="meeting-agent-invite-button"][data-agent-id="#{agent.id}"])
           )

    assert has_element?(
             view,
             ~s([data-role="meeting-agent-invite-button"][data-agent-id="#{voiced.id}"])
           )

    # A forged click is refused and names the reason (task 01a23353), and
    # nothing is written for the agent.
    html = render_hook(view, "meeting_invite_agent", %{"agent-id" => agent.id})
    assert html =~ "#{agent.name} is text only and can&#39;t join calls."

    assert Repo.all(
             from(p in MeetingParticipant,
               join: r in Platform.Meetings.Room,
               on: r.id == p.room_id,
               where: r.space_id == ^space.id and p.agent_id == ^agent.id
             )
           ) == []
  end
end
