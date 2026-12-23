defmodule Platform.Agents.CarriedInstructions do
  @moduledoc """
  What an owner wrote into a native agent's instructions file, carried into the
  file of another harness (task 01a29f4c). Pure text: no database, no disk.
  `Platform.Agents.NativeAgents.set_harness/2` is the only caller.

  Until then a switch wrote the bare template, and what the owner had written
  stayed behind in the old harness's file.

  ## What is the owner's

  Everything that is not known to be Burrow's. Taking today's template off the
  front would not do: a file seeded by an older release has older wording, and
  all of it would pass for the owner's. So the text is split into blocks
  (headings, paragraphs, single list items, fenced code), and a block goes when
  it is one of

    * the wordings in `priv/agent_templates/known_blocks.sha256`: every wording
      the seeded files have had, today's included;
    * the two lines that name the agent and its harness, by their shape;
    * the character section made from the agent's stored `IDENTITY.md` and
      `SOUL.md`.

  In doubt a block stays: a doubled paragraph is better than a lost rule. A
  template heading stays while text of the owner's is under it; text after the
  template's end is under none of its headings.

  ## Where it goes

  After the new seed, under `heading/0`. On the next switch what is under that
  heading is the owner's as it stands, so switching back and forth doubles
  nothing.

  ## `@path` lines

  Claude Code loads the file such a line names; Codex reads the line as text. For
  a target that is not Claude Code a line that is only an import is replaced by
  the file, if the caller gave it: only files stored for this agent, never one
  from a disk or of another agent. Its own imports too, five deep, each file once.

  **An inlined file is a copy.** Editing the original afterwards changes nothing
  for the agent, and a switch back to Claude Code keeps the text and does not
  bring the line back.

  A file that is not there, or would make the text longer than `max_bytes/0`,
  is named in a plain sentence instead. `@BURROW_CONVENTIONS.md` always goes:
  the agent host gives every agent those itself.
  """

  alias Platform.Agents.NativeAgents

  @heading "## Your owner's instructions"
  @conventions "BURROW_CONVENTIONS.md"
  @character_files ["IDENTITY.md", "SOUL.md"]
  @max_depth 5

  # Codex reads 32 KiB of the work folder's AGENTS.md and drops the rest without
  # a word (measured, codex-cli 0.162.0).
  @codex_limit 32_768
  @max_bytes 32_000

  @known_path Path.expand("../../../priv/agent_templates/known_blocks.sha256", __DIR__)
  @external_resource @known_path
  @known @known_path
         |> File.read!()
         |> String.split("\n", trim: true)
         |> Enum.reject(&String.starts_with?(&1, "#"))
         |> MapSet.new()

  @heading_line ~r/\A {0,3}(\#{1,6})(?:\s|\z)/
  @item_line ~r/\A\s*(?:[-*+]|\d{1,9}[.)])\s/
  @fence_line ~r/\A\s*(`{3,}|~{3,})/
  @import_line ~r/\A\s*(?:(?:[-*+]|\d{1,9}[.)])\s+)?@(\S+)\s*\z/
  # Something that names a file, not a person or a package.
  @file_like ~r/\A[~.\/]|\.[A-Za-z0-9]+\z/
  @inlined ~w(.md .txt)
  # Longer than any block of a template: how far to look for one inside another.
  # Without it a paragraph of 2,000 lines takes seconds, inside the transaction.
  @block_lines 30

  @names_agent ~r/\AYou are .+, an agent on this \S+ install\. You run .+ on this server, as your own user, in your own work folder\.\z/

  @typedoc """
    * `:old` - the outgoing harness's stored file;
    * `:seed` - the new harness's file as it is seeded;
    * `:harness` - the new harness;
    * `:character` - the character section the old file may carry, or nil;
    * `:files` - this agent's stored files, key to text;
    * `:source_key`, `:target_key` - the two instructions files' keys.
  """
  @type input :: %{
          old: String.t(),
          seed: String.t(),
          harness: String.t(),
          character: String.t() | nil,
          files: %{String.t() => String.t()},
          source_key: String.t(),
          target_key: String.t()
        }

  @doc "The heading the owner's text is carried under."
  @spec heading() :: String.t()
  def heading, do: @heading

  @doc "The longest file imports are inlined into, in bytes."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc "How much of the file Codex reads, in bytes."
  @spec codex_limit() :: pos_integer()
  def codex_limit, do: @codex_limit

  @doc """
  The new instructions file: `seed`, and the owner's part of `old` under it. The
  seed itself, unchanged, when the owner wrote nothing.
  """
  @spec carry(input()) :: String.t()
  def carry(%{old: old, seed: seed} = input) do
    case old |> owner_text(input[:character]) |> imports(input) do
      "" -> seed
      text -> prefix(seed) <> text <> "\n"
    end
  end

  defp prefix(seed), do: String.trim_trailing(seed) <> "\n\n" <> @heading <> "\n\n"

  @doc "`text` before the carried section, and that section with its heading, or nil."
  @spec split(String.t()) :: {String.t(), String.t() | nil}
  def split(text) do
    case split_at_heading(text) do
      {before, nil} -> {before, nil}
      {before, carried} -> {before, @heading <> "\n" <> carried}
    end
  end

  @doc """
  What the owner wrote in `text`, imports untouched, "" for nothing.
  `character` is the character section that is not the owner's.
  """
  @spec owner_text(String.t(), String.t() | nil) :: String.t()
  def owner_text(text, character \\ nil) do
    {before, carried} = text |> String.replace("\r\n", "\n") |> split_at_heading()

    [before |> blocks() |> owners(character_hashes(character)) |> join(), trim(carried || "")]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
  end

  # The first such line outside fenced code.
  defp split_at_heading(text) do
    lines = String.split(text, "\n")

    lines
    |> with_fences()
    |> Enum.find_index(fn {line, fenced?} -> not fenced? and String.trim(line) == @heading end)
    |> case do
      nil ->
        {text, nil}

      at ->
        {before, [_heading | carried]} = Enum.split(lines, at)
        {Enum.join(before, "\n"), Enum.join(carried, "\n")}
    end
  end

  # ── Blocks ──────────────────────────────────────────────────────────

  # `%{kind: :heading | :item | :text | :fence, level: n | nil, lines: [...],
  # gap: blank lines before it}`.
  defp blocks(text) do
    text |> String.split("\n") |> with_fences() |> take_blocks(0, []) |> Enum.reverse()
  end

  defp take_blocks([], _gap, acc), do: acc

  defp take_blocks([{_fence, true} | _] = lines, gap, acc) do
    {fence, rest} = take_fence(lines)
    take_blocks(rest, 0, [block(:fence, fence, gap) | acc])
  end

  defp take_blocks([{line, false} | rest], gap, acc) do
    cond do
      blank?(line) ->
        take_blocks(rest, gap + 1, acc)

      level = heading_level(line) ->
        take_blocks(rest, 0, [%{block(:heading, [line], gap) | level: level} | acc])

      true ->
        {more, rest} = Enum.split_while(rest, &continues?/1)
        kind = if Regex.match?(@item_line, line), do: :item, else: :text
        take_blocks(rest, 0, [block(kind, [line | Enum.map(more, &elem(&1, 0))], gap) | acc])
    end
  end

  # Two fences may follow each other without a blank line: each ends at its own
  # closing line.
  defp take_fence([{open, true} | rest]) do
    [_, marks] = Regex.run(@fence_line, open)

    case Enum.split_while(rest, fn {line, fenced?} -> fenced? and not closes?(line, marks) end) do
      {body, [{close, true} | rest]} -> {[open | texts(body)] ++ [close], rest}
      {body, rest} -> {[open | texts(body)], rest}
    end
  end

  defp texts(lines), do: Enum.map(lines, &elem(&1, 0))

  defp block(kind, lines, gap), do: %{kind: kind, level: nil, lines: lines, gap: gap}

  defp continues?({line, fenced?}) do
    not (fenced? or blank?(line) or heading_level(line) != nil or Regex.match?(@item_line, line))
  end

  defp blank?(line), do: String.trim(line) == ""

  defp heading_level(line) do
    case Regex.run(@heading_line, line) do
      [_, marks] -> String.length(marks)
      nil -> nil
    end
  end

  # Each line with whether it belongs to fenced code, its two fences included.
  defp with_fences(lines) do
    {lines, _open} =
      Enum.map_reduce(lines, nil, fn line, open ->
        case {open, Regex.run(@fence_line, line)} do
          {nil, [_, marks]} -> {{line, true}, marks}
          {nil, nil} -> {{line, false}, nil}
          {marks, _} -> {{line, true}, if(closes?(line, marks), do: nil, else: marks)}
        end
      end)

    lines
  end

  defp closes?(line, marks) do
    line = String.trim(line)
    String.starts_with?(line, marks) and String.trim(line, String.first(marks)) == ""
  end

  # ── Whose block it is ───────────────────────────────────────────────

  @doc """
  The hashes a text's blocks have in `known_blocks.sha256`, with the block for
  each: how that list is made, and how a test says what is missing from it.
  """
  @spec block_hashes(String.t()) :: [{String.t(), String.t()}]
  def block_hashes(text) do
    for %{lines: lines} <- blocks(text), do: {hash(lines), Enum.join(lines, "\n")}
  end

  @doc "Is a block with this hash one of the seeded files' wordings?"
  @spec known?(String.t()) :: boolean()
  def known?(hash), do: MapSet.member?(@known, hash)

  @doc "Is this block the title or the line that names the agent and its harness?"
  @spec names_agent?(String.t()) :: boolean()
  def names_agent?(block), do: Regex.match?(@names_agent, squash(block))

  # Wrapping and indentation don't make it another block.
  defp hash(lines), do: :crypto.hash(:sha256, squash(lines)) |> Base.encode16(case: :lower)

  defp squash(lines) when is_list(lines), do: lines |> Enum.join(" ") |> squash()
  defp squash(text), do: text |> String.split() |> Enum.join(" ")

  defp character_hashes(nil), do: MapSet.new()
  defp character_hashes(section), do: section |> block_hashes() |> MapSet.new(&elem(&1, 0))

  defp owners(blocks, character) do
    blocks
    |> drop_title()
    |> Enum.flat_map(&judge(&1, character))
    |> drop_empty_headings()
  end

  # "# <Name>" is Burrow's when the line that names the agent follows it.
  defp drop_title([%{kind: :heading, level: 1}, %{lines: lines} | _] = [_title | rest] = blocks) do
    first = lines |> Enum.take(2) |> squash()
    if Regex.match?(@names_agent, first), do: rest, else: blocks
  end

  defp drop_title(blocks), do: blocks

  # `{:burrow, block}` and `{:owner, block}`. A line typed right under a
  # template's last line, or right over its first, joins that block: it is taken
  # out of it.
  defp judge(%{kind: :heading, lines: lines} = block, character) do
    hash = hash(lines)

    cond do
      MapSet.member?(character, hash) -> [{:character, block}]
      known?(hash) -> [{:burrow, block}]
      true -> [{:owner, block}]
    end
  end

  defp judge(%{lines: lines} = block, character) do
    burrows? = &(names_agent?(Enum.join(&1, " ")) or known?(hash(&1)) or member?(character, &1))

    cond do
      burrows?.(lines) ->
        [{:burrow, block}]

      block.kind == :fence ->
        [{:owner, block}]

      at =
          Enum.find(min(length(lines) - 1, @block_lines)..1//-1, &burrows?.(Enum.take(lines, &1))) ->
        {known, rest} = Enum.split(lines, at)

        [
          {:burrow, %{block | lines: known}}
          | judge(%{block | kind: :text, lines: rest, gap: 1}, character)
        ]

      at =
          Enum.find(
            max(length(lines) - @block_lines, 1)..(length(lines) - 1)//1,
            &burrows?.(Enum.drop(lines, &1))
          ) ->
        {rest, known} = Enum.split(lines, at)
        judge(%{block | lines: rest}, character) ++ [{:burrow, %{block | lines: known, gap: 1}}]

      true ->
        [{:owner, block}]
    end
  end

  defp member?(hashes, lines), do: MapSet.member?(hashes, hash(lines))

  # What is left, each with the blank lines before it. A template heading stays
  # when a block of the owner's is in its section; behind the last block of the
  # template there is no section left.
  defp drop_empty_headings(judged) do
    last =
      judged
      |> Enum.with_index()
      |> Enum.reduce(-1, fn
        {{:burrow, %{kind: kind}}, at}, _last when kind != :heading -> at
        _other, last -> last
      end)

    judged
    |> Enum.with_index()
    |> Enum.map(fn
      {{:owner, block}, _at} ->
        block

      {{:burrow, %{kind: :heading} = block}, at} ->
        if owners_section?(judged, block, at, last), do: block

      _burrows ->
        nil
    end)
  end

  defp owners_section?(judged, %{level: level}, at, last) do
    judged
    |> Enum.slice((at + 1)..max(last, at)//1)
    |> Enum.take_while(&(not match?({_, %{kind: :heading, level: l}} when l <= level, &1)))
    |> Enum.any?(&match?({:owner, _}, &1))
  end

  # Blank lines as the owner left them. Where a block of Burrow's was taken out
  # (nil) there is one, except between two items of what is now one list.
  defp join(blocks) do
    {text, _kind, _next?} =
      Enum.reduce(blocks, {"", nil, true}, fn
        nil, {text, kind, _next?} ->
          {text, kind, false}

        block, {"", _kind, _next?} ->
          {Enum.join(block.lines, "\n"), block.kind, true}

        block, {text, kind, next?} ->
          gap =
            if next? or (block.kind == :item and kind == :item),
              do: block.gap,
              else: max(block.gap, 1)

          {text <> String.duplicate("\n", gap + 1) <> Enum.join(block.lines, "\n"), block.kind,
           true}
      end)

    trim(text)
  end

  # Without the blank lines around it; an indented first line keeps its indent.
  defp trim(text), do: text |> String.trim_trailing() |> String.replace(~r/\A(?:[^\S\n]*\n)+/, "")

  # ── Imports ─────────────────────────────────────────────────────────

  defp imports(text, %{harness: "claude_code"}) do
    text
    |> each_import(:ok, fn path, line, state ->
      {if(key("", path) == @conventions, do: [], else: [line]), state}
    end)
    |> elem(0)
    |> trim()
  end

  defp imports(text, input) do
    # First every import as a sentence: what is left of the limit is what
    # files may take.
    seen = MapSet.new([@conventions, input.source_key | character_keys(input[:character])])
    {plain, _} = resolve(text, "", input, %{seen: seen, room: 0}, 1)
    room = @max_bytes - byte_size(prefix(input.seed)) - byte_size(plain)
    {full, _} = resolve(text, "", input, %{seen: seen, room: room}, 1)

    # The sentences inside an inlined file are not in the sum.
    if byte_size(prefix(input.seed)) + byte_size(full) < @max_bytes,
      do: trim(full),
      else: trim(plain)
  end

  # Their text is in the character section.
  defp character_keys(nil), do: []
  defp character_keys(_section), do: @character_files

  defp resolve(text, dir, input, state, depth) do
    each_import(text, state, fn path, _line, state ->
      key = key(dir, path)

      cond do
        key != nil and MapSet.member?(state.seen, key) ->
          {[], state}

        content = depth <= @max_depth && key && stored(key, input) ->
          inline(key, content, input, state, depth)

        true ->
          name(key, path, input, state)
      end
    end)
  end

  # In a sentence instead. The file this text goes into is not named in itself.
  defp name(nil, path, _input, state), do: {[sentence(path)], state}
  defp name(key, _path, %{target_key: key}, state), do: {[], state}

  defp name(key, _path, _input, state),
    do: {[sentence(key)], %{state | seen: MapSet.put(state.seen, key)}}

  defp inline(key, content, input, state, depth) do
    size = byte_size(content) + 2

    if size <= state.room do
      state = %{state | seen: MapSet.put(state.seen, key), room: state.room - size}
      {text, state} = resolve(content, Path.dirname(key), input, state, depth + 1)
      {["", trim(text), ""], state}
    else
      name(key, key, input, state)
    end
  end

  defp sentence(path), do: "Also read the file `#{path}`."

  # The new harness's own file is a seeded one too, from an earlier switch: only
  # the owner's part of it.
  defp stored(key, input) do
    case input.files[key] do
      text when is_binary(text) ->
        cond do
          Path.extname(key) not in @inlined -> nil
          key == input.target_key -> text |> owner_text(input[:character]) |> presence()
          true -> text |> trim() |> presence()
        end

      nil ->
        nil
    end
  end

  defp presence(""), do: nil
  defp presence(text), do: text

  # The stored key `path` names from a file in `dir`, or nil: outside the work
  # folder, or no key a stored file could have.
  defp key(dir, path) do
    if String.starts_with?(path, ["/", "~"]) do
      nil
    else
      (String.split(dir, "/") ++ String.split(path, "/"))
      |> Enum.reduce_while([], fn
        part, parts when part in ["", "."] -> {:cont, parts}
        "..", [] -> {:halt, nil}
        "..", [_ | parts] -> {:cont, parts}
        part, parts -> {:cont, [part | parts]}
      end)
      |> case do
        nil -> nil
        parts -> parts |> Enum.reverse() |> Enum.join("/") |> valid_key()
      end
    end
  end

  defp valid_key(key), do: if(NativeAgents.valid_file_key?(key), do: key)

  # `fun.(path, line, state)` gives the lines an import becomes.
  defp each_import(text, state, fun) do
    {lines, state} =
      text
      |> String.split("\n")
      |> with_fences()
      |> Enum.flat_map_reduce(state, fn {line, fenced?}, state ->
        case not fenced? && Regex.run(@import_line, line) do
          [_, path] ->
            if Regex.match?(@file_like, path), do: fun.(path, line, state), else: {[line], state}

          _ ->
            {[line], state}
        end
      end)

    {Enum.join(lines, "\n"), state}
  end
end
