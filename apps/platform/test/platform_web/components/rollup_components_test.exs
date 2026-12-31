defmodule PlatformWeb.Components.RollupComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias PlatformWeb.Components.RollupComponents

  test "a source is a link when its address is a web address or a path" do
    sources = [
      %{name: "North", href: "/rollup/sources/1?from=a"},
      %{name: "South", href: "https://example.com/chat/x"},
      %{name: "East", href: "Data:text/plain,x"}
    ]

    doc =
      LazyHTML.from_fragment(render_component(&RollupComponents.source_links/1, sources: sources))

    links = LazyHTML.query(doc, "a[data-role=source-link]")

    assert LazyHTML.attribute(links, "href") == [
             "/rollup/sources/1?from=a",
             "https://example.com/chat/x"
           ]

    assert doc |> LazyHTML.query("[data-role=source-name]") |> LazyHTML.text() == "East"
    assert LazyHTML.text(doc) =~ ~r/North\s*,\s*South\s*,\s*East/
  end
end
