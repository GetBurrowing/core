defmodule Platform.Federation.ProvisionAddPolicyTest do
  @moduledoc """
  "Admins only" refuses a member on every server-side add path that takes
  the member's scope: `Federation.provision_agent_runtime/4` (federate) and
  `NativeAgents.create/3` (Run on this server, and Burrow's connect paths),
  which goes through it.

  Mutant: drop the `may_add?/1` clause from the `%Scope{}` clause of
  `provision_agent_runtime/4` → every case here goes red.
  """
  use Platform.DataCase, async: false

  import Platform.InsightFixtures

  alias Platform.Access.Scope
  alias Platform.Agents.{AddPolicy, Agent, AgentRuntime, NativeAgents}
  alias Platform.Federation
  alias Platform.Repo

  defp agent_attrs(name), do: %{slug: name, name: name, status: "active"}

  defp runtime_attrs(id), do: %{runtime_id: id, transport: "websocket"}

  defp restrict!, do: {:ok, _} = AddPolicy.update(person!("admin"), %{who_can_add: "admins"})

  test "a member's federate is refused under admins only, and nothing is written" do
    member = person!("member")
    restrict!()
    n = System.unique_integer([:positive])

    assert {:error, :adding_restricted} =
             Federation.provision_agent_runtime(
               Scope.for_user(member),
               agent_attrs("restricted-fed-#{n}"),
               runtime_attrs("restricted-fed-rt-#{n}"),
               []
             )

    refute Repo.get_by(Agent, slug: "restricted-fed-#{n}")
    refute Repo.get_by(AgentRuntime, runtime_id: "restricted-fed-rt-#{n}")
  end

  test "a member's native create is refused under admins only" do
    member = person!("member")
    restrict!()

    assert {:error, :adding_restricted} =
             NativeAgents.create(member.id, %{name: "Restricted Native", harness: "claude_code"})

    refute Repo.get_by(Agent, name: "Restricted Native")
  end

  test "controls: a member under everyone, and an admin under admins only, both add" do
    member = person!("member")
    n = System.unique_integer([:positive])

    assert {:ok, %Agent{}, _runtime, _token} =
             Federation.provision_agent_runtime(
               Scope.for_user(member),
               agent_attrs("open-fed-#{n}"),
               runtime_attrs("open-fed-rt-#{n}"),
               []
             )

    admin = person!("admin")
    {:ok, _} = AddPolicy.update(admin, %{who_can_add: "admins"})

    assert {:ok, %Agent{}, _runtime} =
             NativeAgents.create(admin.id, %{name: "Admin Native #{n}", harness: "claude_code"})
  end
end
