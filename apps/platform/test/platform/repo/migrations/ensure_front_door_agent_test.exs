defmodule Platform.Repo.Migrations.EnsureFrontDoorAgentTest do
  @moduledoc """
  Coverage for `20261128210000_ensure_front_door_agent` (task 01a2239d
  stage 3): the plain-SQL insert gives an install without the Voice front
  door exactly one bare row, leaves an install that has one alone, and the
  row it inserts is listed for an ordinary member.
  """

  use Platform.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Meetings.VoiceFrontDoor
  alias Platform.Repo

  @migration_module Platform.Repo.Migrations.EnsureFrontDoorAgent

  @migration_path Path.join([
                    __ENV__.file
                    |> Path.dirname()
                    |> Path.dirname()
                    |> Path.dirname()
                    |> Path.dirname()
                    |> Path.dirname(),
                    "priv/repo/migrations/20261128210000_ensure_front_door_agent.exs"
                  ])

  setup do
    unless Code.ensure_loaded?(@migration_module), do: Code.require_file(@migration_path)
    :ok
  end

  defp rows, do: Repo.all(from(a in Agent, where: a.slug == "meeting-assistant"))

  defp clear! do
    Repo.update_all(from(a in Agent, where: a.slug == "meeting-assistant"),
      set: [slug: "meeting-assistant-gone-#{System.unique_integer([:positive])}"]
    )
  end

  test "on a database without the row it inserts exactly one bare front door" do
    clear!()
    assert rows() == []

    assert :ok = @migration_module.up()

    assert [agent] = rows()
    assert agent.name == "Burrow"
    assert {agent.kind, agent.status, agent.runtime_type} == {"native", "active", "built_in"}
    assert agent.accepts_chat == true
    assert agent.workspace_id == nil
    assert agent.voice_config == %{}
    assert VoiceFrontDoor.front_door?(agent)

    # Rerun: still one.
    assert :ok = @migration_module.up()
    assert length(rows()) == 1
  end

  test "a database that already has the row (an install's hand-seeded one) is left alone" do
    clear!()

    existing =
      Repo.insert!(%Agent{
        id: "01a0db75-037c-7001-96ff-d2a14fdb707f",
        slug: "meeting-assistant",
        name: "Seeded voice",
        status: "active",
        voice_config: %{"provider" => "openai"}
      })

    assert :ok = @migration_module.up()
    assert [after_row] = rows()
    assert after_row.id == existing.id
    assert after_row.name == "Seeded voice"
    assert after_row.voice_config == existing.voice_config
    assert after_row.updated_at == existing.updated_at
  end

  test "the inserted row is a DM candidate for an ordinary member, then ensure_agent backfills its files" do
    clear!()
    assert :ok = @migration_module.up()
    [agent] = rows()

    n = System.unique_integer([:positive])

    member =
      Repo.insert!(%User{
        name: "Member #{n}",
        email: "front-door-member-#{n}@example.com",
        oidc_sub: "oidc-front-door-member-#{n}"
      })

    root = Platform.Tenancy.get_org_by_slug!(Platform.Tenancy.root_org_slug())

    %Platform.Tenancy.OrgMembership{}
    |> Platform.Tenancy.OrgMembership.changeset(%{
      user_id: member.id,
      org_id: root.id,
      role: "member"
    })
    |> Repo.insert!()

    # The front door answers by relaying, so it is a candidate only while
    # another agent can answer (task 01a23353).
    Platform.AgentCapabilityFixtures.ensure_presence!()
    Platform.AgentCapabilityFixtures.external_agent!()

    assert Enum.any?(Chat.dm_agent_candidates(member, ""), &(&1.id == agent.id))
    assert Platform.Meetings.VoiceSession.default_partner(member).id == agent.id

    assert Platform.Agents.MemoryContext.get_workspace_file(agent.id, "SOUL.md") == nil
    assert {:ok, same} = VoiceFrontDoor.ensure_agent()
    assert same.id == agent.id
    assert Platform.Agents.MemoryContext.get_workspace_file(agent.id, "SOUL.md")
    assert Platform.Agents.MemoryContext.get_workspace_file(agent.id, "IDENTITY.md")
  end
end
