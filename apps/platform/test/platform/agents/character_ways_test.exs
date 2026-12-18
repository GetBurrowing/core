defmodule Platform.Agents.CharacterWaysTest do
  @moduledoc """
  `Character.create/3`'s `:way` (task 01a285ef stage 1): the builder's agent
  is created with the runtime that answers it, owned by its creator through
  `agent_runtimes.owner_user_id`, or, for `:none`, as today's ownerless row
  that only `agents.manage_all` may create.
  """
  use Platform.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Platform.Access.{Agents, Scope}
  alias Platform.Agents.{Agent, AgentRuntime, Character, NativeAgents}
  alias Platform.ExternalUserFixtures, as: World
  alias Platform.Repo
  alias Platform.Tenancy.Org

  defp member! do
    user = World.create_user!()
    World.plain_member!(user, Repo.get!(Org, Platform.TenancyFixtures.acme_org_id()))
    user
  end

  defp lark do
    Character.new("scout")
    |> Map.merge(%{
      n: "Lark #{System.unique_integer([:positive])}",
      color: "indigo",
      portrait: "fox",
      sl: %{"chatty" => 20, "bold" => 80, "playful" => 10, "collab" => 90},
      traits: ["skeptic", "tidy", "night owl"],
      vc: %{p: 3, ov: %{"emoji" => 1}, q: "pr", free: nil}
    })
  end

  defp counts do
    %{
      agents: Repo.aggregate(Agent, :count),
      runtimes: Repo.aggregate(AgentRuntime, :count),
      ownerless:
        Repo.aggregate(
          from(a in Agent, where: a.runtime_type == "built_in" and is_nil(a.runtime_id)),
          :count
        )
    }
  end

  defp runtimes_of(agent),
    do: Repo.all(from(r in AgentRuntime, where: r.agent_id == ^agent.id))

  # Installs restricted to admins (task 01a285eb's install setting).
  defp admins_only! do
    admin = Platform.TenancyFixtures.root_admin!()
    assert {:ok, _} = Platform.Agents.AddPolicy.update(admin, %{who_can_add: "admins"})
  end

  describe "a member" do
    test ":native creates an agent whose runtime the member owns, and no ownerless row" do
      member = member!()
      before = counts()

      assert {:ok, %{agent: agent, runtime: runtime, files: files, dm: dm}} =
               Character.create(lark(), member, way: :native)

      agent = Repo.reload!(agent)
      assert agent.runtime_type == "external"
      assert agent.runtime_id == runtime.id
      assert NativeAgents.managed?(agent)
      assert [owned] = runtimes_of(agent)
      assert owned.owner_user_id == member.id
      assert owned.managed_by == "install"
      assert Map.keys(files) |> Enum.sort() == ["IDENTITY.md", "SOUL.md", "TOOLS.md"]
      assert dm.kind == "dm"

      after_ = counts()
      assert after_.agents == before.agents + 1
      assert after_.runtimes == before.runtimes + 1
      assert after_.ownerless == before.ownerless
      assert Agents.manage?(Scope.for_user(member), agent)
    end

    test ":federate creates an agent the member owns, with a server-made runtime_id and the token once" do
      member = member!()
      before = counts()

      assert {:ok, %{agent: agent, runtime: runtime, token: token}} =
               Character.create(lark(), member, way: :federate)

      assert [owned] = runtimes_of(agent)
      assert owned.owner_user_id == member.id
      assert owned.managed_by != "install"
      assert runtime.runtime_id =~ ~r/\A#{Character.slugify(agent.name)}-[0-9a-f]{8}\z/
      assert is_binary(token) and token != ""
      refute Repo.reload!(owned).auth_token_hash == token
      assert counts().ownerless == before.ownerless
    end

    test ":none is refused and writes nothing" do
      member = member!()
      before = counts()

      assert {:error, :authorize, :unauthorized} = Character.create(lark(), member, way: :none)
      assert {:error, :authorize, :unauthorized} = Character.create(lark(), member)
      assert counts() == before
    end

    test "under the install setting 'admins', :native and :federate are refused" do
      admins_only!()
      member = member!()
      before = counts()

      assert {:error, :runtime, :adding_restricted} =
               Character.create(lark(), member, way: :native)

      assert {:error, :runtime, :adding_restricted} =
               Character.create(lark(), member, way: :federate)

      assert counts() == before
    end

    test "member B cannot manage member A's agent" do
      a = member!()
      b = member!()
      {:ok, %{agent: agent}} = Character.create(lark(), a, way: :native)

      assert Agents.manage?(Scope.for_user(a), Repo.reload!(agent))
      refute Agents.manage?(Scope.for_user(b), Repo.reload!(agent))
    end

    test "the native agent's instructions carry its SOUL" do
      b = lark()
      {:ok, %{agent: agent, files: files}} = Character.create(b, member!(), way: :native)

      instructions =
        agent
        |> NativeAgents.start_files()
        |> Enum.find(&(&1["key"] == "CLAUDE.md"))
        |> Map.fetch!("content")

      assert files["SOUL.md"].content =~ "Traits: skeptic, tidy, night owl"
      assert instructions =~ "Traits: skeptic, tidy, night owl"
      assert instructions =~ "Solo ↔ Collaborative: 90"
    end

    test "an unknown way is refused" do
      assert {:error, :validate, {:invalid, :way}} =
               Character.create(lark(), member!(), way: :carrier_pigeon)
    end
  end

  describe "an admin" do
    test ":none still makes today's ownerless built_in agent" do
      admin = Platform.TenancyFixtures.root_admin!()

      assert {:ok, %{agent: agent}} = Character.create(lark(), admin, way: :none)
      agent = Repo.reload!(agent)
      assert agent.runtime_type == "built_in"
      assert agent.runtime_id == nil
      assert runtimes_of(agent) == []
    end

    test "under 'admins', an admin's :native is allowed and the admin owns it" do
      admins_only!()
      admin = Platform.TenancyFixtures.root_admin!()

      assert {:ok, %{agent: agent}} = Character.create(lark(), admin, way: :native)
      assert [owned] = runtimes_of(agent)
      assert owned.owner_user_id == admin.id
    end
  end

  test "a failure after the runtime is made rolls the runtime back too" do
    member = member!()
    before = counts()

    assert {:error, :forced_failure, {:forced_after, :dm}} =
             Character.create(lark(), member, way: :native, fail_after: :dm)

    assert counts() == before
  end
end
