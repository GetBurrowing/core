defmodule Platform.Rollup.ToolHandlersTest do
  @moduledoc """
  Task 01a23287 stage 4: `rollup_search` is on the tool surface ONLY when
  this install is rollup headquarters: absent for a never-linked install
  and for a location, present for headquarters, and refused by the handler
  for anyone who reaches it without the listing.

  Mutant killed: listing `rollup_search` unconditionally fails "a
  never-linked install lists it nowhere" and "a location lists it
  nowhere".

  `async: false`: the link state cache is node-wide.
  """

  use Platform.DataCase, async: false

  alias Platform.Federation.ToolSurface
  alias Platform.Rollup.{Entries, Intake, Link}
  alias Platform.Rollup.RollupFixtures

  @tool "rollup_search"
  @child "0b7f1c4e-0000-4000-8000-0000000000f1"

  setup do
    Link.reset_cache()
    on_exit(fn -> Link.reset_cache() end)
    :ok
  end

  defp names(tools), do: Enum.map(tools, & &1.name)

  defp listed? do
    @tool in names(ToolSurface.tool_definitions()) or
      @tool in names(ToolSurface.list_tools(["memory"]))
  end

  test "a never-linked install lists it nowhere and the handler refuses" do
    assert Link.role() == :none
    refute listed?()

    assert {:error, %{code: :not_available}} =
             ToolSurface.execute(@tool, %{"query" => "anything"}, %{})

    # The name stays reserved whatever the role.
    assert @tool in ToolSurface.reserved_tool_names()
  end

  test "a location lists it nowhere" do
    {:ok, _} =
      Link.apply_link(%{
        "rollup" => %{
          "role" => "child",
          "status" => "linked",
          "counterpart_name" => "Headquarters",
          "hq" => %{"feed_url" => "http://hq.test/api/rollup/v1/feed", "token" => nil}
        }
      })

    assert Link.role() == :child
    refute listed?()
    assert {:error, %{code: :not_available}} = ToolSurface.execute(@tool, %{"query" => "x"}, %{})
  end

  test "headquarters lists it in the memory bundle only, and it answers with sources and coverage" do
    RollupFixtures.parent!([
      %{"install_id" => @child, "name" => "Location F", "base_url" => "http://loc-f.test"}
    ])

    {:ok, _} =
      Intake.ingest(
        @child,
        RollupFixtures.feed_body([
          RollupFixtures.feed_item("page", "f1",
            title: "Opening checklist",
            url: "http://loc-f.test/org_memory/f1"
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
                "source_item_ids" => ["f1"],
                "location_install_id" => @child,
                "body" => "Count the float."
              }
            ]
          }
        ],
        "deletes" => []
      },
      MapSet.new(),
      DateTime.utc_now()
    )

    assert listed?()
    assert @tool in names(ToolSurface.list_tools(["memory"]))
    refute @tool in names(ToolSurface.list_tools(["canvas", "task"]))

    [definition] = Enum.filter(ToolSurface.tool_definitions(), &(&1.name == @tool))
    assert definition.bundle == "memory"
    assert definition.description =~ "Sources: "
    assert definition.description =~ "coverage_line"

    assert {:ok, result} = ToolSurface.execute(@tool, %{"query" => "float"}, %{})
    assert result.total == 1
    assert result.has_more == false
    assert result.coverage_line == "From all 1 locations."

    assert [%{kind: "entry", title: "Opening checklist", sources: [source]}] = result.hits

    assert source == %{
             location_name: "Location F",
             location_url: "http://loc-f.test",
             item_url: "http://loc-f.test/org_memory/f1"
           }

    assert {:error, %{code: :invalid_args}} = ToolSurface.execute(@tool, %{"query" => " "}, %{})
  end

  test "it has a grantable permission" do
    assert Platform.Access.ToolPermissions.for_tool(@tool) == "memory.read"
  end
end
