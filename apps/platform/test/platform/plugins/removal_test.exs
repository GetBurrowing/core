defmodule Platform.Plugins.RemovalTest do
  @moduledoc """
  `Platform.Plugins.Removal` (task 01a246e2 stage 1): switching a plugin off
  archives its background spaces and never deletes them.

  Mutation probes this file is built to kill:

    * M5 - changing `Removal.removed/1` to `Repo.delete_all`: "archives,
      never deletes" goes red (the rows are gone).
    * removing the `Removal.on_unload/1` call from `Loader.unload/1`: "unload
      archives the plugin's spaces" goes red.
  """
  use Platform.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Platform.Chat.Space
  alias Platform.Plugins.{Loader, Removal, Spaces}
  alias Platform.Repo

  defp mint!(plugin, keys) do
    for key <- keys do
      {:ok, space} = Spaces.get_or_create(plugin, key)
      space
    end
  end

  test "archives, never deletes: every live space of the plugin keeps its row with archived_at set" do
    spaces = mint!("summaries", ~w(doc-a doc-b doc-c))
    [other] = mint!("digests", ~w(doc-a))
    {:ok, _} = Spaces.post(hd(spaces), "Summarise this doc")

    assert Removal.removed("summaries") == 3

    for space <- spaces do
      assert %Space{archived_at: %DateTime{}} = Repo.get(Space, space.id)
    end

    assert %Space{archived_at: nil} = Repo.get(Space, other.id)
    assert [_] = Spaces.messages(Repo.get(Space, hd(spaces).id))
  end

  test "idempotent: a second removal (another node's unload) archives nothing" do
    mint!("summaries", ~w(doc-a doc-b))
    assert Removal.removed("summaries") == 2
    assert Removal.removed("summaries") == 0
    assert Removal.removed("never_had_any") == 0
  end

  test "an already archived space is not counted or re-stamped" do
    mint!("summaries", ~w(doc-a doc-b))
    {:ok, %Space{archived_at: first_stamp}} = Spaces.archive("summaries", "doc-a")

    assert Removal.removed("summaries") == 1
    assert Spaces.get("summaries", "doc-a").archived_at == first_stamp
  end

  test "get_or_create after removal revives the same space" do
    [space] = mint!("summaries", ~w(doc-a))
    assert Removal.removed("summaries") == 1
    assert {:ok, revived} = Spaces.get_or_create("summaries", "doc-a")
    assert revived.id == space.id
    assert revived.archived_at == nil
  end

  test "unload archives the plugin's spaces" do
    mint!("summaries", ~w(doc-a doc-b))
    assert :ok = Loader.unload("summaries")

    assert Repo.one(
             from(s in Space,
               where: s.owner == "plugin:summaries" and is_nil(s.archived_at),
               select: count(s.id)
             )
           ) == 0

    assert Repo.one(from(s in Space, where: s.owner == "plugin:summaries", select: count(s.id))) ==
             2
  end

  test "on_unload ignores a name that is not a plugin folder name" do
    assert Removal.on_unload("Not A Name") == 0
    assert Removal.on_unload(nil) == 0
  end
end
