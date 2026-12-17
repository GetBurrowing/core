defmodule Platform.Agents.AddPolicyTest do
  @moduledoc """
  The install's "who can add agents" setting (`install_agent_settings`).

  Mutants these name:

    * make `AddPolicy.get/0` return "admins" on an empty table → "an empty
      table reads as everyone" and every member-allowed case go red;
    * drop `authorize_install/1` from `update/2` → "a member cannot change
      it" goes red;
    * drop the policy clause from `Access.Agents.may_add?/1` → "admins only
      refuses a member" goes red.
  """
  use Platform.DataCase, async: false

  import Platform.InsightFixtures

  alias Platform.Access.Agents, as: AccessAgents
  alias Platform.Access.Scope
  alias Platform.Agents.AddPolicy
  alias Platform.Repo

  defp scope(user), do: Scope.for_user(user)

  describe "get/0" do
    test "an empty table reads as everyone (no seeded row)" do
      assert Repo.aggregate(AddPolicy, :count) == 0
      assert AddPolicy.get() == "everyone"
      refute AddPolicy.admins_only?()
    end
  end

  describe "update/2" do
    test "an install admin upserts the one row, and a second save replaces it" do
      admin = person!("admin")

      assert {:ok, %AddPolicy{who_can_add: "admins"}} =
               AddPolicy.update(admin, %{who_can_add: "admins"})

      assert AddPolicy.get() == "admins"

      assert {:ok, %AddPolicy{who_can_add: "everyone"}} =
               AddPolicy.update(admin, %{"who_can_add" => "everyone"})

      assert AddPolicy.get() == "everyone"
      assert Repo.aggregate(AddPolicy, :count) == 1
    end

    test "a member cannot change it" do
      assert {:error, :unauthorized} =
               AddPolicy.update(person!("member"), %{who_can_add: "admins"})

      assert Repo.aggregate(AddPolicy, :count) == 0
      assert AddPolicy.get() == "everyone"
    end

    test "an unknown value is refused" do
      assert {:error, %Ecto.Changeset{}} =
               AddPolicy.update(person!("admin"), %{who_can_add: "nobody"})

      assert AddPolicy.get() == "everyone"
    end

    test "the database refuses an unknown value too" do
      assert_raise Postgrex.Error, ~r/install_agent_settings_who_can_add_valid/, fn ->
        Repo.query!(
          "INSERT INTO install_agent_settings (id, singleton, who_can_add, inserted_at, updated_at) VALUES (gen_random_uuid(), true, 'nobody', now(), now())"
        )
      end
    end
  end

  describe "Access.Agents.may_add?/1" do
    test "everyone (the default) lets a member who may federate add" do
      member = person!("member")
      assert AccessAgents.may_federate?(scope(member))
      assert AccessAgents.may_add?(scope(member))
    end

    test "admins only refuses a member and still lets an admin add" do
      admin = person!("admin")
      member = person!("member")
      {:ok, _} = AddPolicy.update(admin, %{who_can_add: "admins"})

      assert AccessAgents.may_federate?(scope(member))
      refute AccessAgents.may_add?(scope(member))
      assert AccessAgents.may_add?(scope(admin))
    end

    test "never more than may_federate?" do
      refute AccessAgents.may_add?(nil)
      refute AccessAgents.may_add?(Scope.for_user(nil))
    end
  end
end
