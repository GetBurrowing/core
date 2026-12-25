defmodule Platform.Agents.JoinCreditsTest do
  @moduledoc """
  An agent that exists goes onto the install's credits (task 01a29583 stage 5):
  `NativeAgents.join_credits/3` and `Burrow.connect_metered/2`, the other direction
  of `Platform.Agents.LeaveCreditsTest`.
  """
  use Platform.DataCase, async: false

  import Platform.AgentUsageFixtures, only: [user!: 1]
  import Platform.LeaveCreditsFixtures

  alias Platform.Agents.{AddPolicy, Agent, Burrow, NativeAgents, NativeLogin}
  alias Platform.Hosting.AgentUsage.RelayKey

  setup do
    leave_credits_setup()
  end

  defp agent!(admin, harness, name \\ "Burrow") do
    {:ok, agent, _runtime} = NativeAgents.create(admin.id, %{name: name, harness: harness})
    Repo.reload!(agent)
  end

  defp key!(agent) do
    {:ok, key, _agent} = RelayKey.mint(Repo.reload!(agent))
    key
  end

  defp usage(agent), do: Repo.reload!(agent).metadata["usage"]

  defp facts(agent) do
    {Burrow.harness(agent), Repo.reload!(agent).metadata, relay_key_stored?(agent),
     agent |> NativeAgents.list_files() |> Enum.map(&{&1.file_key, &1.content}) |> Enum.sort()}
  end

  # T8. Mutant: usage before set_harness -> red.
  test "Codex to a Claude model and back: engine, setting and one working key agree", %{
    admin: admin
  } do
    agent = agent!(admin, "codex")
    old = nil

    for {model, harness} <- [
          {"fake-claude", "claude_code"},
          {"fake-gpt", "codex"},
          {"fake-claude", "claude_code"}
        ],
        reduce: old do
      old ->
        assert {:ok, %Agent{} = joined} = NativeAgents.join_credits(agent, admin.id, model)
        assert Burrow.harness(joined) == harness
        assert %{"mode" => "metered", "model" => ^model, "key_id" => _} = usage(agent)
        assert joined.metadata["usage"] == usage(agent)

        env = NativeLogin.start_env(Repo.reload!(agent))
        assert env["CODEX_RELAY_MODEL"] || env["ANTHROPIC_MODEL"]
        assert Map.has_key?(env, "CODEX_RELAY_KEY") == (harness == "codex")
        key = relay_key(env)
        assert {:ok, _} = RelayKey.verify(key)
        if old, do: assert_refused_everywhere(old)
        key
    end
  end

  # An owner's Codex login is on the agent host, which replaces it at a start with
  # a relay key and asks for a sign-in at a start without one.
  test "Codex joins and leaves again: the relay key at one start, none at the next", %{
    admin: admin
  } do
    agent = agent!(admin, "codex")
    {:ok, joined} = NativeAgents.join_credits(agent, admin.id, "fake-gpt")
    :ok = Platform.AgentHost.restart_agent(joined)
    assert %{"CODEX_RELAY_KEY" => _} = pushed_env("agent.restart", agent)

    {:ok, _agent} = Burrow.ensure(admin.id, "codex")
    assert pushed_env("agent.restart", agent) == %{}
    assert_off_credits(agent)
  end

  test "a key of its own is kept, unused, and works again after credits", %{admin: admin} do
    agent = agent!(admin, "claude_code")
    :ok = NativeLogin.put_api_key(admin.id, agent, own_key())
    {:ok, _} = NativeAgents.join_credits(agent, admin.id, "fake-claude")
    refute NativeLogin.start_env(Repo.reload!(agent))["ANTHROPIC_API_KEY"] == own_key()

    {:ok, :left, left} = NativeAgents.leave_credits(agent)
    assert NativeLogin.start_env(left) == %{"ANTHROPIC_API_KEY" => own_key()}
  end

  # M10. Mutant: the struct it was given in place of the locked row -> red.
  test "what somebody else wrote on the agent meanwhile stays", %{admin: admin} do
    for harness <- ["claude_code", "codex"] do
      agent = agent!(admin, harness, "Wren #{harness}")

      Repo.reload!(agent)
      |> Ecto.Changeset.change(metadata: Map.put(agent.metadata || %{}, "note", "kept"))
      |> Repo.update!()

      {:ok, joined} = NativeAgents.join_credits(agent, admin.id, "fake-claude")
      assert joined.metadata["note"] == "kept"
      assert joined.metadata["usage"]["mode"] == "metered"
    end
  end

  # M10, the row read again after the engine is set. Mutant: the row from before,
  # whose setting looks right already -> red.
  test "an agent whose engine and setting had come apart is put right", %{admin: admin} do
    {:ok, agent} =
      admin |> agent!("codex") |> NativeAgents.join_credits(admin.id, "fake-gpt")

    agent
    |> NativeAgents.get_managed_runtime()
    |> Ecto.Changeset.change(harness: "claude_code")
    |> Repo.update!()

    agent
    |> Ecto.Changeset.change(
      metadata: %{agent.metadata | "usage" => %{"mode" => "metered", "model" => "fake-gpt"}}
    )
    |> Repo.update!()

    assert {:ok, joined} = NativeAgents.join_credits(agent, admin.id, "fake-gpt")
    assert Burrow.harness(joined) == "codex"
    assert %{"model" => "fake-gpt", "key_id" => _} = usage(joined)
  end

  # T9. Mutant: no access check -> red.
  test "someone without the right is refused, and nothing changed", %{admin: admin} do
    agent = agent!(admin, "codex")
    before = facts(agent)
    member = Platform.TenancyFixtures.member_of_all_orgs!(user!("member"))

    assert NativeAgents.join_credits(agent, member.id, "fake-claude") == {:error, :unauthorized}
    assert facts(agent) == before

    # Its own agent, on an install where only admins add agents.
    own = agent!(member, "codex", "Moss")
    {:ok, _} = AddPolicy.update(admin, %{who_can_add: "admins"})
    before = facts(own)

    assert NativeAgents.join_credits(own, member.id, "fake-claude") ==
             {:error, :adding_restricted}

    assert facts(own) == before
  end

  test "a model that isn't on offer, credits off: refused, and nothing changed", %{admin: admin} do
    agent = agent!(admin, "codex")
    before = facts(agent)
    assert NativeAgents.join_credits(agent, admin.id, "gone") == {:error, :unknown_model}

    assert NativeAgents.join_credits(agent, admin.id, "fake-weird") ==
             {:error, :unsupported_harness}

    credits_off!()

    assert NativeAgents.join_credits(agent, admin.id, "fake-claude") ==
             {:error, :metered_unavailable}

    assert facts(agent) == before
  end

  # T11. Mutant: the key minted outside the transaction -> red.
  test "a failure in the middle changes nothing", %{admin: admin} do
    agent = agent!(admin, "codex")
    before = facts(agent)

    # The relay key is what's written last.
    Repo.query!(
      "ALTER TABLE vault_credentials ADD CONSTRAINT no_relay_key CHECK (slug <> '#{RelayKey.slug()}') NOT VALID"
    )

    outcome =
      try do
        NativeAgents.join_credits(agent, admin.id, "fake-claude")
      rescue
        error -> {:error, error.__struct__}
      end

    assert {:error, _} = outcome
    assert facts(agent) == before
  end

  describe "Burrow.connect_metered/2" do
    test "creates Burrow on credits, restarts it and gives it its roles", %{admin: admin} do
      assert {:ok, agent} = Burrow.connect_metered(admin.id, "fake-gpt")
      assert Burrow.burrow?(agent)
      assert usage(agent)["model"] == "fake-gpt"
      assert %{"CODEX_RELAY_KEY" => key} = pushed_env("agent.restart", agent)
      assert {:ok, _} = RelayKey.verify(key)

      for role <- Burrow.default_roles(),
          do: assert(Platform.Roles.agent_id_for_role(role) == agent.id)
    end

    test "takes a Burrow off the starter allowance", %{admin: admin} do
      put_env!(:starter_anthropic_api_key, "sk-ant-api03-" <> String.duplicate("s", 60))
      {:ok, _space} = Burrow.Starter.provision(admin)
      agent = Burrow.get()
      assert Burrow.Starter.active?(agent)

      assert {:ok, _} = Burrow.connect_metered(admin.id, "fake-claude")
      agent = Repo.reload!(agent)
      assert Burrow.Starter.state(agent) == "retired"
      assert usage(agent)["model"] == "fake-claude"
    end

    # Mutant: a transaction around the question for the offer -> red.
    test "no database connection waits for Burrow Cloud's offer", %{admin: admin} do
      agent!(admin, "codex")
      body = Platform.AgentUsageFixtures.codex_models_body()
      Platform.Hosting.AgentUsage.reset_cache()
      test = self()

      Req.Test.stub(Platform.Hosting.AgentUsage, fn conn ->
        send(test, {:asked, conn.request_path, Repo.in_transaction?()})
        Req.Test.json(conn, body)
      end)

      assert {:ok, agent} = Burrow.connect_metered(admin.id, "fake-claude")
      assert usage(agent)["model"] == "fake-claude"
      assert_received {:asked, "/api/gateway/v1/models", false}
      refute_received {:asked, _path, true}
    end

    # Mutant: the starter's end outside the transaction -> red.
    test "a last step that fails takes the rest back", %{admin: admin} do
      agent = agent!(admin, "codex")
      before = facts(agent)
      also = fn _joined -> {:error, :no} end
      assert NativeAgents.join_credits(agent, admin.id, "fake-claude", also) == {:error, :no}
      assert facts(agent) == before
    end

    # T10. Two presses, one after the other or crossing: the one agent, the last
    # choice, and one key that works.
    test "two admins connect at once: one agent, one working key", %{admin: admin} do
      other = Platform.TenancyFixtures.root_admin!()

      results =
        [{admin, "fake-claude"}, {other, "fake-gpt"}]
        |> Enum.map(fn {who, model} ->
          Task.async(fn -> Burrow.connect_metered(who.id, model) end)
        end)
        |> Task.await_many(20_000)

      assert [{:ok, %{id: id}}, {:ok, %{id: id}}] = results
      assert Enum.count(NativeAgents.list(), &(&1.agent.name == "Burrow")) == 1

      agent = Burrow.get()
      %{"model" => model} = usage(agent)
      assert Burrow.harness(agent) == if(model == "fake-gpt", do: "codex", else: "claude_code")
      key = key!(agent)
      assert {:ok, _} = RelayKey.verify(key)

      keys = for {_event, env} <- pushed_starts(agent), do: relay_key(env)
      for old <- keys, do: assert(RelayKey.verify(old) == :error)
    end
  end
end
