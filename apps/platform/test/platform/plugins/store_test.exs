defmodule Platform.Plugins.StoreTest do
  @moduledoc """
  The plugin record store, its versioning rules and the task's one core
  migration (ADR 0065 section 7, task 01a241aa stage 2). Plugins are loaded
  through the REAL loader from generic plugin directories written per test.

  Mutation probes this file is built to kill:

    1. the newer-version guard in `Store` (`schema_version > version`)
       changed to `>=` or deleted: "a record of a newer version is refused
       on get and put and flagged on list" fails (and, for `>=`, every read
       of a current record does too);
    2. the on-load upgrade moved to one transaction per RECORD: "a raising
       step switches the plugin off and leaves every record at version 1,
       byte for byte" fails, because records 1 and 2 of 5 commit at version 2
       before the 3rd raises;
    3. (task 01a2445a stage 3) `Loader.peer_mark_changed/3` writing through
       `Registry.put_status/2` instead of `put_status_local/2`: "a peer's
       mark of who changed a plugin is never stored" fails (the stored row
       gains `last_changed_by`).
  """

  use Platform.DataCase, async: false

  alias Platform.Plugins.{Loader, PluginRecord, Registry, Store}

  @plugin "notes"
  @migration "20261204170000_create_plugin_records.exs"
  # The newest migration on origin/main when this task's branch was cut.
  @last_main_migration 20_261_203_050_200

  setup do
    root = Platform.TestTemp.mkdir!("plugin-store")

    on_exit(fn ->
      Loader.unload(@plugin)
      Registry.forget(@plugin)
      File.rm_rf!(root)
    end)

    %{root: root}
  end

  # ── Fixture plugin ─────────────────────────────────────────────────────

  # Writes plugin `notes` with one collection `items` at `version`, the given
  # upgrade step source (a function body over `body`) and optional schema,
  # then loads it through the real loader.
  defp load_notes(root, opts) do
    version = Keyword.get(opts, :version, 1)
    step = Keyword.get(opts, :step)
    schema = Keyword.get(opts, :schema, "nil")

    upgrades = if step, do: "%{1 => &__MODULE__.step1/1}", else: "%{}"

    step_fun =
      if step do
        """
          def step1(body) do
            #{step}
          end
        """
      else
        ""
      end

    source = """
    defmodule Plugins.Notes.Extension do
      @moduledoc false
      @behaviour Platform.Extension

      @impl true
      def collections do
        [
          %{name: "items", version: #{version}, schema: #{schema}, upgrades: #{upgrades}},
          %{name: "tags", version: 1}
        ]
      end

    #{step_fun}

      @impl true
      def canvas_kinds, do: []
      @impl true
      def mcp_tool_bundles, do: []
      @impl true
      def runtime_channel_events, do: []
      @impl true
      def handle_runtime_event(_event, _runtime_id, _payload), do: :ok
      @impl true
      def runtime_disconnected(_runtime_id), do: :ok
      @impl true
      def live_hooks, do: []
      @impl true
      def experiment_surfaces, do: []
      @impl true
      def experiment_metrics, do: %{}
      @impl true
      def migrations_path, do: nil
    end
    """

    path = Path.join([root, @plugin, "lib", "extension.ex"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, source)
    Loader.load(root, @plugin)
  end

  defp rows(collection \\ "items") do
    Repo.all(
      from(r in PluginRecord,
        where: r.plugin == @plugin and r.collection == ^collection,
        order_by: r.id,
        select: %{
          id: r.record_id,
          version: r.schema_version,
          text: fragment("?::text", r.body),
          updated_at: r.updated_at
        }
      )
    )
  end

  # Writes `n` records at version 1, then switches the plugin off, as a
  # restart would leave it: the next load is a fresh one, not a reload.
  defp seed_v1(root, n) do
    assert {:ok, _} = load_notes(root, version: 1)

    for i <- 1..n do
      assert {:ok, _} = Store.put(@plugin, "items", "r#{i}", %{"title" => "Note #{i}", "n" => i})
    end

    Loader.unload(@plugin)
    rows()
  end

  # ── CRUD and filters ───────────────────────────────────────────────────

  describe "records" do
    test "put, get, list, delete round-trip as plain JSON with string keys", %{root: root} do
      assert {:ok, Plugins.Notes.Extension} = load_notes(root, version: 1)

      assert {:ok, %{id: "a", body: %{"title" => "A", "n" => 1}, schema_version: 1}} =
               Store.put(@plugin, "items", "a", %{title: "A", n: 1})

      assert {:ok, %{body: %{"title" => "A"}, newer_version?: false}} =
               Store.get(@plugin, "items", "a")

      # A second put replaces the body and keeps the id.
      assert {:ok, %{body: %{"title" => "A2"}}} =
               Store.put(@plugin, "items", "a", %{"title" => "A2"})

      assert {:ok, %{body: %{"title" => "A2"} = body}} = Store.get(@plugin, "items", "a")
      refute Map.has_key?(body, "n")

      assert :ok = Store.delete(@plugin, "items", "a")
      assert {:error, :not_found} = Store.get(@plugin, "items", "a")
      assert {:error, :not_found} = Store.delete(@plugin, "items", "a")
    end

    test "list filters on top-level body keys, limits and orders", %{root: root} do
      assert {:ok, _} = load_notes(root, version: 1)

      for {id, colour} <- [{"a", "red"}, {"b", "blue"}, {"c", "red"}] do
        assert {:ok, _} = Store.put(@plugin, "items", id, %{"colour" => colour, "id" => id})
      end

      # Collections are separate.
      assert {:ok, _} = Store.put(@plugin, "tags", "a", %{"colour" => "red"})

      assert {:ok, all} = Store.list(@plugin, "items")
      assert Enum.map(all, & &1.id) == ["a", "b", "c"]

      assert {:ok, red} = Store.list(@plugin, "items", where: %{"colour" => "red"})
      assert Enum.map(red, & &1.id) == ["a", "c"]

      assert {:ok, [%{id: "a"}]} = Store.list(@plugin, "items", limit: 1)

      # Touch "a" so it is the most recently updated.
      assert {:ok, _} = Store.put(@plugin, "items", "a", %{"colour" => "red", "id" => "a"})

      assert {:ok, [%{id: "a"} | _]} =
               Store.list(@plugin, "items", order_by: {:desc, :updated_at})

      assert {:ok, [%{id: "c"} | _]} =
               Store.list(@plugin, "items", order_by: {:desc, :inserted_at})

      assert {:error, {:invalid, _}} = Store.list(@plugin, "items", order_by: :title)
      assert {:error, {:invalid, _}} = Store.list(@plugin, "items", limit: 0)
    end

    test "an unknown collection or plugin is an error, never a silent write", %{root: root} do
      assert {:ok, _} = load_notes(root, version: 1)

      assert {:error, :unknown_collection} = Store.put(@plugin, "nope", "a", %{})
      assert {:error, :unknown_collection} = Store.get(@plugin, "nope", "a")
      assert {:error, :unknown_collection} = Store.list(@plugin, "nope")
      assert {:error, :unknown_plugin} = Store.put("absent", "items", "a", %{})
      assert rows("nope") == []
    end

    test "a body must be a JSON map", %{root: root} do
      assert {:ok, _} = load_notes(root, version: 1)

      assert {:error, {:invalid, _}} = Store.put(@plugin, "items", "a", [1, 2])
      assert {:error, {:invalid, _}} = Store.put(@plugin, "items", "a", %{"at" => {1, 2}})
      assert rows() == []
    end

    test "a body that breaks the collection's schema is rejected with messages", %{root: root} do
      schema =
        ~s|%{"type" => "object", "required" => ["title"], "properties" => %{"title" => %{"type" => "string", "maxLength" => 5}}}|

      assert {:ok, _} = load_notes(root, version: 1, schema: schema)

      assert {:error, {:invalid, [_ | _] = missing}} = Store.put(@plugin, "items", "a", %{})
      assert Enum.any?(missing, &(&1 =~ "title"))

      assert {:error, {:invalid, [_ | _]}} =
               Store.put(@plugin, "items", "a", %{"title" => "far too long"})

      assert {:ok, _} = Store.put(@plugin, "items", "a", %{"title" => "ok"})
      assert [%{id: "a"}] = rows()
    end
  end

  # ── Upgrades on load ───────────────────────────────────────────────────

  describe "upgrades when the plugin loads" do
    test "v1 records are read at v2 with the upgraded shape and stored at v2", %{root: root} do
      seed_v1(root, 3)

      assert {:ok, _} =
               load_notes(root,
                 version: 2,
                 step: ~s|%{"name" => body["title"], "n" => body["n"], "cols" => 8}|
               )

      assert Registry.status(@plugin).status == :on
      assert Enum.all?(rows(), &(&1.version == 2))

      assert {:ok, %{body: %{"name" => "Note 2", "cols" => 8} = body, schema_version: 2}} =
               Store.get(@plugin, "items", "r2")

      refute Map.has_key?(body, "title")

      assert {:ok, listed} = Store.list(@plugin, "items")
      assert Enum.map(listed, & &1.body["name"]) == ["Note 1", "Note 2", "Note 3"]
    end

    test "a raising step switches the plugin off and leaves every record at version 1, byte for byte",
         %{root: root} do
      before = seed_v1(root, 5)
      assert length(before) == 5

      # The 3rd of 5 records raises.
      assert {:error, "Data upgrade failed: items version 1 -> 2", text} =
               load_notes(root,
                 version: 2,
                 step: ~s|if body["n"] == 3, do: raise("bad record"), else: Map.put(body, "v", 2)|
               )

      assert text =~ "bad record"

      status = Registry.status(@plugin)
      assert status.status == :off
      assert status.reason == "Data upgrade failed: items version 1 -> 2"
      assert status.error =~ "bad record"
      refute Plugins.Notes.Extension in Registry.active()

      assert rows() == before
    end

    test "a step that returns a non-map fails the same way", %{root: root} do
      before = seed_v1(root, 2)

      assert {:error, "Data upgrade failed: items version 1 -> 2", text} =
               load_notes(root, version: 2, step: ~s|if body["n"] == 2, do: :oops, else: body|)

      assert text =~ ":oops"
      assert Registry.status(@plugin).status == :off
      assert rows() == before
    end

    test "rerunning after fixing the step completes the upgrade", %{root: root} do
      seed_v1(root, 3)

      assert {:error, "Data upgrade failed: items version 1 -> 2", _} =
               load_notes(root, version: 2, step: ~s|raise "not yet"|)

      assert Enum.all?(rows(), &(&1.version == 1))

      assert {:ok, _} = load_notes(root, version: 2, step: ~s|Map.put(body, "fixed", true)|)
      assert Registry.status(@plugin).status == :on
      assert Enum.all?(rows(), &(&1.version == 2))
      assert {:ok, %{body: %{"fixed" => true}}} = Store.get(@plugin, "items", "r1")
    end

    test "a failed upgrade on RELOAD keeps the running version on and the records at v1",
         %{root: root} do
      assert {:ok, _} = load_notes(root, version: 1)
      assert {:ok, _} = Store.put(@plugin, "items", "a", %{"title" => "A"})
      before = rows()

      assert {:error, "Data upgrade failed: items version 1 -> 2", _} =
               load_notes(root, version: 2, step: ~s|raise "no"|)

      status = Registry.status(@plugin)
      assert status.status == :on
      assert {"Data upgrade failed: items version 1 -> 2", _} = status.last_error
      assert rows() == before

      assert {:ok, %{schema_version: 1, body: %{"title" => "A"}}} =
               Store.get(@plugin, "items", "a")
    end

    test "a missing step is a failed upgrade, not a silent skip", %{root: root} do
      before = seed_v1(root, 1)

      assert {:error, "Data upgrade failed: items version 1 -> 2", text} =
               load_notes(root, version: 2)

      assert text =~ "no upgrade step"
      assert rows() == before
    end
  end

  # ── Reads ──────────────────────────────────────────────────────────────

  describe "reads" do
    test "a record written below the current version since the load is upgraded on read",
         %{root: root} do
      assert {:ok, _} =
               load_notes(root, version: 2, step: ~s|%{"name" => body["title"]}|)

      # An older node writes a v1 record after this node loaded v2.
      Repo.insert!(%PluginRecord{
        plugin: @plugin,
        collection: "items",
        record_id: "old",
        body: %{"title" => "From v1"},
        schema_version: 1
      })

      assert {:ok, %{body: %{"name" => "From v1"}, schema_version: 2}} =
               Store.get(@plugin, "items", "old")

      assert [%{version: 2}] = rows()
    end

    test "a record of a newer version is refused on get and put and flagged on list",
         %{root: root} do
      assert {:ok, _} = load_notes(root, version: 2, step: ~s|body|)
      assert {:ok, _} = Store.put(@plugin, "items", "current", %{"name" => "fine"})
      assert {:ok, _} = Store.put(@plugin, "items", "future", %{"name" => "from v3"})

      from(r in PluginRecord, where: r.plugin == @plugin and r.record_id == "future")
      |> Repo.update_all(set: [schema_version: 3, body: %{"shape" => "v3 only"}])

      before = rows()

      assert {:error, {:newer_version, 3}} = Store.get(@plugin, "items", "future")
      assert {:error, {:newer_version, 3}} = Store.put(@plugin, "items", "future", %{"x" => 1})

      assert {:ok, [current, future]} = Store.list(@plugin, "items")
      assert %{id: "current", newer_version?: false, body: %{"name" => "fine"}} = current
      assert future == %{id: "future", schema_version: 3, newer_version?: true}

      # The refused put changed nothing.
      assert rows() == before

      # A record at the current version is NOT refused.
      assert {:ok, %{schema_version: 2}} = Store.get(@plugin, "items", "current")
    end
  end

  # ── Plugin status persistence ──────────────────────────────────────────

  describe "plugin status" do
    test "is written through to the store under _core/plugin_status", %{root: root} do
      assert {:ok, _} = load_notes(root, version: 1)

      assert {:ok, %{body: body}} = Store.get("_core", "plugin_status", @plugin)
      assert body["status"] == "on"
      assert body["module"] == "Plugins.Notes.Extension"
      assert body["core_commit"] == Platform.BuildInfo.commit()
      assert is_binary(body["loaded_at"])
    end

    test "a status stored by an earlier boot is read back when this boot has none" do
      name = "earlier"
      loaded_at = ~U[2026-12-01 10:00:00.000000Z]

      body =
        Registry.encode(%{
          name: name,
          status: :on,
          module: Plugins.Earlier.Extension,
          version: "1.2.0",
          loaded_at: loaded_at,
          core_commit: "abc123",
          last_error: {"Failed to compile", "lib/x.ex:1: boom"}
        })

      assert {:ok, _} = Store.put("_core", "plugin_status", name, body)

      status = Registry.status(name)
      assert status.stored?
      assert status.status == :on
      assert status.module == nil
      assert status.version == "1.2.0"
      assert status.core_commit == "abc123"
      assert DateTime.compare(status.loaded_at, loaded_at) == :eq
      assert status.last_error == {"Failed to compile", "lib/x.ex:1: boom"}
      refute Enum.any?(Registry.statuses(), &(&1.name == name))
    end

    # Task 01a2445a stage 3: a peer takes the answering node's mark in
    # memory only; the answering node already stored the row everyone shares.
    test "a peer's mark of who changed a plugin is never stored", %{root: root} do
      assert {:ok, _} = load_notes(root, version: 1)

      assert {:ok, %{body: %{"last_changed_by" => nil}}} =
               Store.get("_core", "plugin_status", @plugin)

      by = %{"agent" => "An agent", "at" => "2026-12-04T10:00:00Z"}
      assert :ok = Loader.peer_mark_changed(@plugin, by)

      assert Registry.status(@plugin).last_changed_by == by
      assert {:ok, %{body: body}} = Store.get("_core", "plugin_status", @plugin)
      assert body["last_changed_by"] == nil

      # An unseen plugin gets neither a status nor a stored row.
      assert :not_seen = Loader.peer_mark_changed("store_unseen", by)
      assert {:error, :not_found} = Store.get("_core", "plugin_status", "store_unseen")
      assert Registry.status("store_unseen") == nil
    end

    test "a failed load keeps the stored last-good core commit and load time", %{root: root} do
      seed_v1(root, 1)
      good = Registry.status(@plugin)

      assert {:error, _, _} = load_notes(root, version: 2, step: ~s|raise "x"|)

      assert {:ok, %{body: body}} = Store.get("_core", "plugin_status", @plugin)
      assert body["status"] == "off"
      assert body["core_commit"] == good.core_commit
      assert body["loaded_at"] == DateTime.to_iso8601(good.loaded_at)
    end
  end

  # ── The migration ──────────────────────────────────────────────────────

  describe "the plugin_records migration" do
    test "creates the table with its columns and indexes, GIN on body included" do
      columns =
        Repo.query!(
          "SELECT column_name, data_type, is_nullable FROM information_schema.columns " <>
            "WHERE table_name = 'plugin_records'"
        ).rows
        |> Map.new(fn [name, type, nullable] -> {name, {type, nullable}} end)

      assert columns["plugin"] == {"text", "NO"}
      assert columns["collection"] == {"text", "NO"}
      assert columns["record_id"] == {"text", "NO"}
      assert columns["body"] == {"jsonb", "NO"}
      assert columns["schema_version"] == {"integer", "NO"}
      assert {"timestamp without time zone", "NO"} = columns["inserted_at"]
      assert {"timestamp without time zone", "NO"} = columns["updated_at"]

      defs =
        Repo.query!("SELECT indexdef FROM pg_indexes WHERE tablename = 'plugin_records'").rows
        |> List.flatten()

      assert Enum.any?(
               defs,
               &(&1 =~ "CREATE UNIQUE INDEX" and &1 =~ "(plugin, collection, record_id)")
             )

      assert Enum.any?(defs, &(&1 =~ ~r/CREATE INDEX .* \(plugin, collection\)$/))
      assert Enum.any?(defs, &(&1 =~ "USING gin (body)"))

      # No row-level security.
      assert [[false]] =
               Repo.query!("SELECT relrowsecurity FROM pg_class WHERE relname = 'plugin_records'").rows
    end

    test "is the only migration this task adds, and the only one creating plugin_records" do
      dir = Path.expand("../../../priv/repo/migrations", __DIR__)
      files = File.ls!(dir)

      added =
        Enum.filter(files, fn file ->
          case Integer.parse(file) do
            {v, "_" <> _} -> v > @last_main_migration and v <= 20_261_204_170_000
            _ -> false
          end
        end)

      assert added == [@migration]

      creating =
        for file <- files,
            String.ends_with?(file, ".exs"),
            File.read!(Path.join(dir, file)) =~ ~r/table\(:plugin_records/,
            do: file

      assert creating == [@migration]

      assert %{rows: [[1]]} =
               Repo.query!(
                 "SELECT count(*)::int FROM schema_migrations WHERE version = 20261204170000"
               )
    end
  end
end
