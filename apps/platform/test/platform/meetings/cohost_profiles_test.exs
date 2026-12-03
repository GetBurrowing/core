defmodule Platform.Meetings.CohostProfilesTest do
  @moduledoc """
  Task 01a22de1 stage 2: the install's cohost profile is one admin-set row.

  `async: false`: `import_from_env/0` reads a process-wide env variable.
  Fixtures are neutral ("Studio"); no install's persona text belongs here.
  """
  use Platform.DataCase, async: false

  alias Platform.Accounts.User
  alias Platform.Meetings.CohostProfiles
  alias Platform.Meetings.CohostProfiles.Profile
  alias Platform.Repo
  alias Platform.TenancyFixtures

  @env "COHOST_PROFILE_IMPORT_PATH"
  @studio %{"name" => "Studio", "persona" => "Studio persona.", "briefing" => "Studio briefing."}

  defp member! do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "cohost-member-#{n}@example.com",
        name: "Cohost Member #{n}",
        oidc_sub: "oidc-cohost-member-#{n}"
      })

    TenancyFixtures.member_of_all_orgs!(user)
    user
  end

  defp errors_on(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {message, _opts} -> message end)
  end

  defp errors_on_name(attrs) do
    CohostProfiles.change(nil, Map.merge(@studio, attrs))
    |> errors_on()
    |> Map.get(:name, [])
  end

  describe "the changeset" do
    test "accepts a plain name and trims it" do
      changeset = CohostProfiles.change(nil, %{@studio | "name" => "  Studio  "})
      assert changeset.valid?
      assert Ecto.Changeset.get_change(changeset, :name) == "Studio"
    end

    test "refuses the word cohost in any case, with the copy the design names" do
      for name <- ["My Cohost", "COHOST", "studiocohost"] do
        assert errors_on_name(%{"name" => name}) == ["Leave out “cohost”; it's added for you"],
               "expected #{inspect(name)} to be refused"
      end
    end

    test "caps the name at 40 characters" do
      assert errors_on_name(%{"name" => String.duplicate("a", 40)}) == []
      assert errors_on_name(%{"name" => String.duplicate("a", 41)}) != []
    end

    test "requires a name, a persona and a briefing, none of them blank" do
      for field <- ["name", "persona", "briefing"], value <- [nil, "", "   "] do
        changeset = CohostProfiles.change(nil, Map.put(@studio, field, value))
        refute changeset.valid?, "expected blank #{field} to be refused"
        assert Map.has_key?(errors_on(changeset), String.to_existing_atom(field))
      end
    end
  end

  describe "put/2 and remove/1" do
    test "a root admin sets, replaces and removes the single profile, broadcasting each" do
      admin = TenancyFixtures.root_admin!()
      CohostProfiles.subscribe()

      assert CohostProfiles.get() == nil
      assert {:ok, %Profile{name: "Studio"}} = CohostProfiles.put(admin, @studio)
      assert_receive {:cohost_profile_changed, %Profile{name: "Studio"}}

      assert {:ok, %Profile{name: "Studio Two"}} =
               CohostProfiles.put(admin, %{@studio | "name" => "Studio Two"})

      assert Repo.aggregate(Profile, :count) == 1
      assert %Profile{name: "Studio Two"} = CohostProfiles.get()

      assert {:ok, %Profile{}} = CohostProfiles.remove(admin)
      assert_receive {:cohost_profile_changed, nil}
      assert CohostProfiles.get() == nil
    end

    test "a non-admin is refused and nothing is written" do
      member = member!()

      assert CohostProfiles.put(member, @studio) == {:error, :unauthorized}
      assert CohostProfiles.put(nil, @studio) == {:error, :unauthorized}
      assert CohostProfiles.get() == nil

      {:ok, _} = CohostProfiles.put(TenancyFixtures.root_admin!(), @studio)
      assert CohostProfiles.remove(member) == {:error, :unauthorized}
      assert %Profile{name: "Studio"} = CohostProfiles.get()
    end

    test "the database holds at most one row" do
      Repo.insert!(%Profile{name: "Studio", persona: "p", briefing: "b"})

      assert_raise Ecto.ConstraintError, fn ->
        Repo.insert!(%Profile{name: "Other", persona: "p", briefing: "b"})
      end
    end
  end

  describe "import_from_env/0" do
    setup do
      previous = System.get_env(@env)
      dir = Path.join(System.tmp_dir!(), "cohost-import-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      path = Path.join(dir, "profile.json")

      File.write!(
        path,
        Jason.encode!(%{
          "name" => "Studio",
          "persona" => "Imported persona.",
          "episode_brief" => "Imported briefing."
        })
      )

      on_exit(fn ->
        if previous, do: System.put_env(@env, previous), else: System.delete_env(@env)
        File.rm_rf!(dir)
      end)

      %{path: path}
    end

    test "imports the file when the table is empty and the variable is set", %{path: path} do
      System.put_env(@env, path)

      assert {:ok, %Profile{name: "Studio"}} = CohostProfiles.import_from_env()

      assert %Profile{persona: "Imported persona.", briefing: "Imported briefing."} =
               CohostProfiles.get()
    end

    test "is a no-op when the variable is unset" do
      System.delete_env(@env)
      assert CohostProfiles.import_from_env() == :noop
      assert CohostProfiles.get() == nil
    end

    test "is a no-op when a profile already exists, never overwriting it", %{path: path} do
      {:ok, _} = CohostProfiles.put(TenancyFixtures.root_admin!(), %{@studio | "name" => "Kept"})
      System.put_env(@env, path)

      assert CohostProfiles.import_from_env() == :noop
      assert %Profile{name: "Kept", persona: "Studio persona."} = CohostProfiles.get()
    end

    test "refuses an invalid file without raising", %{path: path} do
      File.write!(path, Jason.encode!(%{"name" => "My cohost", "persona" => "p"}))
      System.put_env(@env, path)

      assert {:error, %Ecto.Changeset{}} = CohostProfiles.import_from_env()
      assert CohostProfiles.get() == nil

      System.put_env(@env, path <> ".missing")
      assert {:error, :enoent} = CohostProfiles.import_from_env()
    end

    # Boot behaviour (Dalton's question before #318 merges): the boot task
    # calls import_from_env/0 and nothing else, so each refusal here is a
    # boot that carries on with no profile, and only a log line says why.
    test "a missing file is refused without raising and writes nothing", %{path: path} do
      File.rm!(path)
      System.put_env(@env, path)

      assert {:error, :enoent} = CohostProfiles.import_from_env()
      assert CohostProfiles.get() == nil
    end

    test "a file that is not JSON is refused without raising and writes nothing", %{path: path} do
      File.write!(path, ~s({"name": "Studio", "persona": ))
      System.put_env(@env, path)

      assert {:error, %Jason.DecodeError{}} = CohostProfiles.import_from_env()
      assert CohostProfiles.get() == nil
    end

    test "JSON that is not an object is refused without raising and writes nothing",
         %{path: path} do
      File.write!(path, ~s(["Studio", "persona", "briefing"]))
      System.put_env(@env, path)

      assert {:error, :not_a_json_object} = CohostProfiles.import_from_env()
      assert CohostProfiles.get() == nil
    end
  end
end
