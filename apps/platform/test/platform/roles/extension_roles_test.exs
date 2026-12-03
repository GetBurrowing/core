defmodule Platform.Roles.ExtensionRolesTest do
  @moduledoc """
  An add-on contributes a role (task 01a22de1 stage 4): "a role contributed
  by an add-on appears in the role list, can be assigned, and its
  responsibilities fire; with the add-on absent, none of that exists."

  `Platform.FakeRoleExtension` (test/support) contributes role
  `test_curator`, the cron responsibility `test_curator.tick` and the
  prompt template `test_curator.tick.v1`. The "present" cases boot it the
  way production does: a per-case `Responsibilities.Registry` (whose init
  runs `Roles.ExtensionSync.sync/0` and then registers the extension's
  handler) and a per-case `Responsibilities.Router` stepped in simulated
  time. The "absent" cases build the same rows with the extension
  registered, then take it out of the config and leave every row in place.
  """
  use Platform.DataCase, async: false

  alias Platform.Extensions
  alias Platform.FakeRoleExtension
  alias Platform.Orchestration.PromptTemplates
  alias Platform.Repo
  alias Platform.Responsibilities
  alias Platform.Responsibilities.{Providers, Registry, Router}
  alias Platform.Roles
  alias Platform.Roles.{ExtensionSync, Role}

  @role "test_curator"
  @key "test_curator.tick"
  # A minute boundary the hourly expression fires on, in 2030 so a Router
  # reading the wall clock instead of the seam could not match it.
  @before ~U[2030-01-07 09:59:30Z]
  @fire_at ~U[2030-01-07 10:00:00Z]

  setup do
    Application.put_env(:platform, :fake_role_extension_test_pid, self())
    :ok
  end

  # ── fixtures ─────────────────────────────────────────────────────────────

  defp agent! do
    %Platform.Agents.Agent{}
    |> Platform.Agents.Agent.changeset(%{
      slug: "test-curator-#{System.unique_integer([:positive])}",
      name: "Curator Agent",
      status: "active",
      kind: "native",
      workspace_id: nil
    })
    |> Repo.insert!()
  end

  defp start_registry! do
    name = Module.concat([Registry, "ExtRoles#{System.unique_integer([:positive])}"])
    start_supervised!({Registry, name: name, providers: []}, id: name)
    name
  end

  defp start_router! do
    clock = start_supervised!({Agent, fn -> @before end}, id: {:clock, make_ref()})
    name = Module.concat([Router, "ExtRoles#{System.unique_integer([:positive])}"])

    pid =
      start_supervised!(
        {Router,
         name: name, check_interval_ms: :timer.hours(24), now_fn: fn -> Agent.get(clock, & &1) end},
        id: name
      )

    Agent.update(clock, fn _ -> @fire_at end)
    send(pid, {:tick_at, @fire_at})
    _ = :sys.get_state(pid)
    pid
  end

  # The extension registered, its rows synced and registered, and an agent
  # holding its role.
  defp present! do
    :ok = FakeRoleExtension.register()
    registry = start_registry!()
    agent = agent!()
    {:ok, _} = Roles.assign_role(@role, agent.id)
    %{registry: registry, agent: agent}
  end

  # Take the extension out of the config, rows left in place.
  defp remove_extension!, do: Application.put_env(:platform, :extensions, [])

  # ── present ──────────────────────────────────────────────────────────────

  describe "with the extension registered" do
    test "its role is valid, listed after sync, bundled, and its template row exists" do
      :ok = FakeRoleExtension.register()

      assert @role in Role.valid_keys()
      refute @role in Role.core_keys()
      refute Enum.any?(Roles.list_roles(), &(&1.key == @role))

      assert %{roles: 1, bundle_rows: 1, prompt_templates: 1} = ExtensionSync.sync()
      # Insert-if-missing: a second sync inserts nothing.
      assert %{roles: 0, bundle_rows: 0, prompt_templates: 0} = ExtensionSync.sync()

      assert Enum.any?(Roles.list_roles(), &(&1.key == @role))
      assert Roles.bundle_for(@role) == [@key]

      assert %{content: "Curate."} =
               PromptTemplates.get_template_by_slug(FakeRoleExtension.slug())
    end

    test "an agent can be assigned to it" do
      %{agent: agent} = present!()

      assert Roles.agent_id_for_role(@role) == agent.id
      assert Enum.any?(Roles.roles_for(agent.id), &(&1.key == @role))
      assert Role.changeset(%Role{}, %{key: @role, name: "n", description: "d", icon: "i"}).valid?
    end

    test "the Registry stamps its rows and the Router fires them to its provider" do
      %{registry: registry} = present!()

      row = Responsibilities.get_by_key(@key)
      assert row.metadata["contributed_by"] == inspect(FakeRoleExtension)
      assert FakeRoleExtension.Handler in Registry.providers(registry)
      assert Providers.feature_provider("test_curator") == {:ok, FakeRoleExtension.Provider}

      start_router!()

      assert_receive {:test_curator_fired, @key, %{kind: :cron}}
      assert Router.fire(@key, %{kind: :manual}) == {:ok, :handled}
    end
  end

  # ── absent ───────────────────────────────────────────────────────────────

  describe "with the extension removed and its rows left in place" do
    setup do
      present!()
      remove_extension!()
      :ok
    end

    test "its role is not valid and not listed, though the row is still there" do
      refute @role in Role.valid_keys()
      refute Enum.any?(Roles.list_roles(), &(&1.key == @role))
      assert Repo.get(Role, @role)
      assert Roles.assigned_agents() |> Enum.all?(&(&1.role_key != @role))
    end

    test "assignment and the role changeset are refused" do
      # Free the role, so a refusal can only come from the key check.
      :ok = Roles.unassign_role(@role)

      assert {:error, %Ecto.Changeset{} = cs} = Roles.assign_role(@role, agent!().id)
      assert {_, [validation: :inclusion, enum: _]} = cs.errors[:role_key]

      refute Role.changeset(%Role{}, %{key: @role, name: "n", description: "d", icon: "i"}).valid?
    end

    test "a Router tick does not fire the leftover row" do
      row = Responsibilities.get_by_key(@key)
      assert row.metadata["contributed_by"] == inspect(FakeRoleExtension)
      # The leftover row still has an assignee: only the contributor check
      # stands between it and a dispatch.
      assert Roles.assignee_for(@key)

      start_router!()

      refute_receive {:test_curator_fired, @key, _}, 200
      assert Router.fire(@key, %{kind: :manual}) == {:ok, :contributor_absent}
      assert Responsibilities.outcome({:ok, :contributor_absent}) == :not_applicable
    end
  end

  # ── collision ────────────────────────────────────────────────────────────

  test "a role key equal to a core key fails Extensions.validate/0" do
    :ok = FakeRoleExtension.register([FakeRoleExtension.Colliding])

    assert {:error, messages} = Extensions.validate()
    assert Enum.any?(messages, &(&1 =~ ~s(role key "designer") and &1 =~ "core"))

    # Control: the non-colliding extension validates.
    Application.put_env(:platform, :extensions, [FakeRoleExtension])
    assert Extensions.validate() == :ok
  end

  test "two extensions claiming one role key, feature or slug fail Extensions.validate/0" do
    :ok = FakeRoleExtension.register([FakeRoleExtension, FakeRoleExtension.Twin])

    assert {:error, messages} = Extensions.validate()
    assert Enum.any?(messages, &(&1 =~ ~s(role key "test_curator")))
    assert Enum.any?(messages, &(&1 =~ ~s(responsibility feature "test_curator")))
    assert Enum.any?(messages, &(&1 =~ ~s(prompt template slug "test_curator.tick.v1")))
  end
end
