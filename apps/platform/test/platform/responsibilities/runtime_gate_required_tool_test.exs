defmodule Platform.Responsibilities.RuntimeGateRequiredToolTest do
  @moduledoc """
  Task 01a28658 stage 2: the scribe and triage roles require their
  completion tool. `RuntimeGate.missing_tool/2` is the one check; the
  person-driven `Roles.assign_role/3` refuses on it (`assign_role/2` does
  not — completion dispatch is the backstop for programmatic callers).
  """
  use Platform.DataCase, async: false

  alias Platform.Access.{RuntimeProfiles, Scope}
  alias Platform.Agents.Agent
  alias Platform.{Federation, Repo, Roles}
  alias Platform.Responsibilities.RuntimeGate
  alias Platform.Roles.RoleAssignment

  defp agent!(meetings?) do
    n = System.unique_integer([:positive])

    agent =
      Repo.insert!(%Agent{slug: "gate-tool-#{n}", name: "Gate Agent #{n}", status: "active"})

    admin = Platform.TenancyFixtures.root_admin!()
    {:ok, runtime} = Federation.register_runtime(admin.id, %{runtime_id: "gate-tool-#{n}"})
    {:ok, _} = Federation.link_agent(runtime, agent)

    unless meetings? do
      {:ok, _} =
        RuntimeProfiles.set_tool_profile(
          runtime,
          RuntimeProfiles.tool_profile(runtime) -- ["meetings"]
        )
    end

    Repo.get!(Agent, agent.id)
  end

  defp admin_scope, do: Scope.for_user(Platform.TenancyFixtures.root_admin!())

  setup do
    :ok = Roles.unassign_role("meeting_scribe")
    :ok = Roles.unassign_role("triage_officer")
    :ok
  end

  describe "missing_tool/2" do
    test "names the completion tool when the runtime profile lacks meetings" do
      agent = agent!(false)
      assert RuntimeGate.missing_tool("meeting_scribe", agent) == "meeting_scribe_complete"
      assert RuntimeGate.missing_tool("triage_officer", agent.id) == "meeting_triage_file"
      assert RuntimeGate.missing_tool("designer", agent) == nil
    end

    test "is nil for the default profile, which includes meetings" do
      agent = agent!(true)
      assert RuntimeGate.missing_tool("meeting_scribe", agent) == nil
      assert RuntimeGate.missing_tool("triage_officer", agent) == nil
    end

    test "is nil (unknown, not refused) for an agent with no linked runtime or no agent" do
      agent =
        Repo.insert!(%Agent{
          slug: "gate-unlinked-#{System.unique_integer([:positive])}",
          name: "U",
          status: "active"
        })

      assert RuntimeGate.missing_tool("meeting_scribe", agent) == nil
      assert RuntimeGate.missing_tool("meeting_scribe", Ecto.UUID.generate()) == nil
      assert RuntimeGate.missing_tool("meeting_scribe", nil) == nil
    end
  end

  describe "Roles.assign_role/3 refuses an agent that can't call the role's tool" do
    test "meeting_scribe without meetings → {:error, {:missing_tool, ...}}, no row" do
      agent = agent!(false)

      assert {:error, {:missing_tool, "meeting_scribe_complete"}} =
               Roles.assign_role("meeting_scribe", agent.id, actor: admin_scope())

      refute Repo.get_by(RoleAssignment, role_key: "meeting_scribe")
    end

    test "triage_officer without meetings → {:error, {:missing_tool, ...}}, no row" do
      agent = agent!(false)

      assert {:error, {:missing_tool, "meeting_triage_file"}} =
               Roles.assign_role("triage_officer", agent.id, actor: admin_scope())

      refute Repo.get_by(RoleAssignment, role_key: "triage_officer")
    end

    test "an agent with the default profile assigns fine" do
      agent = agent!(true)
      assert {:ok, _} = Roles.assign_role("meeting_scribe", agent.id, actor: admin_scope())
      assert {:ok, _} = Roles.assign_role("triage_officer", agent.id, actor: admin_scope())
    end

    test "assign_role/2 (programmatic) is unchanged and still assigns" do
      agent = agent!(false)
      assert {:ok, _} = Roles.assign_role("meeting_scribe", agent.id)
    end
  end
end
