defmodule Platform.Chat.ContentRenderer do
  @moduledoc """
  Renders chat message content from markdown to sanitized HTML.

  `Platform.Markdown` parses the content, keeps what is on its allow-list and
  writes the HTML. Everything in between changes its tree: heading levels,
  link attributes, code block wrappers, lines a card replaces, @-mentions,
  link chips and path-relative links. The written HTML is not edited.
  """

  import Phoenix.HTML, only: [raw: 1]

  alias Platform.Chat.LinkTargets
  alias Platform.Federation.Peers.MentionNames
  alias Platform.Markdown

  @doc """
  Renders a message content string as sanitized HTML safe for LiveView rendering.

  Returns a `Phoenix.HTML.safe()` tuple via `raw/1`.
  """
  @spec render_message(String.t() | nil) :: Phoenix.HTML.safe()
  def render_message(content), do: render_message(content, [])

  @doc """
  `render_message/1` with options (redesign rung 13, stage 1).

    * `:cards` - URLs (or `Platform.Chat.LinkTargets.key/2` keys) that got a
      card or a player. A line holding only one of those links is removed:
      the card replaces it (rule 1 of the rung 13 direction canvas). A link
      inside a sentence keeps the sender's words.
    * `:chips` - a map from `Platform.Chat.LinkTargets.key/2` to a function
      rendering that link as an inline chip (link previews stage 1). Each
      anchor whose href has a key in the map is replaced by the function's
      html, called with the sender's link text, or nil when the text was the
      bare URL. Runs after the mentions, so a chip's own text is never
      mention-decorated.
    * `:headings` - `:chat` (default) caps every heading at `h3`, as chat
      does. `:keep` leaves Earmark's levels as written, for a caller that
      places headings under its own page heading (`Platform.Plugins.Kit`,
      task 01a24f2c).
    * `:elements` - a function called with every element of the tree
      (`Platform.Markdown.map_elements/2`), for a caller with markup of its
      own around a table or a code block.
    * `:peer_mentions` - for a peer install's message, what each of its
      mention tokens is (`Platform.Federation.Peers.MentionNames.reader/2`):
      a highlighted name, or plain text. With it nothing else in the text
      becomes a mention, because nothing else notified anybody.
  """
  @spec render_message(String.t() | nil, keyword()) :: Phoenix.HTML.safe()
  def render_message(nil, _opts), do: raw("")
  def render_message("", _opts), do: raw("")

  def render_message(content, opts) when is_binary(content) do
    {content, tokens} = take_peer_tokens(content, Keyword.get(opts, :peer_mentions))

    content
    |> sanitized_tree(Keyword.get(opts, :headings, :chat))
    |> Markdown.map_elements(&(&1 |> wrap_code_block() |> relative_path_link()))
    |> Markdown.map_elements(Keyword.get(opts, :elements, & &1))
    |> LinkTargets.strip_bare_lines(Keyword.get(opts, :cards, []), [])
    |> decorate_mentions(tokens)
    |> Markdown.map_elements(&chip_link(&1, Keyword.get(opts, :chips, %{})))
    |> Markdown.to_html()
    |> raw()
  end

  @doc """
  Markdown -> sanitized html, before mentions and code wrapping. This is the
  html `Platform.Chat.LinkTargets` classifies, so a dangerous href is already
  `#blocked:` by the time any link is looked at.
  """
  @spec sanitized_html(String.t() | nil, :chat | :keep) :: String.t()
  def sanitized_html(content, headings \\ :chat)

  def sanitized_html(content, headings) when is_binary(content) and content != "" do
    content |> sanitized_tree(headings) |> Markdown.to_html()
  end

  def sanitized_html(_content, _headings), do: ""

  # ── The tree ────────────────────────────────────────────────────────

  @doc "`sanitized_html/2` before it is written: a `Platform.Markdown` tree."
  @spec sanitized_tree(String.t(), :chat | :keep) :: [Markdown.tree_node()]
  def sanitized_tree(content, headings \\ :chat) when is_binary(content) do
    content
    |> Markdown.to_tree()
    |> Markdown.map_elements(fn element ->
      element |> downgrade_heading(headings) |> add_link_attributes()
    end)
  end

  # Cap headings at h3 — no h1/h2 in chat
  defp downgrade_heading({tag, attrs, children, layout}, :chat) when tag in ~w(h1 h2),
    do: {"h3", attrs, children, layout}

  defp downgrade_heading(element, _headings), do: element

  # A link to anything on this install (canvas, prototype, or any other
  # path-relative / endpoint-host / alias-host href) is an in-app link: no
  # target, and `data-in-app-link` ("canvas" / "prototype" / "path"). Every
  # other link (external, and the `#blocked:` hrefs `Platform.Markdown` left)
  # keeps target="_blank" rel="noopener noreferrer".
  defp add_link_attributes({"a", attrs, children, layout} = element) do
    case List.keytake(attrs, "href", 0) do
      {{"href", href}, rest} ->
        {added, href} = link_attributes(href)
        mono = if raw_url_text?(children, href, added), do: [{"class", "font-mono"}], else: []
        {"a", mono ++ added ++ [{"href", href} | rest], children, layout}

      nil ->
        element
    end
  end

  defp add_link_attributes(element), do: element

  defp link_attributes(href) do
    case LinkTargets.classify(href) do
      {kind, _id, _version} when kind in [:canvas, :prototype] ->
        {[{"data-in-app-link", Atom.to_string(kind)}], LinkTargets.relative_href(href)}

      _ ->
        if LinkTargets.same_install?(href),
          do: {[{"data-in-app-link", "path"}], href},
          else: {[{"target", "_blank"}, {"rel", "noopener noreferrer"}], href}
    end
  end

  # Rung 13 stage 1: a raw URL that stays as text (the anchor's text IS its
  # href, the Earmark autolink shape) is set in the mono face. A link whose
  # text is the sender's own words keeps the body face. An alias-host in-app
  # link was made path-relative above; its text is still the raw URL typed.
  defp raw_url_text?(children, href, added) do
    with true <- Enum.all?(children, &is_binary/1),
         "http" <> _ = text <- children |> Enum.join() |> String.trim() do
      text == String.trim(href) or
        (List.keymember?(added, "data-in-app-link", 0) and String.starts_with?(href, "/") and
           String.ends_with?(text, href))
    else
      _ -> false
    end
  end

  # A same-install canvas / prototype link is made path-relative with the link
  # attributes. Any other same-install link (`data-in-app-link="path"`) keeps
  # its absolute href there, because `LinkTargets` finds cards and chips in
  # `sanitized_html/2` and a relative path would lose its kind; it is made
  # path-relative here, at render time, so it opens on the current origin
  # (the endpoint's own host or one of its alias hosts).
  defp relative_path_link({"a", attrs, children, layout} = element) do
    with true <- {"data-in-app-link", "path"} in attrs,
         {"href", href} <- List.keyfind(attrs, "href", 0) do
      href = LinkTargets.relative_href(href)
      {"a", List.keyreplace(attrs, "href", 0, {"href", href}), children, layout}
    else
      _ -> element
    end
  end

  defp relative_path_link(element), do: element

  # ── Inline chips (link previews stage 1) ───────────────────────────

  defp chip_link({"a", attrs, children, _layout} = element, chips) when chips != %{} do
    with {"href", href} <- List.keyfind(attrs, "href", 0),
         render when is_function(render, 1) <- Map.get(chips, LinkTargets.key(href)) do
      text = children |> text_of() |> String.trim()
      {:safe, render.(if(text == "" or text == href, do: nil, else: text))}
    else
      _ -> element
    end
  end

  defp chip_link(element, _chips), do: element

  defp text_of(nodes) do
    Enum.map_join(nodes, fn
      text when is_binary(text) -> text
      {_tag, _attrs, children, _layout} -> text_of(children)
      {:safe, _html} -> ""
    end)
  end

  # ── @-mention decoration ───────────────────────────────────────────
  #
  # Primary format (ADR 0037): `@[Display Name]` — bracketed, multi-word safe.
  # Legacy format: `@word` — still highlighted so pre-migration messages render
  # the same. Bracketed mentions are taken out of a text first, then email
  # addresses, then the legacy form in what is left, so nothing is wrapped
  # twice. An email address inside <a>, <code> or <pre> is left as the sender
  # wrote it (no link inside a link, no link inside code): `link?` is false.

  @mention_class "rounded bg-primary/20 text-primary px-1 font-medium"
  @broadcast_mention_class "rounded bg-warning/30 text-warning px-1 font-semibold"

  # An email address typed in a message is an address, not an @-mention:
  # it renders as a mailto link in the body face (tap to email), never with
  # the mention pill.
  @email_in_text ~r/(?<![\w.%+-])([A-Za-z0-9][A-Za-z0-9._%+-]*@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,})(?![\w-])/

  # What stands for a peer install's token while the Markdown is parsed.
  @peer_token ~r/\x{E000}\d+\x{E001}/u

  defp decorate_mentions(tree, nil) do
    decorate(
      tree,
      &replace_in_text(&1, ~r/@\[[^\[\]]+\]/, fn token -> bracketed_mention(token) end),
      &replace_in_text(&1, ~r/(?<![\w.%+-])@\w+/, fn word -> mention(word, @mention_class) end),
      true
    )
  end

  # A peer install's message: only its own tokens, and no legacy `@word`.
  defp decorate_mentions(tree, tokens) do
    tree
    |> decorate(
      &replace_in_text(&1, @peer_token, fn mark -> peer_mention(tokens[mark]) end),
      &[&1],
      true
    )
    |> Markdown.map_elements(fn {tag, attrs, children, layout} ->
      attrs = Enum.map(attrs, fn {name, value} -> {name, put_peer_texts(value, tokens)} end)
      {tag, attrs, children, layout}
    end)
  end

  # Bracketed mentions, then email addresses, then what is left.
  defp decorate(nodes, bracketed, rest, link?) do
    Enum.flat_map(nodes, fn
      text when is_binary(text) ->
        text
        |> bracketed.()
        |> in_texts(
          &if(link?, do: replace_in_text(&1, @email_in_text, fn a -> email(a) end), else: [&1])
        )
        |> in_texts(rest)

      {tag, attrs, children, layout} ->
        children = decorate(children, bracketed, rest, link? and tag not in ~w(a code pre))
        [{tag, attrs, children, layout}]
    end)
  end

  defp in_texts(nodes, fun),
    do: Enum.flat_map(nodes, &if(is_binary(&1), do: fun.(&1), else: [&1]))

  # Every second part of the split is a match.
  defp replace_in_text(text, pattern, fun) do
    pattern
    |> Regex.split(text, include_captures: true)
    |> Enum.with_index(fn part, index -> if rem(index, 2) == 1, do: fun.(part), else: part end)
  end

  defp email(address) do
    attrs = [{"class", "link"}, {"data-email-address", address}, {"href", "mailto:" <> address}]
    {"a", attrs, [address], :inline}
  end

  # Broadcast pings (`@[here]`) get a warning-tone wrapper so recipients can
  # tell at a glance they were swept up in a channel-wide ping vs called
  # out individually. Bracket-exact + case-sensitive to mirror the parser
  # (see `Platform.Chat.AttentionRouter.here_mention?/1` — only `@[here]`
  # actually fans out, so only `@[here]` should look like it does).
  defp bracketed_mention("@[here]"), do: mention("@here", @broadcast_mention_class)

  defp bracketed_mention(token),
    do: mention("@" <> String.slice(token, 2..-2//1), @mention_class)

  defp mention(text, class), do: {"span", [{"class", class}], [text], :inline}

  # ── Mentions of a peer install's message ───────────────────────────
  #
  # Each token is swapped for a mark before the Markdown is parsed and put
  # back in the tree, so a name is never read as Markdown and a token is found
  # whatever its name holds. The marks are private-use characters; any already
  # in the content are taken out first.

  defp take_peer_tokens(content, nil), do: {content, nil}

  defp take_peer_tokens(content, reader) do
    parts =
      Regex.split(
        MentionNames.token_pattern(),
        String.replace(content, ["\u{E000}", "\u{E001}"], ""),
        include_captures: true
      )

    marked =
      Enum.with_index(parts, fn part, index ->
        if rem(index, 2) == 1,
          do: {"\u{E000}#{index}\u{E001}", reader.(String.slice(part, 2..-2//1))},
          else: part
      end)

    text = Enum.map_join(marked, fn part -> if is_tuple(part), do: elem(part, 0), else: part end)
    {text, for({mark, meaning} <- marked, into: %{}, do: {mark, meaning})}
  end

  defp peer_mention({:mention, name}), do: mention("@" <> name, @mention_class)
  defp peer_mention({:text, text}), do: text
  defp peer_mention(nil), do: ""

  # A token in a value (a title, a URL) is its text there. Earmark has
  # percent-encoded the URLs it found by itself.
  defp put_peer_texts(value, tokens) do
    value = Regex.replace(@peer_token, value, &peer_token_text(tokens[&1], &1))

    Regex.replace(~r/%EE%80%80\d+%EE%80%81/, value, fn encoded ->
      case tokens[URI.decode(encoded)] do
        nil -> encoded
        meaning -> URI.encode(peer_token_text(meaning, ""))
      end
    end)
  end

  defp peer_token_text({:mention, name}, _mark), do: "@" <> name
  defp peer_token_text({:text, text}, _mark), do: text
  defp peer_token_text(nil, mark), do: mark

  # ── Code blocks ────────────────────────────────────────────────────

  # Wrap pre>code blocks with a phx-hook div for the CodeBlock JS hook.
  # Earmark uses class="elixir language-elixir".
  # Each wrapper MUST carry a unique DOM id — Phoenix LiveView hooks log
  # "no DOM ID for hook" otherwise. A process-unique integer suffix is
  # stable within a single render and avoids the hook-attach warning.
  defp wrap_code_block({"pre", attrs, [{"code", code_attrs, _, _}] = code, _layout}) do
    id = "code-block-#{System.unique_integer([:positive])}"

    language =
      case extract_language(code_attrs) do
        nil -> []
        language -> [{"data-language", language}]
      end

    {"div",
     [{"id", id}, {"phx-hook", "CodeBlock"}] ++ language ++ [{"class", "code-block-wrapper"}],
     [{"pre", attrs, code, :inline}], :inline}
  end

  defp wrap_code_block(element), do: element

  defp extract_language(attrs) do
    with {"class", classes} <- List.keyfind(attrs, "class", 0) do
      case Regex.run(~r/(?:^|\s)language-(\w+)/, classes) do
        [_, language] -> language
        # Earmark puts the language as the first class too.
        _ -> classes |> String.split() |> List.first()
      end
    end
  end

  # ── Syntax Highlighting (Makeup) ───────────────────────────────────

  @doc """
  Highlights code using Makeup lexers. Called by the CodeBlock JS hook
  is not used directly — Earmark handles code fences, and Makeup can be
  invoked for server-side highlighting if needed.
  """
  @spec highlight_code(String.t(), String.t()) :: String.t()
  def highlight_code(code, language) do
    case lexer_for(language) do
      nil -> Phoenix.HTML.html_escape(code) |> Phoenix.HTML.safe_to_string()
      lexer -> Makeup.highlight(code, lexer: lexer)
    end
  end

  defp lexer_for("elixir"), do: Makeup.Lexers.ElixirLexer
  defp lexer_for("ex"), do: Makeup.Lexers.ElixirLexer
  defp lexer_for("exs"), do: Makeup.Lexers.ElixirLexer
  defp lexer_for("heex"), do: Makeup.Lexers.ElixirLexer
  defp lexer_for("javascript"), do: Makeup.Lexers.JsLexer
  defp lexer_for("js"), do: Makeup.Lexers.JsLexer
  defp lexer_for("typescript"), do: Makeup.Lexers.JsLexer
  defp lexer_for("ts"), do: Makeup.Lexers.JsLexer
  defp lexer_for(_), do: nil
end
