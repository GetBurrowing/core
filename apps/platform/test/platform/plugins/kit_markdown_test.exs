defmodule Platform.Plugins.KitMarkdownTest do
  @moduledoc """
  `Platform.Plugins.Kit.markdown/1` (task 01a24f2c stage 1, design canvas
  01a24f33 "States > Markdown block"): M2 empty renders nothing, M4 a wide
  table scrolls in its own focusable region, M5 headings move down by the
  page's heading level (opening and closing tags, real tags only), M6
  sanitising is chat's, and the two densities' root classes.
  """
  use ExUnit.Case, async: true

  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.LiveViewTest

  alias Platform.Chat.Canvas.Kinds.Markdown, as: MarkdownKind
  alias Platform.Plugins.Kit

  defp md(attrs), do: render_component(&Kit.markdown/1, attrs)

  # Earmark puts a newline inside a heading tag: `<h2>\nColonies</h2>`.
  defp heading?(html, level, text) do
    Regex.match?(~r/<h#{level}>\s*#{Regex.escape(text)}\s*<\/h#{level}>/, html)
  end

  defp root(html) do
    html |> LazyHTML.from_fragment() |> LazyHTML.query(".pk-markdown")
  end

  defp root_class(html) do
    [class] = html |> root() |> LazyHTML.attribute("class")
    class
  end

  describe "M2: empty or missing text renders nothing" do
    test "nil, empty and whitespace-only text render no element at all" do
      assert md(text: nil) == ""
      assert md(text: "") == ""
      assert md(text: "  \n\t ") == ""
      assert md(text: nil, density: :reading, id: "x", class: "outer") == ""
    end
  end

  describe "M5: headings move down by heading_level" do
    test "at the default an agent's # becomes h2 and ###### stays h6" do
      html = md(text: "# Colonies\n\n###### Smallest")
      assert heading?(html, 2, "Colonies")
      assert heading?(html, 6, "Smallest")
      refute html =~ "<h1"
      refute html =~ "<h7"
    end

    test "heading_level 2 makes # an h3" do
      html = md(text: "# Colonies", heading_level: 2)
      assert heading?(html, 3, "Colonies")
      refute html =~ "<h2"
    end

    test "the closing tag moves with the opening tag" do
      html = md(text: "## Frames", heading_level: 1)
      assert heading?(html, 3, "Frames")
      refute html =~ "</h2>"
    end

    test "a heading written as html is shifted too" do
      html = md(text: "<h1>Honey</h1>")
      assert heading?(html, 2, "Honey")
    end

    test "escaped heading text inside a code block is untouched" do
      html = md(text: "```\n<h1>not a heading</h1>\n```")
      assert html =~ "&lt;h1&gt;not a heading&lt;/h1&gt;"
      refute html =~ "&lt;h2&gt;"
      refute html =~ "<h2"
    end
  end

  describe "M4 and M6" do
    test "a script line is removed silently" do
      html = md(text: "Bees\n\n<script>window.stung = true</script>")
      refute html =~ "<script"
      refute html =~ "window.stung"
      assert html =~ "Bees"
    end

    test "a table is wrapped in a focusable, labelled scroll region" do
      html = md(text: "| Colony | Frames |\n|---|---|\n| North | 6 |")
      doc = LazyHTML.from_fragment(html)
      region = LazyHTML.query(doc, ".pk-scroll[tabindex='0'][role='region'][aria-label='Table']")
      assert Enum.count(region) == 1
      assert region |> LazyHTML.query("table") |> Enum.count() == 1
      assert doc |> LazyHTML.query("table") |> Enum.count() == 1
    end

    test "a code block is focusable, labelled, and keeps core's CodeBlock hook" do
      html = md(text: "```elixir\nIO.puts(:honey)\n```")
      doc = LazyHTML.from_fragment(html)

      assert doc
             |> LazyHTML.query("[phx-hook='CodeBlock'] pre[tabindex='0'][aria-label='Code']")
             |> Enum.count() == 1
    end
  end

  describe "densities and the root" do
    test ":compact (the default) carries core's chat markdown wrapper classes verbatim" do
      kind_html =
        render_component(&MarkdownKind.render/1, node: %{"props" => %{"content" => "x"}})

      [chat_classes] =
        kind_html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("div")
        |> Enum.take(1)
        |> Enum.flat_map(&LazyHTML.attribute(&1, "class"))
        |> Enum.map(&String.trim/1)

      assert chat_classes =~ "chat-markdown"
      class = root_class(md(text: "Honey"))
      assert class =~ chat_classes
      assert class =~ "pk-markdown"
      assert class =~ "pk-compact"
      refute class =~ "pk-reading"
    end

    test ":reading carries pk-reading and not the chat wrapper" do
      class = root_class(md(text: "Honey", density: :reading))
      assert class =~ "pk-markdown pk-reading"
      refute class =~ "chat-markdown"
      refute class =~ "pk-compact"
    end

    test "class lands on the root only, and id on the root" do
      html = md(text: "Honey\n\n| a |\n|---|\n| b |", class: "bees-outer", id: "bees-md")
      doc = LazyHTML.from_fragment(html)
      assert doc |> LazyHTML.query(".bees-outer") |> Enum.count() == 1
      assert doc |> LazyHTML.query(".pk-markdown.bees-outer#bees-md") |> Enum.count() == 1
    end

    test "the block has no frame of its own" do
      class = root_class(md(text: "Honey", density: :reading))
      refute class =~ "border"
      refute class =~ "bg-"
      refute class =~ "card"
    end

    test "renders through a HEEx call site" do
      assigns = %{}

      html =
        rendered_to_string(~H"""
        <Kit.markdown text="# Colonies" density={:reading} heading_level={2} />
        """)

      assert heading?(html, 3, "Colonies")
    end
  end
end
