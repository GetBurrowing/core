defmodule Platform.Agents.NativeCharacterTest do
  @moduledoc """
  Task 01a285ef stage 1, the parts below `Character.create/3`:

    * `NativeAgents.create/3` takes a builder character: colour, character
      metadata, the three character files, and the IDENTITY and SOUL text
      inlined into the instructions file the harness reads.
    * `Federation.provision_agent_runtime/3` connects a saved `%Agent{}`,
      detaching whatever ran it before, so the agent has exactly one owner.
    * a runtime_id is generated server-side when the caller sends none.
  """
  use Platform.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Platform.Access
  alias Platform.Access.{Agents, Scope}
  alias Platform.Agents.{Agent, AgentRuntime, Character, MemoryContext, NativeAgents}
  alias Platform.ExternalUserFixtures, as: World
  alias Platform.Federation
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

  defp files(agent) do
    agent.id |> MemoryContext.list_workspace_files() |> Map.new(&{&1.file_key, &1.content})
  end

  defp instructions(agent) do
    key = NativeAgents.instructions_key(NativeAgents.get_managed_runtime(agent).harness)

    agent
    |> NativeAgents.start_files()
    |> Enum.find(&(&1["key"] == key))
    |> Map.fetch!("content")
  end

  # Every non-heading line of SOUL.md (its dials, traits, first line and
  # voice): what must reach the harness. Headings are demoted when inlined.
  defp assert_soul_in(text, b) do
    lines =
      b
      |> Character.soul_md()
      |> String.split("\n", trim: true)
      |> Enum.reject(&String.starts_with?(&1, "#"))

    assert lines != []
    for line <- lines, do: assert(text =~ line, "missing SOUL line: #{line}")
  end

  describe "NativeAgents.create/3 with a character" do
    test "the row carries the character and the three files are written" do
      owner = member!()
      b = lark()

      assert {:ok, agent, runtime} =
               NativeAgents.create(owner.id, %{harness: "claude_code", character: b})

      agent = Repo.reload!(agent)
      assert agent.name == b.n
      assert agent.color == "indigo"
      assert agent.metadata["character"]["archetype"] == "scout"
      assert Enum.sort(agent.tools_config["toolkit"]) == Enum.sort(b.toolkit)
      assert runtime.owner_user_id == owner.id
      assert runtime.runtime_id =~ ~r/-native-[0-9a-f]{8}\z/

      stored = files(agent)
      assert stored["SOUL.md"] == Character.soul_md(b)
      assert stored["IDENTITY.md"] == Character.identity_md(b)
      assert stored["TOOLS.md"] == Character.tools_md(b)
      assert Map.has_key?(stored, ".claude/settings.json")
    end

    test "start_files instructions inline the SOUL and IDENTITY text (Claude Code)" do
      b = lark()
      {:ok, agent, _} = NativeAgents.create(member!().id, %{harness: "claude_code", character: b})

      text = instructions(agent)
      assert_soul_in(text, b)
      assert text =~ "- Handle: @#{b.n}"
      assert text =~ "## Who you are"
      # Inlined, not imported: nothing for the harness to resolve.
      refute text =~ "@SOUL.md"
      # One top-level heading: the inlined files' titles are demoted.
      assert length(Regex.scan(~r/^# /m, text)) == 1
    end

    test "Codex's AGENTS.md carries the SOUL text too" do
      b = lark()
      {:ok, agent, _} = NativeAgents.create(member!().id, %{harness: "codex", character: b})

      assert NativeAgents.instructions_key("codex") == "AGENTS.md"
      assert_soul_in(instructions(agent), b)
    end

    test "switching harness keeps the inlined SOUL" do
      b = lark()
      {:ok, agent, _} = NativeAgents.create(member!().id, %{harness: "claude_code", character: b})

      assert {:ok, _} = NativeAgents.set_harness(Repo.reload!(agent), "codex")
      assert_soul_in(files(agent)["AGENTS.md"], b)
    end

    test "an invalid character is refused and writes nothing" do
      before = Repo.aggregate(Agent, :count)

      assert {:error, {:invalid_character, {:invalid, :color}}} =
               NativeAgents.create(member!().id, %{
                 harness: "claude_code",
                 character: %{lark() | color: "not-a-slot"}
               })

      assert Repo.aggregate(Agent, :count) == before
    end

    test "without a character the instructions file is today's" do
      {:ok, agent, _} =
        NativeAgents.create(member!().id, %{name: "Plain", harness: "claude_code"})

      assert files(agent)["CLAUDE.md"] == NativeAgents.identity_template("Plain", "claude_code")
      refute Map.has_key?(files(agent), "SOUL.md")
    end
  end

  describe "provision_agent_runtime/3 with a saved agent" do
    defp ownerless_agent! do
      n = System.unique_integer([:positive])

      Repo.insert!(%Agent{
        slug: "saved-#{n}",
        name: "Saved #{n}",
        status: "active",
        runtime_type: "built_in"
      })
    end

    test "an admin connects an ownerless agent: it becomes external, owned by the admin" do
      admin = Platform.TenancyFixtures.root_admin!()
      agent = ownerless_agent!()

      assert {:ok, linked, runtime, raw} =
               Federation.provision_agent_runtime(Scope.for_user(admin), agent, %{
                 display_name: agent.name,
                 transport: "websocket"
               })

      assert linked.id == agent.id
      assert linked.runtime_type == "external"
      assert linked.runtime_id == runtime.id
      assert runtime.owner_user_id == admin.id
      assert runtime.agent_id == agent.id
      assert is_binary(raw) and raw != ""
      assert Repo.reload!(runtime).auth_token_hash != nil
      assert Repo.aggregate(from(a in Agent, where: a.id == ^agent.id), :count) == 1
    end

    test "a member may not take an ownerless agent" do
      agent = ownerless_agent!()

      assert {:error, :unauthorized} =
               Federation.provision_agent_runtime(Scope.for_user(member!()), agent, %{})

      assert Repo.all(from(r in AgentRuntime, where: r.agent_id == ^agent.id)) == []
      assert Repo.reload!(agent).runtime_type == "built_in"
    end

    test "member B may not connect member A's agent" do
      a = member!()
      b = member!()
      {:ok, agent, _} = NativeAgents.create(a.id, %{harness: "claude_code", character: lark()})

      assert {:error, :unauthorized} =
               Federation.provision_agent_runtime(Scope.for_user(b), Repo.reload!(agent), %{})

      refute Agents.manage?(Scope.for_user(b), Repo.reload!(agent))
    end

    test "replacing the way detaches the old runtime: exactly one owner remains" do
      owner = member!()

      {:ok, agent, old} =
        NativeAgents.create(owner.id, %{harness: "claude_code", character: lark()})

      assert {:ok, _agent, new, _raw} =
               Federation.provision_agent_runtime(Scope.for_user(owner), Repo.reload!(agent), %{
                 transport: "websocket"
               })

      old = Repo.reload!(old)
      assert old.status == "revoked"
      assert old.agent_id == nil
      assert old.auth_token_hash == nil
      assert old.metadata["revoked_agent_id"] == agent.id

      assert [only] = Repo.all(from(r in AgentRuntime, where: r.agent_id == ^agent.id))
      assert only.id == new.id
      assert Repo.reload!(agent).runtime_id == new.id
      assert Agents.manage?(Scope.for_user(owner), Repo.reload!(agent))
    end
  end

  describe "server-side runtime_id" do
    test "a federate with no runtime_id gets one from the agent's slug, and the raw token once" do
      owner = member!()

      assert {:ok, agent, runtime, raw} =
               Federation.provision_agent_runtime(
                 Scope.for_user(owner),
                 %{slug: "wren-x", name: "Wren X", status: "active"},
                 %{display_name: "Wren X", transport: "websocket"}
               )

      assert runtime.runtime_id =~ ~r/\Awren-x-[0-9a-f]{8}\z/
      assert runtime.owner_user_id == owner.id
      assert agent.runtime_id == runtime.id
      assert is_binary(raw)
      assert Repo.reload!(runtime).auth_token_hash != raw
    end

    test "a runtime_id the caller sends is kept" do
      id = "given-#{System.unique_integer([:positive])}"

      assert {:ok, _agent, runtime, _raw} =
               Federation.provision_agent_runtime(
                 Scope.for_user(member!()),
                 %{slug: "given", name: "Given", status: "active"},
                 %{runtime_id: id}
               )

      assert runtime.runtime_id == id
    end
  end

  describe "tool scope" do
    test "a member's native character agent's scope is no wider than the member's" do
      owner = member!()

      {:ok, _agent, runtime} =
        NativeAgents.create(owner.id, %{harness: "claude_code", character: lark()})

      agent_scope = Scope.for_runtime(Repo.reload!(runtime))
      owner_scope = Scope.for_user(owner)

      held = Map.keys(agent_scope.permissions)

      for permission <- held, Access.holds_anywhere?(agent_scope, permission) do
        assert Access.holds_anywhere?(owner_scope, permission),
               "agent holds #{permission} its owner does not"
      end

      refute Access.holds_anywhere?(agent_scope, "agents.manage_all")
      refute Access.holds_anywhere?(owner_scope, "agents.manage_all")
    end
  end

  describe "Character.update/3 re-inlines the character (task 01a285ef stage 2)" do
    test "a new personality reaches the instructions file, the template above it kept" do
      b = lark()
      {:ok, agent, _} = NativeAgents.create(member!().id, %{harness: "claude_code", character: b})
      agent = Repo.reload!(agent)
      head = instructions(agent) |> String.split("## Who you are") |> hd()

      new_sl = %{"chatty" => 95, "bold" => 5, "playful" => 90, "collab" => 10}
      assert {:ok, %{agent: agent}} = Character.update(agent, %{sl: new_sl, traits: ["tidy"]})

      updated = %{b | sl: new_sl, traits: ["tidy"]}
      stored = files(agent)["CLAUDE.md"]
      assert_soul_in(stored, updated)
      assert String.starts_with?(stored, head)
      # One section, replaced, not appended.
      assert length(Regex.scan(~r/^## Who you are$/m, stored)) == 1
      refute stored =~ "night owl"
    end

    test "an agent this install does not run is left without an instructions file" do
      {:ok, %{agent: agent}} = Character.create(lark(), Platform.TenancyFixtures.root_admin!())
      assert {:ok, %{agent: agent}} = Character.update(agent, %{traits: ["tidy"]})
      refute Map.has_key?(files(agent), "CLAUDE.md")
    end
  end

  describe "Character.connect/3 runs a saved agent on this install (task 01a285ef stage 2)" do
    test "an admin connects a saved agent natively: owned, its SOUL inlined" do
      admin = Platform.TenancyFixtures.root_admin!()
      b = lark()
      {:ok, %{agent: agent}} = Character.create(b, admin)

      assert {:ok, %{agent: agent, runtime: runtime}} = Character.connect(agent, admin, :native)
      assert runtime.owner_user_id == admin.id
      assert runtime.harness == "claude_code"
      assert NativeAgents.managed?(Repo.reload!(agent))
      assert_soul_in(files(agent)["CLAUDE.md"], b)
    end

    test "a member may not take an ownerless saved agent, and nothing is written" do
      {:ok, %{agent: agent}} = Character.create(lark(), Platform.TenancyFixtures.root_admin!())
      before = Repo.aggregate(AgentRuntime, :count)

      assert {:error, :unauthorized} = Character.connect(agent, member!(), :native)
      assert {:error, :unauthorized} = Character.connect(agent, member!(), :federate)
      assert Repo.aggregate(AgentRuntime, :count) == before
    end

    # Moore's ruling at review: a native runtime spends the install's host
    # and credits, so giving an existing agent one is adding, not only
    # connecting. Under "admins" the member owner keeps federate.
    test "under admins, a member's own agent may not move to :native, but may federate" do
      admin = Platform.TenancyFixtures.root_admin!()
      m = member!()
      {:ok, _} = Platform.Agents.AddPolicy.update(admin, %{who_can_add: "everyone"})
      {:ok, %{agent: agent}} = Character.create(lark(), m, way: :federate)
      {:ok, _} = Platform.Agents.AddPolicy.update(admin, %{who_can_add: "admins"})
      agent = Repo.reload!(agent)
      assert Agents.may_connect?(Scope.for_user(m), agent)
      before = Repo.aggregate(from(r in AgentRuntime, where: r.agent_id == ^agent.id), :count)

      assert {:error, :adding_restricted} = Character.connect(agent, m, :native)

      assert {:error, :adding_restricted} =
               Character.connect(agent, m, {:native, :metered, "anthropic/claude-sonnet-4-5"})

      assert {:error, :adding_restricted} =
               NativeAgents.connect(agent, m.id, %{harness: "claude_code"})

      assert Repo.aggregate(from(r in AgentRuntime, where: r.agent_id == ^agent.id), :count) ==
               before

      refute NativeAgents.managed?(Repo.reload!(agent))

      assert {:ok, %{runtime: runtime, token: token}} = Character.connect(agent, m, :federate)
      assert runtime.owner_user_id == m.id
      assert is_binary(token)
    end

    test "way :none is not a way to connect" do
      {:ok, %{agent: agent}} = Character.create(lark(), Platform.TenancyFixtures.root_admin!())

      assert {:error, {:invalid, :way}} =
               Character.connect(agent, Platform.TenancyFixtures.root_admin!(), :none)
    end
  end
end
