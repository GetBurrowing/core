defmodule Platform.Agents.StartStateTest do
  @moduledoc """
  Task 01a285ef stage 3: a character agent's start state, derived from its
  `agent_runtimes` row and the runtime's presence (direction canvas
  01a285f7 rev 4), and the finish-setting-up selector.

  Mutants these name:

    * drop the runtime-row condition from `legacy_unconnected?/1` -> "a
      built_in character that has a runtime row is not legacy" goes red;
    * drop `manage?` from `retry/2` -> "a member's retry is refused" goes red.
  """
  use Platform.DataCase, async: false

  alias Platform.Access.Scope
  alias Platform.Agents.{Agent, AgentRuntime, Character, StartState}
  alias Platform.ExternalUserFixtures, as: World
  alias Platform.Federation.RuntimePresence
  alias Platform.Repo
  alias Platform.Tenancy.Org
  alias PlatformWeb.ControlCenter.AgentData

  setup do
    admin = Platform.TenancyFixtures.root_admin!()
    member = World.create_user!()
    World.plain_member!(member, Repo.get!(Org, Platform.TenancyFixtures.acme_org_id()))
    %{admin: admin, member: member}
  end

  defp name, do: "Wren #{System.unique_integer([:positive])}"

  # How main's builder saves an agent today: Character.create with no way.
  defp legacy!(admin) do
    {:ok, %{agent: agent}} = Character.create(%{Character.new("scout") | n: name()}, admin)
    agent
  end

  defp federated!(admin) do
    {:ok, %{agent: agent, runtime: runtime}} =
      Character.create(%{Character.new("scout") | n: name()}, admin, way: :federate)

    {agent, runtime}
  end

  # The Custom form's own attrs (AgentData), and an Import-shaped row (a
  # workspace agent: built_in, no character).
  defp custom! do
    n = System.unique_integer([:positive])

    params =
      Map.merge(AgentData.default_create_agent_params(), %{
        "name" => "Custom #{n}",
        "slug" => "custom-#{n}"
      })

    %Agent{}
    |> Agent.changeset(AgentData.create_agent_attrs_from_params(params))
    |> Repo.insert!()
  end

  defp import! do
    n = System.unique_integer([:positive])

    %Agent{}
    |> Agent.changeset(%{
      name: "Imported #{n}",
      slug: "imported-#{n}",
      status: "active",
      metadata: %{"source" => "workspace"}
    })
    |> Repo.insert!()
  end

  defp later(ms), do: DateTime.add(DateTime.utc_now(), ms, :millisecond)

  describe "the finish-setting-up selector" do
    test "a builder agent saved with no way is legacy and unconnected", %{admin: a} do
      agent = legacy!(a)
      assert agent.runtime_type == "built_in"
      assert StartState.legacy_unconnected?(agent)
      assert StartState.of(agent) == :unconnected
    end

    test "Import and Custom agents never match", _ctx do
      for agent <- [custom!(), import!()] do
        assert agent.runtime_type == "built_in"
        refute StartState.legacy_unconnected?(agent)
        assert StartState.of(agent) == nil
      end
    end

    test "a built_in character that has a runtime row is not legacy", %{admin: a} do
      agent = legacy!(a)

      Repo.insert!(%AgentRuntime{
        runtime_id: "voice-#{System.unique_integer([:positive])}",
        owner_user_id: a.id,
        agent_id: agent.id,
        status: "active"
      })

      assert Repo.reload!(agent).runtime_type == "built_in"
      refute StartState.legacy_unconnected?(agent)
    end
  end

  describe "states from the runtime" do
    test "a never-connected runtime is starting inside the limit, then didn't start", %{
      admin: a
    } do
      {agent, _runtime} = federated!(a)

      assert StartState.of(agent) == :starting
      assert StartState.remaining_ms(agent) <= StartState.start_limit_ms()
      assert StartState.of(agent, now: later(StartState.start_limit_ms() + 1_000)) == :startfail
    end

    test "the limit comes from config", %{admin: a} do
      assert StartState.start_limit_ms() ==
               Application.fetch_env!(:platform, StartState)[:start_limit_ms]

      {agent, _runtime} = federated!(a)
      assert StartState.of(agent, now: later(StartState.start_limit_ms() - 5_000)) == :starting
    end

    test "connected is ready; connected before and gone is not ours", %{admin: a} do
      {agent, runtime} = federated!(a)
      RuntimePresence.track(runtime.runtime_id)
      on_exit(fn -> RuntimePresence.untrack(runtime.runtime_id) end)
      assert StartState.of(agent) == :ready

      RuntimePresence.untrack(runtime.runtime_id)

      runtime
      |> AgentRuntime.changeset(%{last_connected_at: DateTime.utc_now()})
      |> Repo.update!()

      assert StartState.of(agent) == nil
    end
  end

  describe "retry/2" do
    setup %{admin: a} do
      {agent, runtime} = federated!(a)

      past =
        DateTime.add(DateTime.utc_now(), -(StartState.start_limit_ms() + 60_000), :millisecond)

      runtime
      |> AgentRuntime.changeset(%{
        metadata:
          Map.put(runtime.metadata || %{}, "start_requested_at", DateTime.to_iso8601(past))
      })
      |> Repo.update!()

      %{failed: agent}
    end

    test "the owner restarts the clock and the change is broadcast", %{admin: a, failed: agent} do
      assert StartState.of(agent) == :startfail
      StartState.subscribe(agent.id)

      assert :ok = StartState.retry(Scope.for_user(a), agent)
      assert StartState.of(agent) == :starting
      assert_receive {:agent_start_changed, id} when id == agent.id
    end

    test "a member's retry is refused and changes nothing", %{member: m, failed: agent} do
      assert {:error, :unauthorized} = StartState.retry(Scope.for_user(m), agent)
      assert StartState.of(agent) == :startfail
    end
  end
end
