defmodule Platform.Plugins.DirectoryTest do
  @moduledoc """
  The versioned plugin directory (task 01a26674 stage 1): immutable
  `(name, version)` rows, a per-name current pointer, and the digest shared
  with `Platform.Plugins.Peer.fingerprint_files/1`.

  Mutation probe this file is built to kill: replacing the plain
  `Repo.insert` of a version row in `Directory` with an upsert
  (`on_conflict: :replace_all` or `{:replace, ...}`,
  `conflict_target: [:name, :version]`) makes "a different digest for a
  published version is refused and the existing row is unchanged" fail: the
  call returns `{:ok, _, :published}` and the stored files and digest change.
  `on_conflict: :nothing` fails the same test (the call no longer refuses).

  Second probe (stage 2, binding review note): dropping the composite foreign
  key `plugin_directory_entries_current_version_fkey` from the migration makes
  both tests under "the current pointer's foreign key" fail.
  """

  use Platform.DataCase, async: true

  alias Platform.Audit
  alias Platform.Plugins.Directory
  alias Platform.Plugins.Directory.{Entry, Publish, Version}
  alias Platform.Plugins.Peer

  @v1_files %{
    "lib/notes/extension.ex" =>
      "defmodule Plugins.Notes.Extension do\n  def version, do: \"0.1.0\"\nend\n",
    "README.md" => "# Notes\n"
  }

  @v2_files %{
    "lib/notes/extension.ex" =>
      "defmodule Plugins.Notes.Extension do\n  def version, do: \"0.2.0\"\n  def more, do: :ok\nend\n",
    "README.md" => "# Notes\n"
  }

  defp unique_name, do: "notes_#{System.unique_integer([:positive])}"

  defp source(task_id \\ Ecto.UUID.generate()) do
    %{
      source_repo: "example/plugins",
      source_sha: String.duplicate("a", 40),
      source_path: "plugins/notes",
      task_id: task_id
    }
  end

  defp attach_telemetry(events) do
    test_pid = self()
    handler_id = "directory-test-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      handler_id,
      events,
      fn event, measurements, metadata, _ ->
        send(test_pid, {:telemetry, event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  defp version_count(name) do
    Repo.aggregate(from(v in Version, where: v.name == ^name), :count)
  end

  describe "publish/4" do
    test "inserts an immutable version and points current at it" do
      name = unique_name()
      task_id = Ecto.UUID.generate()

      assert {:ok, %Version{} = row, :published} =
               Directory.publish(name, "0.1.0", @v1_files, source(task_id))

      assert row.name == name
      assert row.version == "0.1.0"
      assert row.digest == Peer.fingerprint_files(Enum.to_list(@v1_files))
      assert row.digest =~ ~r/\A[0-9a-f]{64}\z/
      assert row.files == @v1_files
      assert row.byte_size == @v1_files |> Map.values() |> Enum.map(&byte_size/1) |> Enum.sum()
      assert row.source_repo == "example/plugins"
      assert row.source_sha == String.duplicate("a", 40)
      assert row.source_path == "plugins/notes"
      assert row.task_id == task_id
      assert row.previous_current_version == nil

      assert %Version{id: id, version: "0.1.0"} = Directory.current(name)
      assert id == row.id
      assert %Entry{updated_by_task_id: ^task_id} = Repo.get!(Entry, name)
      assert Directory.get_version(name, "0.1.0").files == @v1_files
    end

    test "a second version moves the pointer and reports the previous one" do
      name = unique_name()
      {:ok, _, :published} = Directory.publish(name, "0.1.0", @v1_files, source())

      assert {:ok, row, :published} = Directory.publish(name, "0.2.0", @v2_files, source())
      assert row.previous_current_version == "0.1.0"
      assert Directory.current(name).version == "0.2.0"
      assert version_count(name) == 2
    end

    test "the same version with the same digest is idempotent and writes nothing" do
      name = unique_name()
      {:ok, first, :published} = Directory.publish(name, "0.1.0", @v1_files, source())
      {:ok, _, :published} = Directory.publish(name, "0.2.0", @v2_files, source())
      entry_before = Repo.get!(Entry, name)

      assert {:ok, existing, :already_published} =
               Directory.publish(name, "0.1.0", @v1_files, source())

      assert existing.id == first.id
      assert existing.digest == first.digest
      assert version_count(name) == 2
      # The pointer is not moved back by a retry of an older publish.
      assert Repo.get!(Entry, name) == entry_before
      assert Directory.current(name).version == "0.2.0"
    end

    test "a different digest for a published version is refused and the existing row is unchanged" do
      name = unique_name()
      {:ok, original, :published} = Directory.publish(name, "0.1.0", @v1_files, source())
      entry_before = Repo.get!(Entry, name)

      changed = Map.put(@v1_files, "README.md", "# Notes, changed\n")

      assert {:error, :version_exists} =
               Directory.publish(name, "0.1.0", changed, source(Ecto.UUID.generate()))

      stored = Directory.get_version(name, "0.1.0")
      assert stored.id == original.id
      assert stored.digest == original.digest
      assert stored.files == @v1_files
      assert stored.byte_size == original.byte_size
      assert stored.task_id == original.task_id
      assert version_count(name) == 1
      assert Repo.get!(Entry, name) == entry_before
    end

    test "a refused publish moves no pointer even when another version is current" do
      name = unique_name()
      {:ok, _, :published} = Directory.publish(name, "0.1.0", @v1_files, source())
      {:ok, _, :published} = Directory.publish(name, "0.2.0", @v2_files, source())

      assert {:error, :version_exists} = Directory.publish(name, "0.1.0", @v2_files, source())
      assert Directory.current(name).version == "0.2.0"
    end

    test "refuses a bad name, version or file map and writes nothing" do
      assert {:error, :invalid_name} = Directory.publish("Bad-Name", "0.1.0", @v1_files)
      assert {:error, :invalid_name} = Directory.publish(nil, "0.1.0", @v1_files)

      name = unique_name()
      assert {:error, :invalid_version} = Directory.publish(name, "", @v1_files)
      assert {:error, :invalid_version} = Directory.publish(name, " 0.1.0", @v1_files)
      assert {:error, :invalid_version} = Directory.publish(name, nil, @v1_files)
      assert {:error, :invalid_files} = Directory.publish(name, "0.1.0", %{})
      assert {:error, :invalid_files} = Directory.publish(name, "0.1.0", %{"a.md" => <<0xFF>>})
      assert {:error, :invalid_files} = Directory.publish(name, "0.1.0", [{"a.md", "x"}])

      assert version_count(name) == 0
      assert Repo.get(Entry, name) == nil
      assert Directory.current(name) == nil
    end

    test "emits :published with no file contents and persists an audit row" do
      attach_telemetry([[:platform, :plugins, :directory, :published]])
      name = unique_name()

      {:ok, row, :published} = Directory.publish(name, "0.1.0", @v1_files, source())

      assert_receive {:telemetry, [:platform, :plugins, :directory, :published], measurements,
                      %{name: ^name} = metadata}

      assert measurements.byte_size == row.byte_size
      assert metadata.actor_type == "system"
      assert metadata.action == "published"
      assert metadata.resource_type == "plugin_directory_version"
      assert metadata.resource_id == row.id
      assert metadata.version == "0.1.0"
      assert metadata.digest == row.digest
      refute Map.has_key?(metadata, :files)

      for {_rel, content} <- @v1_files, value <- Map.values(metadata) do
        refute value == content
      end

      assert [event] =
               Audit.list(
                 event_type: "platform.plugins.directory.published",
                 resource_id: row.id
               )

      assert event.actor_type == "system"
      assert event.resource_type == "plugin_directory_version"
      assert event.metadata["digest"] == row.digest
      refute Map.has_key?(event.metadata, "files")
    end

    test "an idempotent retry and a refusal emit nothing" do
      name = unique_name()
      {:ok, _, :published} = Directory.publish(name, "0.1.0", @v1_files, source())
      attach_telemetry([[:platform, :plugins, :directory, :published]])

      {:ok, _, :already_published} = Directory.publish(name, "0.1.0", @v1_files, source())
      {:error, :version_exists} = Directory.publish(name, "0.1.0", @v2_files, source())

      refute_received {:telemetry, _, _, %{name: ^name}}
    end
  end

  describe "republish/3 (rollback)" do
    test "moves the pointer back to an earlier version without writing a version row" do
      name = unique_name()
      {:ok, v1, :published} = Directory.publish(name, "0.1.0", @v1_files, source())
      {:ok, v2, :published} = Directory.publish(name, "0.2.0", @v2_files, source())
      task_id = Ecto.UUID.generate()

      attach_telemetry([[:platform, :plugins, :directory, :republished]])

      assert {:ok, %Version{} = row} = Directory.republish(name, "0.1.0", task_id)
      assert row.id == v1.id
      assert row.digest == v1.digest
      assert row.previous_current_version == "0.2.0"

      assert Directory.current(name).id == v1.id
      assert %Entry{updated_by_task_id: ^task_id} = Repo.get!(Entry, name)
      assert version_count(name) == 2
      assert Directory.get_version(name, "0.1.0").files == @v1_files
      assert Directory.get_version(name, "0.2.0").digest == v2.digest

      assert_receive {:telemetry, [:platform, :plugins, :directory, :republished], _,
                      %{name: ^name} = metadata}

      assert metadata.version == "0.1.0"
      assert metadata.previous_current_version == "0.2.0"
      assert metadata.resource_id == v1.id
      refute Map.has_key?(metadata, :files)

      assert [_] =
               Audit.list(
                 event_type: "platform.plugins.directory.republished",
                 resource_id: v1.id
               )
    end

    test "an unknown version is refused and the pointer stays" do
      name = unique_name()
      {:ok, _, :published} = Directory.publish(name, "0.1.0", @v1_files, source())

      assert {:error, :unknown_version} = Directory.republish(name, "9.9.9")
      assert Directory.current(name).version == "0.1.0"
      assert version_count(name) == 1

      assert {:error, :unknown_version} = Directory.republish(unique_name(), "0.1.0")
    end
  end

  describe "reads" do
    test "list_versions/1 returns every version in publish order" do
      name = unique_name()
      {:ok, _, :published} = Directory.publish(name, "0.2.0", @v2_files, source())
      {:ok, _, :published} = Directory.publish(name, "0.1.0", @v1_files, source())
      {:ok, _, :published} = Directory.publish(name, "1.0.0", Map.put(@v1_files, "x.md", "x"))
      {:ok, _, :already_published} = Directory.publish(name, "0.2.0", @v2_files, source())

      assert Enum.map(Directory.list_versions(name), & &1.version) == ["0.2.0", "0.1.0", "1.0.0"]
      assert Directory.list_versions(unique_name()) == []
    end

    test "current/1 and get_version/2 are nil for an unknown plugin" do
      assert Directory.current(unique_name()) == nil
      assert Directory.get_version(unique_name(), "0.1.0") == nil
    end

    test "versions of different plugins do not collide" do
      a = unique_name()
      b = unique_name()
      {:ok, _, :published} = Directory.publish(a, "0.1.0", @v1_files, source())
      {:ok, _, :published} = Directory.publish(b, "0.1.0", @v2_files, source())

      assert Directory.current(a).files == @v1_files
      assert Directory.current(b).files == @v2_files
    end
  end

  describe "the database guarantee" do
    test "the unique index refuses a second (name, version) row inserted directly" do
      name = unique_name()
      {:ok, _, :published} = Directory.publish(name, "0.1.0", @v1_files, source())

      attrs = %{
        name: name,
        version: "0.1.0",
        digest: String.duplicate("0", 64),
        files: %{"a.md" => "a"},
        byte_size: 1
      }

      assert {:error, changeset} = Repo.insert(Version.changeset(attrs))
      assert {_, opts} = changeset.errors[:name]
      assert opts[:constraint] == :unique
      assert version_count(name) == 1
    end
  end

  describe "the current pointer's foreign key" do
    test "pointing a new entry at an unpublished version raises a foreign-key error" do
      name = unique_name()

      assert_raise Ecto.ConstraintError, ~r/plugin_directory_entries_current_version_fkey/, fn ->
        Repo.insert!(%Entry{name: name, current_version: "0.1.0", updated_at: DateTime.utc_now()})
      end
    end

    test "moving an existing entry to an unpublished version raises a foreign-key error" do
      name = unique_name()
      {:ok, _, :published} = Directory.publish(name, "0.1.0", @v1_files, source())

      error =
        assert_raise Postgrex.Error, fn ->
          Repo.update_all(from(e in Entry, where: e.name == ^name),
            set: [current_version: "9.9.9"]
          )
        end

      assert error.postgres.code == :foreign_key_violation
      assert error.postgres.constraint == "plugin_directory_entries_current_version_fkey"
    end
  end

  describe "publish requests" do
    test "a republish request needs republish_version; kind and status are constrained" do
      ok = Publish.changeset(%{kind: "publish", name: "notes"})
      assert ok.valid?

      refute Publish.changeset(%{kind: "republish", name: "notes"}).valid?

      assert Publish.changeset(%{kind: "republish", name: "notes", republish_version: "0.1.0"}).valid?

      refute Publish.changeset(%{kind: "delete", name: "notes"}).valid?
      refute Publish.changeset(%{kind: "publish", name: "notes", status: "done"}).valid?

      assert {:ok, %Publish{status: "queued"}} = Repo.insert(ok)

      assert_raise Postgrex.Error, ~r/plugin_directory_publishes_status_check/, fn ->
        Repo.query!(
          "INSERT INTO plugin_directory_publishes (id, kind, name, status, inserted_at, updated_at) " <>
            "VALUES (gen_random_uuid(), 'publish', 'notes', 'done', now(), now())"
        )
      end
    end
  end
end
