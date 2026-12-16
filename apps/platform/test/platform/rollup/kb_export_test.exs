defmodule Platform.Rollup.KBExportTest do
  @moduledoc """
  Task 01a23287 stage 4: `burrow-rollup-kb` v1 export. The archive
  untars, the manifest and every entry's frontmatter parse, the sources
  equal the stored sections, and the archive round-trips into an empty
  store with the same titles and sources.

  Mutant killed: refusing the export while the licence has lapsed fails
  "the export works lapsed, and with no link at all".

  `async: false`: the link state cache is node-wide.
  """

  use Platform.DataCase, async: false

  alias Platform.Repo
  alias Platform.Rollup.{Entries, Entry, EntrySection, Intake, KBExport, Link}
  alias Platform.Rollup.RollupFixtures

  @a "0b7f1c4e-0000-4000-8000-0000000000a1"
  @b "0b7f1c4e-0000-4000-8000-0000000000b1"

  @moduletag :tmp_dir

  setup do
    Link.reset_cache()
    on_exit(fn -> Link.reset_cache() end)
    :ok
  end

  defp seed!(opts \\ []) do
    RollupFixtures.parent!(
      [
        %{"install_id" => @a, "name" => "Location A", "base_url" => "http://loc-a.test"},
        %{"install_id" => @b, "name" => "Location B", "base_url" => "http://loc-b.test"}
      ],
      opts
    )

    {:ok, _} =
      Intake.ingest(
        @a,
        RollupFixtures.feed_body([
          RollupFixtures.feed_item("page", "pa",
            title: "Opening checklist",
            url: "http://loc-a.test/org_memory/pa"
          ),
          RollupFixtures.feed_item("journal_entry", "ja",
            title: "Journal, 2026-12-01",
            url: "http://loc-a.test/org_memory/ja"
          )
        ])
      )

    {:ok, _} =
      Intake.ingest(
        @b,
        RollupFixtures.feed_body([
          RollupFixtures.feed_item("page", "pb",
            title: "Opening checklist",
            url: "http://loc-b.test/org_memory/pb"
          )
        ])
      )

    Entries.apply_response(
      %{
        "curator_version" => "v1",
        "upserts" => [
          %{
            "key" => "opening-checklist",
            "title" => "Opening checklist",
            "sections" => [
              %{
                "source_item_ids" => ["pa"],
                "location_install_id" => @a,
                "body" => "Unlock the back door.\n\n## Not a location\n\nCount the float."
              },
              %{
                "source_item_ids" => ["pb"],
                "location_install_id" => @b,
                "body" => "Lights on, then the till."
              }
            ]
          },
          %{
            "key" => "journal-week",
            "title" => "Location A journal, week of 2026-11-30",
            "sections" => [
              %{
                "source_item_ids" => ["ja"],
                "location_install_id" => @a,
                "body" => "Monday: deliveries late."
              }
            ]
          }
        ],
        "deletes" => []
      },
      MapSet.new(),
      DateTime.utc_now()
    )
  end

  defp untar!(path) do
    {:ok, files} = :erl_tar.extract(String.to_charlist(path), [:memory, :compressed])
    Map.new(files, fn {name, bin} -> {List.to_string(name), bin} end)
  end

  defp frontmatter!(md) do
    ["", yaml, _body] = String.split(md, "---\n", parts: 3)
    {:ok, front} = YamlElixir.read_from_string(yaml)
    front
  end

  # {title, sources} for every stored entry, by title.
  defp stored do
    entries = Entries.list()
    sections = Entries.sections_by_entry(entries)

    entries
    |> Enum.map(fn e ->
      sources =
        Map.get(sections, e.id, [])
        |> Entries.sources(%{})
        |> Enum.map(
          &%{
            "location_name" => &1.location_name,
            "location_url" => &1.location_url,
            "item_url" => &1.item_url
          }
        )

      {e.title, sources}
    end)
    |> Enum.sort()
  end

  test "the archive untars; manifest and frontmatter parse; sources equal the stored sections", %{
    tmp_dir: dir
  } do
    seed!()
    path = Path.join(dir, "kb.tar.gz")
    assert {:ok, ^path} = KBExport.write(path)

    files = untar!(path)

    assert Map.keys(files) |> Enum.sort() == [
             "burrow-rollup-kb/entries/journal-week.md",
             "burrow-rollup-kb/entries/opening-checklist.md",
             "burrow-rollup-kb/manifest.json"
           ]

    manifest = Jason.decode!(files["burrow-rollup-kb/manifest.json"])
    assert manifest["format"] == "burrow-rollup-kb"
    assert manifest["version"] == 1
    assert Enum.map(manifest["locations"], & &1["name"]) == ["Location A", "Location B"]

    assert Enum.map(manifest["entries"], & &1["path"]) == [
             "entries/journal-week.md",
             "entries/opening-checklist.md"
           ]

    md = files["burrow-rollup-kb/entries/opening-checklist.md"]
    front = frontmatter!(md)
    assert front["title"] == "Opening checklist"
    assert front["curator_version"] == "v1"
    assert is_binary(front["as_of"])

    assert front["sources"] == [
             %{
               "location_name" => "Location A",
               "location_url" => "http://loc-a.test",
               "item_url" => "http://loc-a.test/org_memory/pa"
             },
             %{
               "location_name" => "Location B",
               "location_url" => "http://loc-b.test",
               "item_url" => "http://loc-b.test/org_memory/pb"
             }
           ]

    {"Opening checklist", stored_sources} =
      Enum.find(stored(), &(elem(&1, 0) == "Opening checklist"))

    assert front["sources"] == stored_sources

    assert md =~ "## Location A\n\nUnlock the back door."
    assert md =~ "## Location B\n\nLights on, then the till."
  end

  test "the export works lapsed, and with no link at all", %{tmp_dir: dir} do
    seed!(status: "lapsed")
    refute Link.licensed?()
    assert {:ok, _} = KBExport.write(Path.join(dir, "lapsed.tar.gz"))
    assert map_size(untar!(Path.join(dir, "lapsed.tar.gz"))) == 3

    {:ok, :cleared} = Link.apply_link(%{"rollup" => nil})
    assert Link.role() == :none
    assert {:ok, _} = KBExport.write(Path.join(dir, "none.tar.gz"))
    assert map_size(untar!(Path.join(dir, "none.tar.gz"))) == 3
  end

  test "the archive round-trips into an empty store with the same titles and sources", %{
    tmp_dir: dir
  } do
    seed!()
    before = stored()
    path = Path.join(dir, "kb.tar.gz")
    {:ok, _} = KBExport.write(path)

    Repo.delete_all(EntrySection)
    Repo.delete_all(Entry)
    {:ok, :cleared} = Link.apply_link(%{"rollup" => nil})
    assert stored() == []

    assert {:ok, 2} = KBExport.import_archive(path)
    assert stored() == before

    # The `##` line inside a body that names no location stays in the body.
    [section] =
      Repo.all(EntrySection)
      |> Enum.filter(&(&1.location_name == "Location A" and &1.body =~ "back door"))

    assert section.body =~ "## Not a location\n\nCount the float."

    # Importing again skips keys already present.
    assert {:ok, 0} = KBExport.import_archive(path)
  end

  test "keys are made safe as file names" do
    assert KBExport.safe_key("Opening Checklist/../x") == "opening-checklist-x"
    assert KBExport.safe_key("***") == "entry"
  end
end
