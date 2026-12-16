defmodule Platform.AccountsMeetingRingTest do
  @moduledoc """
  `Accounts.meeting_ring?/1` and `put_meeting_ring/2` (task 01a2805f stage 1):
  the per-person "ring me for meetings I'm invited to" setting in
  `users.preferences["meeting_ring"]`. Default ON; only a stored literal
  `false` is off. The write sets ONE key with `jsonb_set`, so a sibling key
  survives whichever write lands first.
  """

  use Platform.DataCase, async: true

  alias Platform.Accounts
  alias Platform.Accounts.User
  alias Platform.Repo

  defp insert_user do
    n = System.unique_integer([:positive])

    Repo.insert!(%User{
      email: "meeting_ring_#{n}@example.com",
      name: "Meeting Ring Test #{n}",
      oidc_sub: "oidc-meeting-ring-#{n}",
      avatar_url: nil
    })
  end

  test "the key is meeting_ring" do
    assert Accounts.meeting_ring_key() == "meeting_ring"
  end

  test "a user with no stored choice is rung: the default is true" do
    user = insert_user()

    assert Accounts.meeting_ring?(%User{user | preferences: %{}})
    assert Accounts.meeting_ring?(%User{user | preferences: nil})
    assert Accounts.meeting_ring?(user.id)
  end

  test "nil, an unknown id and a malformed id read as true" do
    assert Accounts.meeting_ring?(nil)
    assert Accounts.meeting_ring?(Ecto.UUID.generate())
    assert Accounts.meeting_ring?("not-a-uuid")
  end

  test "a stored non-boolean value reads as true" do
    user = insert_user()
    {:ok, _} = Accounts.update_user_preference(user.id, "meeting_ring", "false")

    assert Accounts.meeting_ring?(user.id)
    assert Accounts.meeting_ring?(%User{user | preferences: %{"meeting_ring" => 0}})
  end

  test "false round-trips, and true restores it" do
    user = insert_user()

    assert {:ok, %User{} = off} = Accounts.put_meeting_ring(user.id, false)
    refute Accounts.meeting_ring?(off)
    refute Accounts.meeting_ring?(user.id)
    assert Accounts.get_user_preferences(user.id)["meeting_ring"] == false

    assert {:ok, %User{} = on} = Accounts.put_meeting_ring(user.id, true)
    assert Accounts.meeting_ring?(on)
    assert Accounts.meeting_ring?(user.id)
    assert Accounts.get_user_preferences(user.id)["meeting_ring"] == true
  end

  test "a non-boolean value is refused with :invalid and nothing is written" do
    user = insert_user()

    for bad <- ["false", nil, 0, :off, %{}] do
      assert Accounts.put_meeting_ring(user.id, bad) == {:error, :invalid}
    end

    refute Map.has_key?(Accounts.get_user_preferences(user.id), "meeting_ring")
    assert Accounts.meeting_ring?(user.id)
  end

  test "an unknown user is not_found" do
    assert Accounts.put_meeting_ring(Ecto.UUID.generate(), false) == {:error, :not_found}
    assert Accounts.put_meeting_ring("not-a-uuid", false) == {:error, :not_found}
    assert Accounts.put_meeting_ring(nil, false) == {:error, :not_found}
    assert Accounts.put_meeting_ring(123, true) == {:error, :not_found}
  end

  test "a sibling key survives" do
    first = insert_user()
    {:ok, _} = Accounts.put_notification_level(first.id, "all")
    {:ok, _} = Accounts.put_meeting_ring(first.id, false)

    prefs = Accounts.get_user_preferences(first.id)
    assert prefs["notification_level"] == "all"
    assert prefs["meeting_ring"] == false

    second = insert_user()
    {:ok, _} = Accounts.put_meeting_ring(second.id, false)
    {:ok, _} = Accounts.put_notification_level(second.id, "direct")

    prefs = Accounts.get_user_preferences(second.id)
    assert prefs["notification_level"] == "direct"
    assert prefs["meeting_ring"] == false
  end
end
