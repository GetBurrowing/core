defmodule Platform.Chat.AiDisclosureTest do
  @moduledoc """
  The AI disclosure's consent record and its "can this reach an agent" rule
  (task 01a1934d stage 5, App Store guideline 5.1.2(i)).
  """
  use Platform.DataCase, async: true

  alias Platform.Accounts
  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.AiDisclosure
  alias Platform.Repo

  defp user!(label) do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Accounts.find_or_create_from_oidc(%{
        sub: "ai-disc-#{label}-#{n}",
        email: "ai-disc-#{label}-#{n}@example.com",
        name: "#{label} #{n}"
      })

    user
  end

  defp space! do
    n = System.unique_integer([:positive])
    {:ok, space} = Chat.create_space(%{name: "AI #{n}", slug: "ai-disc-#{n}", kind: "channel"})
    space
  end

  defp agent!(name) do
    n = System.unique_integer([:positive])
    Repo.insert!(%Agent{slug: "ai-disc-agent-#{n}", name: name, status: "active"})
  end

  defp join_agent!(space, agent) do
    {:ok, _} =
      Chat.add_participant(space.id, %{
        participant_type: "agent",
        participant_id: agent.id,
        display_name: agent.name,
        joined_at: DateTime.utc_now()
      })
  end

  describe "consent" do
    test "a new person has not acknowledged; acknowledge/1 records it once" do
      user = user!("new")
      refute AiDisclosure.acknowledged?(user)
      refute AiDisclosure.acknowledged?(user.id)

      assert {:ok, first} = AiDisclosure.acknowledge(user.id)
      assert AiDisclosure.acknowledged?(first)
      assert AiDisclosure.acknowledged?(user.id)
      stamp = first.preferences[AiDisclosure.preference_key()]
      assert {:ok, _, _} = DateTime.from_iso8601(stamp)

      # A second Continue keeps the first instant.
      assert {:ok, again} = AiDisclosure.acknowledge(user.id)
      assert again.preferences[AiDisclosure.preference_key()] == stamp
    end

    # Task 01a2a93b: the wording changed, so consent to the old one is void.
    test "consent to the earlier wording does not count; the new one is kept beside it" do
      user = Platform.ExternalUserFixtures.old_consent_user!()
      space = space!()
      join_agent!(space, agent!("Asks again"))

      refute AiDisclosure.acknowledged?(user)
      refute AiDisclosure.acknowledged?(user.id)
      assert AiDisclosure.check(user, space, "hi") == {:error, :ai_disclosure_required}

      {:ok, user} = AiDisclosure.acknowledge(user.id)
      assert AiDisclosure.acknowledged?(user)
      assert AiDisclosure.check(user, space, "hi") == :ok
      assert user.preferences["ai_disclosure_acknowledged_at"] == "2026-01-01T00:00:00Z"
    end

    test "acknowledging keeps the person's other preferences" do
      user = user!("prefs")
      {:ok, _} = Accounts.update_user_preference(user.id, "chat_section_order", ["a", "b"])
      {:ok, user} = AiDisclosure.acknowledge(user.id)
      assert user.preferences["chat_section_order"] == ["a", "b"]
    end

    test "an unknown or malformed id is not found and not acknowledged" do
      assert {:error, :not_found} = AiDisclosure.acknowledge(Ecto.UUID.generate())
      assert {:error, :not_found} = AiDisclosure.acknowledge("not-a-uuid")
      assert {:error, :not_found} = AiDisclosure.acknowledge(nil)
      refute AiDisclosure.acknowledged?("not-a-uuid")
      refute AiDisclosure.acknowledged?(Ecto.UUID.generate())
      refute AiDisclosure.acknowledged?(nil)
    end
  end

  describe "reaches_agent?/2" do
    test "a people-only channel with no agent mention does not" do
      space = space!()
      _bystander = agent!("Bystander #{System.unique_integer([:positive])}")
      refute AiDisclosure.reaches_agent?(space, "hello team")
      refute AiDisclosure.reaches_agent?(space, "@[Someone Else] hi")
    end

    test "a space an agent participates in does" do
      space = space!()
      join_agent!(space, agent!("Helper"))
      assert AiDisclosure.reaches_agent?(space, "hello")
    end

    test "a space with a primary agent does" do
      agent = agent!("Primary")
      space = %{space!() | primary_agent_id: agent.id}
      assert AiDisclosure.reaches_agent?(space, "hello")
    end

    test "mentioning a summonable agent by name does, case-insensitively" do
      space = space!()
      name = "Summoned #{System.unique_integer([:positive])}"
      agent!(name)
      assert AiDisclosure.reaches_agent?(space, "@[#{name}] can you look?")
      assert AiDisclosure.reaches_agent?(space, "@[#{String.upcase(name)}] can you look?")
    end

    # Task 01a1934d stage 7: the summon path names an agent by its slug OR
    # its name (`Platform.Chat.MentionIdentity`), so a slug token brought the
    # agent into a people-only space without the notice.
    test "mentioning a summonable agent by slug does, as the summon path matches it" do
      space = space!()
      agent = agent!("Slugged #{System.unique_integer([:positive])}")
      assert AiDisclosure.reaches_agent?(space, "@[#{agent.slug}] can you look?")
      assert AiDisclosure.reaches_agent?(space, "@[#{String.upcase(agent.slug)}] can you look?")
      assert :ok != AiDisclosure.check(user!("slug"), space, "@[#{agent.slug}] hi")
      refute AiDisclosure.reaches_agent?(space, "@[#{agent.slug}-2] hi")
    end

    test "mentioning an archived agent does not" do
      space = space!()
      name = "Gone #{System.unique_integer([:positive])}"
      agent = agent!(name)
      agent |> Ecto.Changeset.change(status: "archived") |> Repo.update!()
      refute AiDisclosure.reaches_agent?(space, "@[#{name}] hi")
    end

    # Task 01a23366 stage 3: the summonable set is org-scoped, so which
    # @slug mentions raise the disclosure follows the org rule too.
    test "mentioning another org's agent does not; the same mention in its own org does" do
      n = System.unique_integer([:positive])
      org_a = Platform.TenancyFixtures.tenant_org_id("ai-disc-org-a-#{n}")
      org_b = Platform.TenancyFixtures.tenant_org_id("ai-disc-org-b-#{n}")

      {:ok, agent_a} =
        "Org Agent #{n}" |> agent!() |> Ecto.Changeset.change(org_id: org_a) |> Repo.update()

      {:ok, a_channel} =
        Chat.create_space(%{
          name: "AI A #{n}",
          slug: "ai-disc-a-#{n}",
          kind: "channel",
          org_id: org_a
        })

      {:ok, b_channel} =
        Chat.create_space(%{
          name: "AI B #{n}",
          slug: "ai-disc-b-#{n}",
          kind: "channel",
          org_id: org_b
        })

      content = "@[#{agent_a.slug}] hi"
      refute AiDisclosure.reaches_agent?(b_channel, content)
      # Positive control: A's channel, also with no agents in it.
      assert AiDisclosure.reaches_agent?(a_channel, content)
    end

    test "no space does not" do
      refute AiDisclosure.reaches_agent?(nil, "hi")
    end
  end

  # The one gate every surface calls (task 01a1934d, Moore's finding: the
  # Voice tab and the app API were ungated).
  describe "check/3" do
    test "a human posting to an agent without consent is refused; with consent allowed" do
      user = user!("gate")
      space = space!()
      join_agent!(space, agent!("Gate Agent"))

      assert AiDisclosure.check(user, space, "hi") == {:error, :ai_disclosure_required}
      assert AiDisclosure.check(user.id, space.id, "hi") == {:error, :ai_disclosure_required}

      {:ok, _} = AiDisclosure.acknowledge(user.id)

      # The stale struct still passes: consent given since it was loaded.
      assert AiDisclosure.check(user, space, "hi") == :ok
      assert AiDisclosure.check(user.id, space.id, "hi") == :ok
    end

    test "a human in a space with no agent is allowed without consent" do
      user = user!("people")
      space = space!()
      assert AiDisclosure.check(user, space, "hi") == :ok
      assert AiDisclosure.check(user.id, space.id, "hi") == :ok
    end

    test "an @-mention of a summonable agent in a people-only space is refused" do
      user = user!("mention")
      name = "Summon #{System.unique_integer([:positive])}"
      _agent = agent!(name)

      assert AiDisclosure.check(user, space!(), "@[#{name}] hi") ==
               {:error, :ai_disclosure_required}
    end

    test "words spoken straight to an agent need consent" do
      user = user!("voice")
      agent = agent!("Voice Agent")
      assert AiDisclosure.check(user, agent, nil) == {:error, :ai_disclosure_required}
      {:ok, _} = AiDisclosure.acknowledge(user.id)
      assert AiDisclosure.check(user.id, agent, nil) == :ok
    end

    test "no person, no gate" do
      assert AiDisclosure.check(nil, agent!("Nobody"), "hi") == :ok
    end
  end
end
