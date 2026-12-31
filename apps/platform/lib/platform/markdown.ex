defmodule Platform.Markdown do
  @moduledoc """
  Markdown to HTML through one allow-list.

  Every surface that shows Markdown goes through here: chat and everything
  that reuses its renderer (`Platform.Chat.ContentRenderer`), and memory pages
  (`PlatformWeb.OrgMemoryLive.MarkdownRenderer`).

  Earmark is used for PARSING only. Its tree is walked, not its HTML:

    1. `to_tree/1` parses the content and keeps the tags in `@tags`, and on
       each of them the attributes named for it. A tag in `@dropped` goes with
       its contents; any other tag is removed and its contents stay. The
       contents of a raw HTML block, which Earmark hands over as text, are
       parsed with Floki and go through the same list.
    2. A caller may change the tree (`map_elements/2`, `map_text/3`): add link
       attributes, turn a token into a link.
    3. `to_html/1` writes the tree. It escapes every text and every attribute
       value, including the ones a caller added.

  So in the written HTML a `<` or `>` is always part of a tag this module
  wrote, and a quote inside a tag always delimits a value. The renderers that
  still edit the string afterwards rely on that; whatever they take out of the
  string goes through `unescape/1` and whatever they put in through `escape/1`.

  ## Adding to the list

  Values are checked in `value/3`. An attribute that holds a URL must go
  through `safe_url/2`. Attributes that carry behaviour (`on*`, `phx-*`,
  `data-*`) or address the page (`id`, `name`, free `class` and `style`) do not
  belong on it: a renderer that needs one adds it to the tree itself.
  """

  @options %Earmark.Options{code_class_prefix: "language-", smartypants: false, breaks: true}

  @tags MapSet.new(~w(
    a abbr address article aside audio b bdi bdo blockquote br caption center
    cite code col colgroup dd del details dfn div dl dt em figcaption figure
    footer h1 h2 h3 h4 h5 h6 header hr i img ins kbd li main mark nav ol p pre
    q rp rt ruby s samp section small source span strike strong sub summary sup
    table tbody td tfoot th thead time tr tt u ul var video wbr
  ))

  # Removed together with what they contain.
  @dropped MapSet.new(~w(
    applet base embed form frame frameset head iframe link math meta noembed
    noframes noscript object param plaintext script style svg template title xmp
  ))

  @void MapSet.new(~w(br col hr img source wbr))

  @global_attributes ~w(title dir lang)
  @media_attributes ~w(src controls loop muted preload width height)
  @cell_attributes ~w(style align valign colspan rowspan)
  @attributes %{
    "a" => ~w(href),
    "audio" => @media_attributes,
    "code" => ~w(class),
    "col" => ~w(span),
    "colgroup" => ~w(span),
    "details" => ~w(open),
    "div" => ~w(align),
    "h1" => ~w(align),
    "h2" => ~w(align),
    "h3" => ~w(align),
    "hr" => ~w(class),
    "img" => ~w(src alt width height align),
    "li" => ~w(value),
    "ol" => ~w(start reversed),
    "p" => ~w(align),
    "source" => ~w(src type),
    "table" => ~w(align),
    "td" => @cell_attributes,
    "th" => @cell_attributes,
    "time" => ~w(datetime),
    "video" => ~w(poster) ++ @media_attributes
  }

  @link_schemes ~w(http https mailto)
  @media_schemes ~w(http https)
  @blocked_href "#blocked:"

  @typedoc """
  A text, or `{tag, attributes, children, layout}`. Texts and values are plain
  (not escaped). `:block` elements are written on lines of their own, the way
  Earmark does; `:inline` ones get no whitespace that was not in the source.
  """
  @type tree_node ::
          String.t() | {String.t(), [{String.t(), String.t()}], [tree_node()], :block | :inline}

  @doc """
  Parses Markdown into a tree that holds listed tags and attributes only.

  Content Earmark reports a problem with, or stops on (it raises on some
  half-written tags), is one text holding the source.
  """
  @spec to_tree(String.t()) :: [tree_node()]
  def to_tree(content) when is_binary(content) do
    case Earmark.Transform.postprocessed_ast(content, @options) do
      {:ok, ast, _messages} -> ast |> from_earmark() |> join_texts()
      {:error, _ast, _messages} -> [content]
    end
  rescue
    _error -> [content]
  end

  @doc "Writes a tree as HTML. Every text and attribute value is escaped."
  @spec to_html([tree_node()]) :: String.t()
  def to_html(tree) when is_list(tree), do: tree |> write(0) |> IO.iodata_to_binary()

  @doc "Calls `fun` with every element, innermost first, and keeps what it returns."
  @spec map_elements([tree_node()], (tree_node() -> tree_node())) :: [tree_node()]
  def map_elements(tree, fun) do
    Enum.map(tree, fn
      text when is_binary(text) -> text
      {tag, attrs, children, layout} -> fun.({tag, attrs, map_elements(children, fun), layout})
    end)
  end

  @doc """
  Replaces every text outside the elements in `skip` with the list of nodes
  `fun` returns for it.
  """
  @spec map_text([tree_node()], [String.t()], (String.t() -> [tree_node()])) :: [tree_node()]
  def map_text(tree, skip, fun) do
    Enum.flat_map(tree, fn
      text when is_binary(text) ->
        fun.(text)

      {tag, attrs, children, layout} = element ->
        if tag in skip,
          do: [element],
          else: [{tag, attrs, map_text(children, skip, fun), layout}]
    end)
  end

  @doc "Escapes a text or attribute value."
  @spec escape(String.t()) :: String.t()
  def escape(text), do: text |> Plug.HTML.html_escape_to_iodata() |> IO.iodata_to_binary()

  @doc "The inverse of `escape/1`."
  @spec unescape(String.t()) :: String.t()
  def unescape(html) do
    html
    |> String.replace("&quot;", "\"")
    |> String.replace("&#39;", "'")
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&amp;", "&")
  end

  @doc """
  The URL as a browser would read it (surrounding whitespace, tabs, line
  breaks and control characters gone, a leading `\\` read as `/`), or `:error`
  when it has a scheme that is not in `schemes`. The value must be plain, with
  its character references already decoded.
  """
  @spec safe_url(String.t(), [String.t()]) :: {:ok, String.t()} | :error
  def safe_url(url, schemes \\ @link_schemes) do
    url = for(<<byte <- url>>, byte > 0x1F and byte != 0x7F, into: "", do: <<byte>>)
    url = String.trim(url)

    case scheme(url) do
      nil -> {:ok, leading_slashes(url)}
      scheme -> if scheme in schemes, do: {:ok, url}, else: :error
    end
  end

  # What stands before the first `:`, unless a `/`, `?` or `#` comes first.
  defp scheme(url) do
    with {at, 1} <- :binary.match(url, [":", "/", "\\", "?", "#"]),
         ?: <- :binary.at(url, at) do
      url |> binary_part(0, at) |> String.downcase()
    else
      _ -> nil
    end
  end

  defp leading_slashes(<<slash, rest::binary>>) when slash in [?/, ?\\],
    do: "/" <> leading_slashes(rest)

  defp leading_slashes(url), do: url

  # ── Parsing ─────────────────────────────────────────────────────────

  # Attribute values come from Earmark as they stood in the source, so their
  # character references are decoded here. It leaves `&#x` in texts alone for
  # the browser to decode; decoding it here shows the same character.
  defp from_earmark(nodes) when is_list(nodes), do: Enum.flat_map(nodes, &from_earmark/1)
  defp from_earmark(text) when is_binary(text), do: [decode_hex(text)]
  defp from_earmark({:comment, _attrs, _lines, _meta}), do: []

  defp from_earmark({tag, attrs, children, %{verbatim: true}}) do
    # A raw HTML block: its lines are HTML source.
    case element(tag, decode_values(attrs), fn -> parse_html(children) end, :inline) do
      [] -> []
      nodes -> nodes ++ ["\n"]
    end
  end

  defp from_earmark({tag, attrs, children, _meta}),
    do: element(tag, decode_values(attrs), fn -> from_earmark(children) end, :block)

  defp parse_html(lines) do
    source = lines |> List.flatten() |> Enum.join("\n")

    case Floki.parse_fragment(source) do
      {:ok, nodes} -> from_floki(nodes)
      {:error, _reason} -> [source]
    end
  end

  defp from_floki(nodes) when is_list(nodes), do: Enum.flat_map(nodes, &from_floki/1)
  defp from_floki(text) when is_binary(text), do: [text]

  defp from_floki({tag, attrs, children}) when is_binary(tag),
    do: element(tag, attrs, fn -> from_floki(children) end, :inline)

  # Comments, doctypes, processing instructions.
  defp from_floki(_other), do: []

  defp element(tag, attrs, children, layout) do
    tag = String.downcase(tag)

    cond do
      tag in @dropped -> []
      tag in @tags -> [{tag, attributes(tag, attrs), join_texts(children.()), layout}]
      true -> children.()
    end
  end

  defp join_texts([a, b | rest]) when is_binary(a) and is_binary(b),
    do: join_texts([a <> b | rest])

  defp join_texts([node | rest]), do: [node | join_texts(rest)]
  defp join_texts([]), do: []

  # ── Attributes ──────────────────────────────────────────────────────

  defp attributes(tag, attrs) do
    allowed = Map.get(@attributes, tag, []) ++ @global_attributes

    attrs
    |> Enum.map(fn {name, value} -> {String.downcase(name), value} end)
    # A browser takes the first of two attributes with one name.
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.flat_map(fn {name, value} ->
      with true <- name in allowed,
           value when is_binary(value) <- value(name, tag, value) do
        [{name, value}]
      else
        _ -> []
      end
    end)
  end

  defp value("href", _tag, url) do
    case safe_url(url, @link_schemes) do
      {:ok, url} -> url
      :error -> @blocked_href
    end
  end

  defp value(name, _tag, url) when name in ~w(src poster) do
    case safe_url(url, @media_schemes) do
      {:ok, url} -> url
      :error -> nil
    end
  end

  # The classes Earmark writes itself. A free class could place an element
  # anywhere on the page.
  defp value("class", "code", classes) do
    classes = String.split(classes)

    case Enum.find(classes, &String.starts_with?(&1, "language-")) do
      "language-" <> language when language != "" -> "#{language} language-#{language}"
      _ -> if "inline" in classes, do: "inline"
    end
  end

  defp value("class", "hr", classes),
    do: classes |> String.split() |> Enum.find(&(&1 in ~w(thin medium thick)))

  # Column alignment, the one style Earmark writes.
  defp value("style", _tag, style) do
    if style in Enum.map(~w(left right center), &"text-align: #{&1};"), do: style
  end

  defp value("align", _tag, value), do: one_of(value, ~w(left right center justify))
  defp value("valign", _tag, value), do: one_of(value, ~w(top middle bottom baseline))
  defp value("dir", _tag, value), do: one_of(value, ~w(ltr rtl auto))
  defp value("preload", _tag, value), do: one_of(value, ~w(none metadata auto))

  defp value(name, _tag, value) when name in ~w(colspan rowspan span start value width height) do
    case Integer.parse(value) do
      {number, ""} when number in 0..9999 -> Integer.to_string(number)
      {number, "%"} when number in 0..100 and name in ~w(width height) -> "#{number}%"
      _ -> nil
    end
  end

  defp value(name, _tag, _value) when name in ~w(open reversed controls loop muted), do: name

  # Plain text: title, alt, lang, datetime, type.
  defp value(_name, _tag, value), do: value

  defp one_of(value, allowed) do
    value = String.downcase(value)
    if value in allowed, do: value
  end

  # ── Character references ────────────────────────────────────────────

  # A reference this does not know stays as written and is escaped later, so
  # the browser shows it and never decodes it.
  defp decode_values(attrs) do
    Enum.map(attrs, fn {name, value} ->
      {name, decode(value, ~r/&(?:#[0-9]{1,7};?|#[xX][0-9a-fA-F]{1,6};?|[A-Za-z][A-Za-z0-9]*;)/)}
    end)
  end

  defp decode_hex(text), do: decode(text, ~r/&#x[0-9a-fA-F]{1,6};?/)

  defp decode(text, references) do
    if String.contains?(text, "&") do
      Regex.replace(references, text, fn reference ->
        case Floki.Entities.decode(reference) do
          {:ok, decoded} -> decoded
          {:error, _} -> reference
        end
      end)
    else
      text
    end
  end

  # ── Writing ─────────────────────────────────────────────────────────

  @tight ~w(a code del em strong)

  defp write(nodes, level) when is_list(nodes), do: Enum.map(nodes, &write(&1, level))
  defp write(text, _level) when is_binary(text), do: Plug.HTML.html_escape_to_iodata(text)

  defp write({tag, attrs, children, layout}, level) do
    cond do
      tag in @void and layout == :inline ->
        open(tag, attrs)

      tag in @void ->
        [indent(level), open(tag, attrs), ?\n]

      layout == :inline or tag in @tight ->
        [open(tag, attrs), write(children, level), close(tag)]

      tag == "pre" ->
        [indent(level), open(tag, attrs), write(children, level), close(tag), ?\n]

      true ->
        [
          [indent(level), open(tag, attrs), ?\n],
          write(children, level + 1),
          [indent(level), close(tag), ?\n]
        ]
    end
  end

  defp open(tag, attrs), do: [?<, tag, Enum.map(attrs, &attribute/1), ?>]
  defp close(tag), do: ["</", tag, ?>]

  defp attribute({name, value}),
    do: [?\s, name, "=\"", Plug.HTML.html_escape_to_iodata(value), ?"]

  defp indent(level), do: List.duplicate("  ", level)
end
