defmodule PlatformWeb.OrgMemoryLive.MarkdownRenderer do
  @moduledoc """
  Markdown + wikilink rendering for the Org Memory wiki (ADR-0041 T7
  stage 4).

  Pipeline (design lock §3):

    1. `Wiki.parse_frontmatter/1` splits frontmatter from the body —
       only the body is rendered.
    2. `Platform.Markdown.to_tree/1` parses the body and keeps what is on
       its allow-list.
    3. `Wiki.parse_wikilinks/1` produces the descriptor list of links
       that actually count (it already strips fenced/inline code
       regions, so tokens inside code never appear here).
    4. Each literal `[[target]]` / `[[target|display]]` token in a text of
       the tree is swapped for an `<a class="wikilink">` (resolved) or
       `<span class="wikilink-dangling">` (unresolved).
    5. `Platform.Markdown.to_html/1` writes the tree, escaping every text and
       value.

  Texts inside `<pre>`, `<code>` and `<a>` are left alone. As a second
  belt-and-braces guard, a token is only swapped when its parsed
  `{target, display}` pair appears in the descriptor list from step 3.

  This module is pure: no DB calls. Target resolution happens through
  the `lookup` map the caller passes in — built once per render by the
  LiveView from `Wiki.list_pages/1` (with `Wiki.resolve_alias/2`
  fallback for misses), keeping the renderer unit-testable.
  """

  alias Platform.Markdown
  alias Platform.Org.Wiki

  @typedoc """
  Wikilink lookup table: `target token => resolved file_key`. Targets
  absent from the map (or mapped to `nil`) render as dangling.
  """
  @type lookup :: %{optional(String.t()) => String.t() | nil}

  @doc """
  Render markdown `content` to HTML with wikilinks swapped.

  `lookup` maps wikilink targets to resolved `file_key`s (see
  `t:lookup/0`). Frontmatter is stripped before rendering.
  """
  @spec render(String.t() | nil, lookup()) :: String.t()
  def render(content, lookup \\ %{})
  def render(nil, _lookup), do: ""
  def render("", _lookup), do: ""

  def render(content, lookup) when is_binary(content) and is_map(lookup) do
    {_frontmatter, body} = Wiki.parse_frontmatter(content)

    allowed =
      MapSet.new(Wiki.parse_wikilinks(body), fn link -> {link.target_path, link.display_text} end)

    body
    |> Markdown.to_tree()
    |> Markdown.map_text(~w(pre code a), &swap_tokens(&1, allowed, lookup))
    |> Markdown.to_html()
  end

  # ── Wikilinks ─────────────────────────────────────────────────────────

  # `allowed` is the descriptor allowlist from `Wiki.parse_wikilinks/1` —
  # tokens whose parsed pair is not in it are left untouched.
  defp swap_tokens(text, allowed, lookup) do
    ~r/\[\[[^\]\n]*\]\]/
    |> Regex.split(text, include_captures: true)
    |> Enum.map(fn part ->
      with "[[" <> _ <- part,
           true <- String.ends_with?(part, "]]"),
           {target, display} = pair <- part |> String.slice(2..-3//1) |> parse_token(),
           true <- MapSet.member?(allowed, pair) do
        build_link(target, display, lookup)
      else
        _ -> part
      end
    end)
  end

  # Mirrors `Wiki.parse_wikilinks/1`'s token discipline: split on the
  # first `|`, trim both sides, skip empty targets, nil-out empty
  # display text.
  defp parse_token(inner) do
    case :binary.split(inner, "|") do
      [target] ->
        case String.trim(target) do
          "" -> :skip
          clean -> {clean, nil}
        end

      [target, display] ->
        case String.trim(target) do
          "" ->
            :skip

          clean ->
            trimmed = String.trim(display)
            {clean, if(trimmed == "", do: nil, else: trimmed)}
        end
    end
  end

  defp build_link(target, display, lookup) do
    text = display || target

    case Map.get(lookup, target) do
      nil ->
        attrs = [{"class", "wikilink-dangling"}, {"title", "Dangling — page does not exist"}]
        {"span", attrs, [text], :inline}

      resolved ->
        {"a", [{"href", "/org_memory/" <> resolved}, {"class", "wikilink"}], [text], :inline}
    end
  end
end
