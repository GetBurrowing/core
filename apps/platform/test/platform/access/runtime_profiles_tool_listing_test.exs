defmodule Platform.Access.RuntimeProfilesToolListingTest do
  @moduledoc """
  The per-runtime `tool_listing` setting (task 01a23500 stage 1). This stage
  stores the setting and re-pushes capabilities on a change; it changes no
  listing (the filter is a later stage).
  """
  use Platform.DataCase, async: false

  import Platform.TenancyFixtures

  alias Platform.Access.{RuntimeProfile, RuntimeProfiles, Scope}
  alias Platform.Agents.NativeAgents
  alias Platform.ExternalUserFixtures, as: World
  alias Platform.Federation
  alias Platform.Repo

  defp runtime! do
    owner = root_admin!()
    {:ok, runtime} = Federation.register_runtime(owner.id, %{runtime_id: runtime_id()})
    {owner, runtime}
  end

  defp runtime_id, do: "tool-listing-#{System.unique_integer([:positive])}"

  describe "default" do
    test "a fresh profile reads :full" do
      {_owner, runtime} = runtime!()

      assert %RuntimeProfile{tool_listing: :full} = RuntimeProfiles.get(runtime)
      assert RuntimeProfiles.tool_listing(runtime) == :full
    end

    test "a runtime with no profile row reads :full" do
      {_owner, runtime} = runtime!()
      Repo.delete!(RuntimeProfiles.get(runtime))

      assert RuntimeProfiles.get(runtime) == nil
      assert RuntimeProfiles.tool_listing(runtime) == :full
      assert RuntimeProfiles.tool_listing(runtime, nil) == :full
    end

    test "a pre-existing row written without the column reads :full" do
      {_owner, runtime} = runtime!()
      Repo.delete!(RuntimeProfiles.get(runtime))

      # The shape of a row that existed before the column: no tool_listing in
      # the INSERT, so the database default is what fills it.
      Repo.query!(
        """
        INSERT INTO access_runtime_profiles (runtime_id, tool_profile, inserted_at, updated_at)
        VALUES ($1, $2, now(), now())
        """,
        [Ecto.UUID.dump!(runtime.id), ["task"]]
      )

      %{rows: [[stored]]} =
        Repo.query!(
          "SELECT tool_listing FROM access_runtime_profiles WHERE runtime_id = $1",
          [Ecto.UUID.dump!(runtime.id)]
        )

      assert stored == "full"
      assert RuntimeProfiles.tool_listing(runtime) == :full
    end
  end

  describe "set_tool_listing/2" do
    test "round-trips compact and back to full, as atoms or strings" do
      {_owner, runtime} = runtime!()

      assert {:ok, %RuntimeProfile{tool_listing: :compact}} =
               RuntimeProfiles.set_tool_listing(runtime, :compact)

      assert RuntimeProfiles.tool_listing(runtime) == :compact

      assert {:ok, %RuntimeProfile{tool_listing: :full}} =
               RuntimeProfiles.set_tool_listing(runtime, "full")

      assert RuntimeProfiles.tool_listing(runtime) == :full

      assert {:ok, _} = RuntimeProfiles.set_tool_listing(runtime, "compact")
      assert RuntimeProfiles.tool_listing(runtime) == :compact
    end

    test "creates the profile row when none exists" do
      {_owner, runtime} = runtime!()
      Repo.delete!(RuntimeProfiles.get(runtime))

      assert {:ok, _} = RuntimeProfiles.set_tool_listing(runtime, :compact)
      assert RuntimeProfiles.tool_listing(runtime) == :compact
    end

    test "does not touch the tool profile or restrictions" do
      {_owner, runtime} = runtime!()
      before = RuntimeProfiles.get(runtime)

      {:ok, _} = RuntimeProfiles.set_tool_listing(runtime, :compact)
      after_write = RuntimeProfiles.get(runtime)

      assert after_write.tool_profile == before.tool_profile
      assert after_write.restricted_permissions == before.restricted_permissions
    end

    test "an unknown value is refused and the stored value is unchanged" do
      {_owner, runtime} = runtime!()
      {:ok, _} = RuntimeProfiles.set_tool_listing(runtime, :compact)

      for bad <- ["bogus", :bogus, nil, "", "COMPACT", 1, ["compact"]] do
        assert {:error, :invalid_tool_listing} = RuntimeProfiles.set_tool_listing(runtime, bad)
      end

      assert RuntimeProfiles.tool_listing(runtime) == :compact
    end

    test "the changeset refuses an unknown value" do
      changeset =
        RuntimeProfile.changeset(%RuntimeProfile{}, %{
          runtime_id: Ecto.UUID.generate(),
          tool_listing: "bogus"
        })

      refute changeset.valid?
      assert changeset.errors[:tool_listing]
    end
  end

  describe "set_tool_listing/3" do
    test "the runtime's owner may set it" do
      {owner, runtime} = runtime!()

      assert {:ok, _} = RuntimeProfiles.set_tool_listing(Scope.for_user(owner), runtime, :compact)
      assert RuntimeProfiles.tool_listing(runtime) == :compact
    end

    test "a scope that cannot manage the runtime is refused and nothing is written" do
      {_owner, runtime} = runtime!()
      stranger = Scope.for_user(World.create_user!())

      assert {:error, :unauthorized} =
               RuntimeProfiles.set_tool_listing(stranger, runtime, :compact)

      assert RuntimeProfiles.tool_listing(runtime) == :full
    end
  end

  describe "re-push after a write" do
    # Mutant: delete the broadcast in set_tool_listing/2 -> no message arrives
    # and this goes red.
    test "a successful write asks the runtime's channel to re-push" do
      {_owner, runtime} = runtime!()

      :ok =
        Phoenix.PubSub.subscribe(Platform.PubSub, NativeAgents.owner_topic(runtime.runtime_id))

      {:ok, _} = RuntimeProfiles.set_tool_listing(runtime, :compact)

      runtime_slug = runtime.runtime_id
      assert_receive {:runtime_listing_changed, %{runtime_id: ^runtime_slug}}
    end

    test "a refused write sends nothing" do
      {_owner, runtime} = runtime!()

      :ok =
        Phoenix.PubSub.subscribe(Platform.PubSub, NativeAgents.owner_topic(runtime.runtime_id))

      stranger = Scope.for_user(World.create_user!())

      {:error, :invalid_tool_listing} = RuntimeProfiles.set_tool_listing(runtime, "bogus")
      {:error, :unauthorized} = RuntimeProfiles.set_tool_listing(stranger, runtime, :compact)

      refute_receive {:runtime_listing_changed, _}, 100
    end
  end
end
