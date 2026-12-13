defmodule PlatformWeb.CanvasRetiredEpisodeKindsLiveTest do
  @moduledoc """
  Task 01a22de1 stage 5 removed the episode board's canvas kinds
  (`production_rail`, `needs_you`, `run_sheet`) from core. Canvases already
  stored with those nodes must still open and export: the page renders each
  through `Platform.Chat.Canvas.Renderer`'s fallback, and
  `Platform.Chat.Canvas.MarkdownExporter` writes an unknown-kind marker. The
  rest of the document is unaffected.

  The stored document is written straight to the row, because
  `Chat.create_canvas/1` now refuses an unregistered kind, exactly as it
  would for a document an install saved before the upgrade.
  """

  use PlatformWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest
  import Platform.ExternalUserFixtures

  alias Platform.Chat
  alias Platform.Chat.Canvas
  alias Platform.Chat.Canvas.{Kinds, MarkdownExporter}
  alias Platform.Repo
  alias Platform.Tenancy

  @stored %{
    "version" => 1,
    "revision" => 3,
    "root" => %{
      "id" => "root",
      "type" => "stack",
      "props" => %{},
      "children" => [
        %{
          "id" => "rail",
          "type" => "production_rail",
          "props" => %{"number" => 14, "title" => "Stored episode", "stage" => "run_sheet"},
          "children" => []
        },
        %{
          "id" => "sheet",
          "type" => "run_sheet",
          "props" => %{
            "segments" => [
              %{"id" => "a", "starts_at_s" => 0, "ends_at_s" => 270, "name" => "Cold open"}
            ]
          },
          "children" => []
        },
        %{
          "id" => "note",
          "type" => "markdown",
          "props" => %{"content" => "Kept prose survives."},
          "children" => []
        }
      ]
    }
  }

  setup %{conn: conn} do
    org = Tenancy.get_org_by_slug!("globex")
    space = channel!(%{org_id: org.id, name: "Retired kinds"})
    user = create_user!()
    participant = add_user!(space.id, user.id)

    {:ok, canvas} =
      Chat.create_canvas(%{
        "space_id" => space.id,
        "created_by" => participant.id,
        "title" => "Stored board"
      })

    {1, _} =
      Repo.update_all(from(c in Canvas, where: c.id == ^canvas.id), set: [document: @stored])

    %{conn: login(conn, user.id), canvas: Repo.reload!(canvas)}
  end

  test "the three kinds are no longer registered" do
    for kind <- ~w(production_rail needs_you run_sheet), do: refute(Kinds.kind?(kind))
  end

  test "a stored run_sheet node still renders, through the fallback", %{
    conn: conn,
    canvas: canvas
  } do
    {:ok, _view, html} = live(conn, ~p"/canvases/#{canvas.id}")

    assert html =~ "[unknown node type: run_sheet]"
    assert html =~ "[unknown node type: production_rail]"
    assert html =~ "Kept prose survives."
  end

  test "a stored run_sheet node still exports", %{canvas: canvas} do
    assert {:ok, markdown} = MarkdownExporter.export_markdown(canvas)

    assert markdown =~ "<!-- unknown-kind: run_sheet -->"
    assert markdown =~ "<!-- unknown-kind: production_rail -->"
    assert markdown =~ "Kept prose survives."
  end
end
