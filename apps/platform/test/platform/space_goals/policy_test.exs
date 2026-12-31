defmodule Platform.SpaceGoals.PolicyTest do
  @moduledoc """
  The install's "who may set a goal" setting (`install_space_goal_settings`).
  What it decides is tested in `space_goals_test.exs`.
  """
  use Platform.DataCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog
  import Platform.InsightFixtures, only: [person!: 1, person!: 2]

  alias Platform.Audit.Event
  alias Platform.Repo
  alias Platform.SpaceGoals.Policy

  defp audits do
    Repo.all(
      from(e in Event,
        where: e.event_type == "platform.chat.space_goal_policy_changed",
        order_by: [asc: e.id]
      )
    )
  end

  test "an empty table reads as admins (no seeded row)" do
    assert Repo.aggregate(Policy, :count) == 0
    assert Policy.get() == "admins"
  end

  test "a setting that cannot be read is admins, and the caller's transaction survives" do
    {:ok, _} = Policy.update(person!("admin"), %{who_can_set: "everyone"})
    Repo.query!("ALTER TABLE install_space_goal_settings RENAME TO moved_away")

    assert capture_log(fn ->
             assert Repo.transaction(fn ->
                      assert Policy.get() == "admins"
                      Repo.query!("SELECT 1").rows
                    end) == {:ok, [[1]]}
           end) =~ "policy read failed"
  end

  test "an install admin upserts the one row, with one audit row per change" do
    admin = person!("admin")

    assert {:ok, %Policy{who_can_set: "everyone"}} =
             Policy.update(admin, %{who_can_set: "everyone"})

    assert Policy.get() == "everyone"
    assert {:ok, _} = Policy.update(admin, %{who_can_set: "everyone"})
    assert {:ok, _} = Policy.update(admin, %{"who_can_set" => "admins"})
    assert Policy.get() == "admins"
    assert Repo.aggregate(Policy, :count) == 1

    assert [first, second] = audits()
    assert %{"before" => "admins", "after" => "everyone"} = first.metadata
    assert %{"before" => "everyone", "after" => "admins"} = second.metadata
    assert {first.actor_type, first.actor_id} == {"user", admin.id}
  end

  test "nobody else may change it" do
    for actor <- [person!("member"), person!("admin", external: true), nil, {:agent, "x"}] do
      assert Policy.update(actor, %{who_can_set: "everyone"}) == {:error, :unauthorized}
    end

    assert Policy.get() == "admins"
    assert audits() == []
  end

  test "an unknown value is refused, by the changeset and by the database" do
    assert {:error, %Ecto.Changeset{}} =
             Policy.update(person!("admin"), %{who_can_set: "nobody"})

    assert audits() == []

    assert_raise Postgrex.Error, ~r/install_space_goal_settings_who_can_set_valid/, fn ->
      Repo.query!(
        "INSERT INTO install_space_goal_settings (singleton, who_can_set, inserted_at, updated_at) VALUES (true, 'nobody', now(), now())"
      )
    end
  end
end
