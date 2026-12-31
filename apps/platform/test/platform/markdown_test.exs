defmodule Platform.MarkdownTest do
  @moduledoc """
  `Platform.Markdown` and every surface that shows Markdown through it.

  The surfaces are rendered with the same table of sources, and the result is
  read back with LazyHTML (an HTML5 parser), so an assertion is about the
  elements a browser would build and not about the string.
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Platform.Chat.Canvas.Kinds.Markdown, as: MarkdownKind
  alias Platform.Chat.ContentRenderer
  alias Platform.Chat.LinkTargets
  alias Platform.Markdown
  alias PlatformWeb.Components.ChatLinkCard
  alias PlatformWeb.OrgMemoryLive.MarkdownRenderer

  @call "window.__hit=1"
  @card "https://example.com/card"
  @chip "https://example.com/a/chip-page"
  @clip "/chat/attachments/01a2cd03-6ffc-7001-b835-c9fc292e344c"
  @tags ~w(
    a abbr address article aside audio b bdi bdo blockquote br caption center
    cite code col colgroup dd del details dfn div dl dt em figcaption figure
    footer h1 h2 h3 h4 h5 h6 header hr i img ins kbd li main mark nav ol p pre
    q rp rt ruby s samp section small source span strike strong sub summary sup
    table tbody td tfoot th thead time tr tt u ul var video wbr
  )
  @chip_attributes ~w(type id data-role data-site data-viewer-open phx-click
    phx-value-message_id phx-value-card aria-label class)
  @url_attributes ~w(href src poster action formaction background cite data srcset xlink:href)

  # ── Surfaces ────────────────────────────────────────────────────────

  defp surfaces do
    chips =
      ChatLinkCard.chips("m1", for(url <- [@chip, own("/tasks/chip")], do: chip_card(url)))

    cards = [cards: [@card, own("/tasks/card"), @clip]]

    [
      tree: &(&1 |> Markdown.to_tree() |> Markdown.to_html()),
      message: &safe(ContentRenderer.render_message(&1)),
      message_keep: &safe(ContentRenderer.render_message(&1, headings: :keep)),
      message_cards: &safe(ContentRenderer.render_message(&1, cards)),
      message_chips: &safe(ContentRenderer.render_message(&1, [chips: chips] ++ cards)),
      sanitized: &ContentRenderer.sanitized_html/1,
      canvas_node:
        &render_component(fn a -> MarkdownKind.render(a) end,
          node: %{"props" => %{"content" => &1}}
        ),
      plugin_kit: &render_component(fn a -> Platform.Plugins.Kit.markdown(a) end, text: &1),
      file_preview: &safe(PlatformWeb.FilesLive.render_markdown_text(&1)),
      memory: &MarkdownRenderer.render(&1, %{}),
      memory_linked: fn content ->
        lookup =
          for link <- Platform.Org.Wiki.parse_wikilinks(content), into: %{} do
            {link.target_path, ~s(org/x"onclick="#{@call}.md)}
          end

        MarkdownRenderer.render(content, lookup)
      end
    ]
  end

  # What `Platform.Chat.LinkCards` gives the timeline for a link in a sentence.
  defp chip_card(url) do
    %{
      kind: :link,
      url: url,
      bare_line?: false,
      display: :chip,
      preview: Platform.Chat.LinkSites.describe(url)
    }
  end

  # This install's address, as its own links are written.
  defp own(path) do
    uri = PlatformWeb.Endpoint.struct_url()
    "#{uri.scheme}://#{uri.host}:#{uri.port}#{path}"
  end

  defp safe(rendered), do: Phoenix.HTML.safe_to_string(rendered)

  # ── Reading a result ────────────────────────────────────────────────

  # Everything in `html` that is not on the list, as short strings.
  defp findings(html), do: html |> LazyHTML.from_fragment() |> LazyHTML.to_tree() |> walk()

  defp walk(nodes), do: Enum.flat_map(nodes, &node_findings/1)

  defp node_findings({:comment, _}), do: ["comment"]
  defp node_findings(text) when is_binary(text), do: []

  # A chip is a component of ours. Its id and values are checked, not listed.
  defp node_findings({"button", attrs, children}) do
    expected = [
      {"type", "button"},
      {"data-role", "link-chip"},
      {"phx-click", "viewer_open"},
      {"phx-value-message_id", "m1"}
    ]

    names = Enum.map(attrs, &elem(&1, 0))

    if expected -- attrs == [] and names -- @chip_attributes == [],
      do: Enum.flat_map(children, &chip_findings/1),
      else: ["button"]
  end

  defp node_findings({tag, attrs, children}) do
    tag_finding = if tag in @tags, do: [], else: [tag]
    tag_finding ++ Enum.flat_map(attrs, &attribute_findings(tag, &1)) ++ walk(children)
  end

  defp chip_findings({tag, attrs, children}) when tag in ~w(span svg path g) do
    handlers = for {name, _} <- attrs, String.starts_with?(name, ["on", "phx-"]), do: name
    handlers ++ Enum.flat_map(children, &chip_findings/1)
  end

  defp chip_findings(node), do: node_findings(node)

  defp attribute_findings(tag, {name, value}) do
    cond do
      String.starts_with?(name, "on") -> ["#{tag}@#{name}"]
      name == "phx-hook" and value == "CodeBlock" -> []
      String.starts_with?(name, "phx-") -> ["#{tag}@#{name}"]
      name == "style" and value not in alignments() -> ["#{tag}@style"]
      name in @url_attributes and not plain_url?(value) -> ["#{tag}@#{name}=#{value}"]
      true -> []
    end
  end

  defp alignments, do: for(side <- ~w(left right center), do: "text-align: #{side};")

  # Reads a URL the way a browser does before it looks for the scheme.
  defp plain_url?(value) do
    url = value |> String.replace(~r/[\x00-\x20\x7f]/, "") |> String.downcase()

    case Regex.run(~r/\A([^:\/?#\\]*):/, url) do
      nil ->
        true

      [_, scheme] ->
        scheme in ~w(http https mailto tel sms) or String.starts_with?(url, "#blocked:")
    end
  end

  defp assert_listed_only(sources) do
    found =
      for {surface, render} <- surfaces(),
          source <- sources,
          found = source |> render.() |> findings(),
          found != [],
          do: {surface, source, found}

    assert found == []
  end

  # Each source on its own and inside the constructs that can hold it.
  defp placed(source) do
    line = String.replace(source, "\n", " ")

    [
      source,
      "text #{source} text",
      "- #{line}\n  - #{line}",
      "1. #{line}",
      "> #{line}",
      "# #{line}",
      "**#{line}** _#{line}_ ~~#{line}~~",
      "| A | #{line} |\n|:--|--:|\n| #{line} | B |",
      "`#{line}`",
      "```\n#{source}\n```",
      "hey @[#{line}] and @#{line}",
      "[[#{line}]] and [[page|#{line}]] and [[page]]",
      "![a](x '[[page|#{line}]]')",
      "[#{line}](https://example.com/card)",
      "<details>\n<summary>#{line}</summary>\n#{source}\n</details>",
      "<div>\n#{source}",
      "<p title='#{line}'>#{line}</p>"
    ]
  end

  describe "the reader used by these tests" do
    test "reports what it is meant to report" do
      for {html, expected} <- [
            {~s(<img src="x"onerror="#{@call}">), ["img@onerror"]},
            {~s(<img src="x"/onerror="#{@call}">), ["img@onerror"]},
            {~s(<p title="x"\nonclick="#{@call}">a</p>), ["p@onclick"]},
            {~s(<p phx-click="save">a</p>), ["p@phx-click"]},
            {~s(<script>#{@call}</script>), ["script"]},
            {~s(<a href="java&#10;script:#{@call}">a</a>), ["a@href=java\nscript:#{@call}"]},
            {~s(<a href="data:text/html,x">a</a>), ["a@href=data:text/html,x"]},
            {~s(<p style="position:fixed">a</p>), ["p@style"]}
          ] do
        assert findings(html) == expected
      end

      assert findings(~s(<p title="a &quot;onclick=&quot;b">a</p>)) == []
    end
  end

  describe "every surface writes listed elements, attributes and URLs only" do
    test "a quote in a value stays in the value" do
      for separator <- ["", " ", "/", "\t", "\n", " / "] do
        out = ~s(x"#{separator}onerror="#{@call})
        single = ~s(x'#{separator}onerror='#{@call})

        ([
           ~s{[a](https://example.com/#{out})},
           ~s{[a](https://example.com/#{single})},
           ~s{[a](<https://example.com/#{out}>)},
           ~s{[a](/tasks/#{out})},
           ~s{[a](https://example.com/card '#{out}')},
           ~s{[a](https://example.com "#{single}")},
           ~s{![a](x '#{out}')},
           ~s{![a](#{out})},
           ~s{![#{out}](x)},
           ~s{<https://example.com/#{out}>},
           ~s{https://example.com/#{out}},
           ~s{[a][r]\n\n[r]: https://example.com/#{out}},
           ~s{[a][r]\n\n[r]: https://example.com '#{out}'},
           ~s<para\n{: title='#{out}'}>,
           ~s<**a**{: title='#{out}'}>,
           ~s<[a](https://example.com){: title='#{out}'}>,
           ~s<[a](https://example.com){: href='#{out}'}>,
           ~s<# head\n{: title='#{out}'}>,
           ~s<- item\n{: title='#{out}'}>,
           ~s<| a |\n|---|\n| b |\n{: title='#{out}'}>,
           ~s{```#{String.replace(out, ~r/\s/, "")}\ncode\n```},
           ~s<```elixir\ncode\n```\n{: title='#{out}'}>,
           ~s{<div title='#{out}'>a</div>},
           ~s{<div>\n<p title='#{out}'>a</p>\n</div>}
         ] ++ placed(~s{![a](x '#{out}')}) ++ placed(~s{[a](https://example.com '#{out}')}))
        |> assert_listed_only()
      end
    end

    test "attributes that are not on the list are dropped" do
      for attribute <- [
            ~s(onmouseover="#{@call}"),
            ~s(ONCLICK='#{@call}'),
            ~s(onfocus=#{@call} autofocus tabindex=1),
            ~s(phx-click="delete" phx-hook="Other"),
            ~s(phx-mounted='[["exec",{"attr":"x"}]]'),
            ~s(style="position:fixed;inset:0"),
            ~s(style="background:url(javascript:#{@call}\)"),
            ~s(srcdoc="<script>#{@call}</script>"),
            ~s(formaction="javascript:#{@call}")
          ] do
        ([
           ~s(para\n{: #{attribute}}),
           ~s(**a**{: #{attribute}}),
           ~s(![a](x\){: #{attribute}}),
           ~s([a](https://example.com\){: #{attribute}})
         ] ++
           placed(~s(<div #{attribute}>a</div>)) ++
           placed(~s(<img src="x" #{attribute}>)) ++
           placed(~s(<a href="/x" #{attribute}>a</a>)))
        |> assert_listed_only()
      end

      html = Markdown.to_html(Markdown.to_tree(~s(<p id="flash" name="x" class="fixed">a</p>)))
      assert html == ~s(<p>a</p>\n)
    end

    test "tags that are not on the list are dropped" do
      [
        ~s(<script>#{@call}</script>),
        ~s(<SCRIPT SRC="//example.com/x.js"></SCRIPT>),
        ~s(<script\n>#{@call}</script\n>),
        ~s(<scr<script>ipt>#{@call}</scr</script>ipt>),
        ~s(<img src="x" onerror="#{@call}">),
        ~s(<img src=x onerror=#{@call}//),
        ~s(<img src="x"\nonerror="#{@call}"\n>),
        ~s(<svg onload="#{@call}"><script>#{@call}</script></svg>),
        ~s(<svg>\n<a xlink:href="javascript:#{@call}"><text>a</text></a>\n</svg>),
        ~s(<math><mtext><style><img src=x onerror=#{@call}></style></mtext></math>),
        ~s(<iframe src="javascript:#{@call}"></iframe>),
        ~s(<iframe srcdoc="&lt;script&gt;#{@call}&lt;/script&gt;"></iframe>),
        ~s(<form action="javascript:#{@call}"><button>go</button></form>),
        ~s(<button formaction="javascript:#{@call}">go</button>),
        ~s(<input autofocus onfocus="#{@call}">),
        ~s(<style>@import "//example.com/x.css";</style>),
        ~s(<link rel="stylesheet" href="//example.com/x.css">),
        ~s(<base href="//example.com/">),
        ~s(<meta http-equiv="refresh" content="0;url=javascript:#{@call}">),
        ~s(<object data="javascript:#{@call}"></object>),
        ~s(<embed src="javascript:#{@call}">),
        ~s(<template><img src=x onerror=#{@call}></template>),
        ~s(<noscript><p title="</noscript><img src=x onerror=#{@call}>">),
        ~s(<textarea><img src=x onerror=#{@call}></textarea>),
        ~s(<title><img src=x onerror=#{@call}></title>),
        ~s(<xmp><img src=x onerror=#{@call}></xmp>),
        ~s(<x-y onclick="#{@call}">a</x-y>),
        ~s(<marquee onstart="#{@call}">a</marquee>),
        ~s(<video src="x" onerror="#{@call}"><source src="x" onerror="#{@call}"></video>),
        ~s(<audio src="javascript:#{@call}" autoplay></audio>),
        ~s(<video poster="javascript:#{@call}"></video>),
        ~s(<!-- a --><img src=x onerror=#{@call}> -->),
        ~s(<!--\n--><img src=x onerror=#{@call}>\n-->),
        ~s(<!doctype html><img src=x onerror=#{@call}>),
        ~s(<?xml version="1.0"?><img src=x onerror=#{@call}>),
        ~s(<div>\n<div>\n<b><i>\n<img src=x onerror=#{@call}>\n</div>),
        ~s(<div>\n</p></li></table><img src=x onerror=#{@call}><p title="),
        ~s(<div>\n</floki><img src=x onerror=#{@call}>\n</div>),
        ~s(<table><td><script>#{@call}</script>),
        ~s(<pre><code><script>#{@call}</script></code></pre>),
        ~s(<div>\n&lt;script&gt;#{@call}&lt;/script&gt;\n</div>),
        ~s(<div>\n&#x3c;img src=x onerror=#{@call}&#x3e;\n</div>),
        ~s(&#x3c;img src=x onerror=#{@call}&#x3e;)
      ]
      |> Enum.flat_map(&placed/1)
      |> assert_listed_only()
    end

    test "URLs with a scheme that is not on the list are blocked" do
      for url <- [
            "javascript:#{@call}",
            "JaVaScRiPt:#{@call}",
            "java\tscript:#{@call}",
            "java&#9;script:#{@call}",
            "java&#x0A;script:#{@call}",
            "java&NewLine;script:#{@call}",
            "java&Tab;script:#{@call}",
            "&#106;avascript:#{@call}",
            "&#106avascript:#{@call}",
            "&#x6A;avascript:#{@call}",
            "&#x000006A;avascript:#{@call}",
            "javascript&colon;#{@call}",
            "javascript&#58;#{@call}",
            "javascript&#x3a;#{@call}",
            "&#1;javascript:#{@call}",
            "\u0001javascript:#{@call}",
            " javascript:#{@call}",
            "&amp;#106;avascript:#{@call}",
            "vbscript:#{@call}",
            "data:text/html,<script>#{@call}</script>",
            "data:text/html;base64,PHNjcmlwdD4=",
            "DATA:image/svg+xml,<svg onload=#{@call}>",
            "blob:https://example.com/x",
            "file:///etc/hosts",
            "view-source:javascript:#{@call}"
          ] do
        ([
           "<#{url}>",
           "[a](<#{url}>)",
           "[a][r]\n\n[r]: #{url}",
           "[a](https://example.com){: href='#{url}'}",
           ~s(<video src="#{url}" poster="#{url}"></video>)
         ] ++
           placed("[a](#{url})") ++
           placed("![a](#{url})") ++
           placed(~s(<a href="#{url}">a</a>)) ++
           placed(~s(<img src="#{url}">)))
        |> assert_listed_only()
      end
    end

    test "a memory page writes a blocked URL as an inert link" do
      html = MarkdownRenderer.render("[a](javascript:#{@call})")
      assert [{"p", [], ["\n", {"a", [{"href", "#blocked:"}], ["a"]}]}, "\n"] = tree(html)
    end

    test "a wikilink token in an attribute value stays text" do
      html = MarkdownRenderer.render("![a](x '[[page|label]]')", %{"page" => "org/page.md"})
      assert html =~ ~s(title="[[page|label]]")
      refute html =~ "wikilink"
    end

    test "a resolved wikilink path is escaped" do
      html = MarkdownRenderer.render("[[page]]", %{"page" => ~s(org/a"b.md)})
      assert html =~ ~s(<a href="/org_memory/org/a&quot;b.md" class="wikilink">page</a>)
    end
  end

  describe "two or more elements in one paragraph" do
    # Values that hold what the renderers themselves look for or write.
    defp marks do
      [
        " href=",
        " href=x",
        " data-in-app-link=",
        " data-in-app-link=path href=",
        " class=",
        "&quot; href=&quot;",
        "</a>",
        "</a><a href=",
        "<p>",
        "</p>",
        "<br>",
        "<br>\n",
        "<pre>",
        "<table>",
        "</table>",
        "<h1>",
        " @[here] ",
        " @[",
        "] ",
        " @word ",
        " a@example.com ",
        " [[page]] ",
        " [[page|",
        " &#x22; ",
        " &#34;&gt; ",
        @card,
        @chip,
        @clip
      ]
    end

    defp pairs do
      for mark <- marks(),
          url <- [
            own("/tasks/x"),
            "/tasks/x",
            own("/tasks/chip"),
            own("/tasks/card"),
            @chip,
            @card
          ],
          handler <- [
            " onmouseover=#{@call} ",
            " x onmouseover=#{@call} title=",
            "onclick=#{@call}"
          ] do
        """
        [a](#{url} 'x#{mark}')#{handler}[b](#{url}?b=1 'y#{mark}')#{handler}![c](z 'w#{mark}') [d](/chat/d 'v')
        #{url}
        [e](#{url} 'u#{mark}')
        """
      end
    end

    test "a value that ends like the start of an attribute stays a value" do
      source = "[a](/tasks/a 'x href=') onmouseover=#{@call} [b](/tasks/b 'y')"
      html = safe(ContentRenderer.render_message(source, []))

      assert findings(html) == []
      assert attribute(html, "a", "href") == ["/tasks/a", "/tasks/b"]
      assert attribute(html, "a", "title") == ["x href=", "y"]
      assert text(html, "p") == "a onmouseover=#{@call} b"
    end

    test "every surface keeps values and texts apart" do
      sources = pairs()
      assert_listed_only(sources)
      assert_listed_only(Enum.map(sources, &("- " <> String.replace(&1, "\n", "\n  "))))
      assert_listed_only(Enum.map(sources, &"<p>\n#{&1}\n</p>"))
    end

    test "cards, chips and own links in one paragraph each keep their part" do
      other = "https://example.com/b/other-page"
      chips = ChatLinkCard.chips("m1", for(url <- [@chip, other], do: chip_card(url)))

      source = """
      see [one](#{@chip}) and [t@[wo]](#{other} 'x href=') and #{own("/tasks/c")}
      #{@card}
      then [d](#{own("/tasks/d?q='1'&r=2")} 'y href=')
      #{@clip}
      """

      html = safe(ContentRenderer.render_message(source, chips: chips, cards: [@card, @clip]))

      assert findings(html) == []
      assert labels(html, "[data-role=link-chip-label]") == ["one", "t@wo"]
      assert attribute(html, "a", "href") == ["/tasks/c", "/tasks/d?q='1'&r=2"]
      assert attribute(html, "a", "data-in-app-link") == ["path", "path"]
      assert count(html, "p br") == 1
      refute html =~ @card
      refute html =~ @clip
    end

    test "a line a card replaces goes from inside bold text too" do
      html = safe(ContentRenderer.render_message("**a\n#{@card}\nb**", cards: [@card]))
      refute html =~ @card
      assert text(html, "p > strong") =~ ~r/\Aa\s+b\z/

      html = safe(ContentRenderer.render_message("see **#{@card}** now", cards: [@card]))
      assert attribute(html, "strong a", "href") == [@card]
    end
  end

  describe "ordinary content" do
    test "keeps headings, emphasis, breaks, quotes and rules" do
      html = memory("# One\n\n## Two\n\na **b** _c_ ~~d~~\ne\n\n> f\n\n---\n")

      for {selector, text} <- [
            {"h1", "One"},
            {"h2", "Two"},
            {"p strong", "b"},
            {"p em", "c"},
            {"p del", "d"},
            {"blockquote p", "f"}
          ] do
        assert text(html, selector) == text
      end

      assert count(html, "p br") == 1
      assert count(html, "hr.thin") == 1
    end

    test "keeps nested lists and a list's first number" do
      html = memory("3. a\n4. b\n\n- c\n  - d\n")
      assert count(html, "ol[start='3'] > li") == 2
      assert text(html, "ul ul > li") == "d"
    end

    test "keeps tables and column alignment" do
      html = memory("| A | B | C |\n|:--|--:|:-:|\n| 1 | 2 | 3 |\n")
      assert count(html, "table thead tr th") == 3
      assert text(html, "tbody td[style='text-align: right;']") == "2"
      assert text(html, "tbody td[style='text-align: center;']") == "3"
    end

    test "keeps code as written, with its language" do
      html = memory("```elixir\n~s(<b a=\"1\">) && 'x'\n  y\n```\n\nand `<i>`")
      assert text(html, "pre > code.elixir.language-elixir") == "~s(<b a=\"1\">) && 'x'\n  y"
      assert text(html, "p > code.inline") == "<i>"

      chat = safe(ContentRenderer.render_message("```c++\nint x;\n```"))

      assert count(chat, ".code-block-wrapper[phx-hook='CodeBlock'][data-language='c'] > pre") ==
               1
    end

    test "keeps links, their titles and their addresses" do
      url = "https://example.com/a?b=1&c=2#d"

      for {source, expected} <- [
            {"[x](#{url} \"it's a \"\"title\")", url},
            {"[x](#{url})", url},
            {"<#{url}>", url},
            {"see #{url}", url},
            {"[x](https://example.com/?a=1&amp;b=2)", "https://example.com/?a=1&b=2"},
            {"[x](../page.md#part)", "../page.md#part"},
            {"[x](#part)", "#part"},
            {"[x](?tab=2)", "?tab=2"},
            {"[x](/a:b)", "/a:b"},
            {"[x](//example.com/a)", "//example.com/a"},
            {"[x](mailto:team@example.com)", "mailto:team@example.com"},
            {"[x](tel:+1-555-0100)", "tel:+1-555-0100"},
            {"[x](SMS:+15550100?body=on%20my%20way)", "SMS:+15550100?body=on%20my%20way"},
            {"[x](HTTPS://example.com)", "HTTPS://example.com"}
          ] do
        assert source |> memory() |> attribute("a", "href") == [expected]
      end

      html = memory(~s{[x](https://example.com "R&D's caf&eacute;")})
      assert attribute(html, "a", "title") == ["R&D's café"]
    end

    test "phone and message links work in both renderers, and only as links" do
      for url <- ["tel:+15550100", "sms:+15550100"] do
        source = "[call](#{url}) ![a](#{url})"
        chat = safe(ContentRenderer.render_message(source))

        for html <- [chat, memory(source)] do
          assert attribute(html, "a", "href") == [url]
          assert attribute(html, "img", "src") == []
        end
      end
    end

    test "an in-app path with a quote in it is escaped once" do
      html = safe(ContentRenderer.render_message("[x](/chat/a?q='b'&c=1)"))
      assert attribute(html, "a", "href") == ["/chat/a?q='b'&c=1"]
      assert attribute(html, "a", "data-in-app-link") == ["path"]
    end

    test "keeps images" do
      html = memory("![an \"alt\" & more](https://example.com/a.png \"Title\")")
      assert attribute(html, "img", "src") == ["https://example.com/a.png"]
      assert attribute(html, "img", "alt") == [~s(an "alt" & more)]
      assert attribute(html, "img", "title") == ["Title"]
    end

    test "shows characters and references in a text as before" do
      assert text(memory("a < b && c > d &copy; &#x27;q&#x27;"), "p") ==
               "a < b && c > d &copy; 'q'"
    end

    test "keeps the raw HTML that is on the list" do
      html =
        memory("""
        <details open>
        <summary>More <kbd>Ctrl</kbd></summary>
        one<br>two <a href="/x" title="t">link</a>
        <img src="/a.png" alt="a" width="50%" height="20">
        </details>
        """)

      assert count(html, "details[open] > summary > kbd") == 1
      assert count(html, "details > br") == 1
      assert attribute(html, "details a", "href") == ["/x"]
      assert attribute(html, "details img", "width") == ["50%"]
      assert text(html, "summary") == "More Ctrl"
    end

    test "keeps the text of a tag that is not on the list" do
      assert text(memory("<note>\nRead this\n</note>\n\nNext"), "*") =~ "Next"
      assert memory("<note>\nRead this\n</note>\n\nNext") =~ "Read this"
    end

    test "content Earmark reports a problem with is shown as its source" do
      assert Markdown.to_tree("a `b") == ["a `b"]
      half_tag = ~s(<p title="a=</code></pre>)
      assert Markdown.to_tree(half_tag) == [half_tag]
      assert memory(~s(a `b "c" <i>)) == "a `b &quot;c&quot; &lt;i&gt;"
    end

    test "wikilinks next to escaped characters and in tables and lists" do
      lookup = %{"org/a.md" => "org/a.md"}

      for source <- [
            "- [[org/a.md|R&D's \"page\"]]",
            "| A |\n|---|\n| x [[org/a.md]] |",
            "**[[org/a.md]]**",
            "# [[org/a.md]]"
          ] do
        html = MarkdownRenderer.render(source, lookup)
        assert attribute(html, "a.wikilink", "href") == ["/org_memory/org/a.md"], source
      end
    end

    test "mentions, addresses, cards and chips" do
      url = "https://example.com/card"

      chip = fn label ->
        ~s(<span class="chip">#{safe(Phoenix.HTML.html_escape(label))}</span>)
      end

      opts = [cards: [url], chips: %{LinkTargets.key(url) => chip}]
      source = "hi @[A & B] at a@example.com\n#{url}\n\nsee [it's <this>](#{url}) now"
      html = safe(ContentRenderer.render_message(source, opts))

      assert text(html, "p > span.font-medium") == "@A & B"
      assert attribute(html, "a", "href") == ["mailto:a@example.com"]
      assert text(html, "span.chip") == "it's <this>"
      refute html =~ url
    end
  end

  describe "peer install messages" do
    alias Platform.Federation.Peers.MentionNames

    defp peer_html(content, names) do
      ids = Map.new(names, fn {meant, _name} -> {meant, Ecto.UUID.generate()} end)

      metadata = %{
        "source" => "federation_inbound",
        "peer_mentions" => Map.values(ids),
        "peer_mention_names" => ids
      }

      now = Map.new(names, fn {meant, name} -> {ids[meant], name} end)
      reader = MentionNames.reader(metadata, now)
      safe(ContentRenderer.render_message(content, peer_mentions: reader))
    end

    test "names and tokens never become markup, wherever the token stands" do
      parts = [
        "<b>",
        "<img src=x onerror=#{@call}>",
        ~s("onmouseover="#{@call}),
        "'>",
        "](javascript:#{@call})",
        "[x",
        "]",
        "`",
        "**a**",
        "| b |",
        "&lt;i&gt;",
        "javascript:#{@call}",
        "@[here]",
        "a@example.com",
        "\u{E000}1\u{E001}",
        "\n\n# c"
      ]

      for name <- parts, inner <- parts do
        mark = "＠[Kim (via X)]"
        other = "＠[#{String.replace(inner, ["[", "]"], "")} (via X)]"

        for source <-
              placed("#{mark} #{other}") ++
                [
                  "[a](/x/#{mark} '#{mark}')",
                  "https://example.com/#{mark}",
                  "<p title=\"#{mark}\">#{other}</p>"
                ] do
          html = peer_html(source, %{"kim" => name})
          assert findings(html) == [], inspect({source, name, html})
          refute html =~ "\u{E000}" and not String.contains?(name, "\u{E000}")
        end

        html = peer_html("hi #{mark}", %{"kim" => name})
        assert text(html, "span.font-medium") == String.trim("@" <> name)
      end
    end

    test "only the message's own tokens are mentions" do
      html =
        peer_html("＠[Kim (via X)] ＠[Zoe (via X)] ＠[Kim] ＠[here] @kim a@example.com", %{
          "kim" => "Kim"
        })

      assert labels(html, "span.font-medium") == ["@Kim"]
      assert text(html, "p") == "@Kim @Zoe (via X) @Kim @here @kim a@example.com"
      assert attribute(html, "a", "href") == ["mailto:a@example.com"]
    end
  end

  describe "safe_url/2" do
    test "reads the URL as a browser does" do
      assert Markdown.safe_url(" /a\n/b ") == {:ok, "/a/b"}
      assert Markdown.safe_url("/\\example.com") == {:ok, "//example.com"}
      assert Markdown.safe_url("/\t/example.com") == {:ok, "//example.com"}
      assert Markdown.safe_url("") == {:ok, ""}
      assert Markdown.safe_url("java\0script:x") == :error
      assert Markdown.safe_url(":x") == :error
      assert Markdown.safe_url("mailto:a@example.com", ["https"]) == :error
    end
  end

  defp memory(source), do: MarkdownRenderer.render(source, %{})
  defp tree(html), do: html |> LazyHTML.from_fragment() |> LazyHTML.to_tree()
  defp query(html, selector), do: html |> LazyHTML.from_fragment() |> LazyHTML.query(selector)
  defp count(html, selector), do: html |> query(selector) |> Enum.count()
  defp attribute(html, selector, name), do: html |> query(selector) |> LazyHTML.attribute(name)

  defp labels(html, selector),
    do: html |> query(selector) |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

  defp text(html, selector), do: html |> query(selector) |> LazyHTML.text() |> String.trim()
end
