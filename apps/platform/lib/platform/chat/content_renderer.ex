defmodule Platform.Chat.ContentRenderer do
  @moduledoc """
  Renders chat message content from markdown to sanitized HTML.

  `Platform.Markdown` parses the content, keeps what is on its allow-list and
  writes the HTML. This module changes the tree in between (heading levels,
  link attributes, code block wrappers) and then edits the written string:
  path-relative links, lines a card replaces, @-mentions and link chips. The
  string holds escaped text and escaped, double-quoted values only; a step
  that takes a value out of it reads it with `Platform.Markdown.unescape/1` and
  puts one back with `Platform.Markdown.escape/1`.
  """

  import Phoenix.HTML, only: [raw: 1]

  alias Platform.Chat.LinkTargets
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
      bare URL. Runs last, so a chip's own text is never mention-decorated.
    * `:headings` - `:chat` (default) caps every heading at `h3`, as chat
      does. `:keep` leaves Earmark's levels as written, for a caller that
      places headings under its own page heading (`Platform.Plugins.Kit`,
      task 01a24f2c).
  """
  @spec render_message(String.t() | nil, keyword()) :: Phoenix.HTML.safe()
  def render_message(nil, _opts), do: raw("")
  def render_message("", _opts), do: raw("")

  def render_message(content, opts) when is_binary(content) do
    content
    |> sanitized_tree(Keyword.get(opts, :headings, :chat))
    |> Markdown.map_elements(&wrap_code_block/1)
    |> Markdown.to_html()
    |> relativize_path_links()
    |> LinkTargets.strip_bare_lines(Keyword.get(opts, :cards, []), [])
    |> decorate_mentions()
    |> chip_links(Keyword.get(opts, :chips, %{}))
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

  defp sanitized_tree(content, headings) do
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

  # A same-install canvas / prototype link is made path-relative while the
  # html is sanitized. Any other same-install link (`data-in-app-link="path"`)
  # keeps its absolute href there, because `LinkTargets` classifies cards and
  # chips from that html and a relative path would lose its kind; it is made
  # path-relative here, at render time, so it opens on the current origin
  # (the endpoint's own host or one of its alias hosts).
  defp relativize_path_links(html) do
    Regex.replace(
      ~r/(<a\b[^>]*\bdata-in-app-link="path"[^>]*\bhref=")([^"]*)(")/,
      html,
      fn _whole, pre, href, post ->
        relative = href |> Markdown.unescape() |> LinkTargets.relative_href()
        pre <> Markdown.escape(relative) <> post
      end
    )
  end

  # ── Inline chips (link previews stage 1) ───────────────────────────

  defp chip_links(html, chips) when map_size(chips) == 0, do: html

  defp chip_links(html, chips) do
    Regex.replace(~r/<a\b([^>]*)>(.*?)<\/a>/s, html, fn whole, attrs, inner ->
      with [_, href] <- Regex.run(~r/\bhref="([^"]*)"/, attrs),
           href = Markdown.unescape(href),
           render when is_function(render, 1) <- Map.get(chips, LinkTargets.key(href)) do
        text = inner |> String.replace(~r/<[^>]*>/, "") |> Markdown.unescape() |> String.trim()
        render.(if(text == "" or text == href, do: nil, else: text))
      else
        _ -> whole
      end
    end)
  end

  # ── @-mention decoration ───────────────────────────────────────────
  #
  # Primary format (ADR 0037): `@[Display Name]` — bracketed, multi-word safe.
  # Legacy format: `@word` — still highlighted so pre-migration messages render
  # the same. Run in that order so a bracketed mention inside a line isn't
  # double-wrapped by the legacy pass.

  @mention_span ~s(<span class="rounded bg-primary/20 text-primary px-1 font-medium">)
  @broadcast_mention_span ~s(<span class="rounded bg-warning/30 text-warning px-1 font-semibold">)
  @mention_span_close "</span>"

  defp decorate_mentions(html) do
    # Split on HTML tags to avoid decorating mentions inside tag attributes.
    # `skip` counts the open <a>, <code> and <pre> elements around a text
    # part: an email address there is left as the sender wrote it (no link
    # inside a link, no link inside code).
    html
    |> String.split(~r/(<[^>]+>)/, include_captures: true)
    |> Enum.map_reduce(0, fn part, skip ->
      if String.starts_with?(part, "<") do
        {part, skip + skip_delta(part)}
      else
        # Order matters: emails first, so an address becomes a link before
        # any mention pass sees it. Legacy second (its lookbehind refuses an
        # `@` glued to a word, so `name@example.com` is never a mention; its
        # `\w+` won't match `@[`, so it leaves bracketed mentions alone).
        # Bracketed last: the legacy pass has already wrapped any bare
        # `@word`, so the bracketed regex only sees un-wrapped `@[...]`.
        decorated =
          part
          |> then(&if(skip > 0, do: &1, else: link_emails(&1)))
          |> decorate_legacy_mentions()
          |> decorate_bracketed_mentions()

        {decorated, skip}
      end
    end)
    |> elem(0)
    |> Enum.join()
  end

  defp skip_delta(tag) do
    cond do
      Regex.match?(~r/\A<(a|code|pre)[\s>]/i, tag) -> 1
      Regex.match?(~r/\A<\/(a|code|pre)\s*>/i, tag) -> -1
      true -> 0
    end
  end

  # An email address typed in a message is an address, not an @-mention:
  # it renders as a mailto link in the body face (tap to email), never with
  # the mention pill. The text is already html-escaped, and the address charset
  # below holds nothing that needs escaping again.
  @email_in_text ~r/(?<![\w.%+-])([A-Za-z0-9][A-Za-z0-9._%+-]*@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,})(?![\w-])/

  defp link_emails(text) do
    Regex.replace(@email_in_text, text, fn _whole, address ->
      ~s(<a class="link" data-email-address="#{address}" href="mailto:#{address}">#{address}</a>)
    end)
  end

  # `text` arrives html-escaped from `Platform.Markdown.to_html/1`, so the
  # captured name/word is already safe to inline. Re-escaping double-encodes
  # entities (e.g. `&lt;` → `&amp;lt;`).
  defp decorate_bracketed_mentions(text) do
    Regex.replace(~r/@\[([^\[\]]+)\]/, text, fn _full, name ->
      mention_span(name) <> "@" <> name <> @mention_span_close
    end)
  end

  defp decorate_legacy_mentions(text) do
    String.replace(text, ~r/(?<![\w.%+-])@(\w+)/, fn mention ->
      @mention_span <> mention <> @mention_span_close
    end)
  end

  # Broadcast pings (`@[here]`) get a warning-tone wrapper so recipients can
  # tell at a glance they were swept up in a channel-wide ping vs called
  # out individually. Bracket-exact + case-sensitive to mirror the parser
  # (see `Platform.Chat.AttentionRouter.here_mention?/1` — only `@[here]`
  # actually fans out, so only `@[here]` should look like it does).
  defp mention_span("here"), do: @broadcast_mention_span
  defp mention_span(_name), do: @mention_span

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
