defmodule Platform.Chat.ReplyFailure.UnfinishedTurn do
  @moduledoc """
  What a model request says about the turn it belongs to: who has read a first
  "I'll read it" and is still owed the rest (task 01a29e21).

  A post by the agent counts as its answer (`Platform.Chat.ReplyFailure`). When
  the next model call is then refused for good, core cannot tell "I'll read it"
  from an answer by the post alone. The request can: it holds the whole turn. A
  post cannot contain what the agent learned afterwards, so WORK AFTER THE LAST
  POST MEANS THAT THE TURN WAS NOT FINISHED. Work is every tool but those in
  `@tidying`, also one called beside the post. A new tool therefore counts as
  work until it is put on that list: the worst is a line too many, not silence.

  Without such work the refused request may only have been the turn's end: every
  whole answer is followed by one. Nobody is told then, and `after_last_post`
  names the message, so that the relay can log how often it happens. "I'll look
  into it" whose very next request is refused is in there too.

  ## Whose turn

  The turn is everything since the agent last ended one: words without a tool,
  with a chat message after them. Older messages in the conversation are over. A
  post is to the message it names (`in_reply_to_message_id`) and to what the same
  person had written before it there, else to every earlier message of its space.
  After work:

    * is a message of the turn without any post, only such messages are owed: the
      work was for them, and those who have a post may have their whole answer;
    * else the newest ones the last post was to are.

  A reaction stands in for a post only when the turn has no post at all.

  A post this cannot see, such as one made inside `burrow_run`, leaves its
  message among those without one. Core's own record of posts decides first
  (`ReplyFailure.notify_failed_call/5`); this only adds to it.

  Reads both request shapes: `messages` (Claude) and `input` (Codex). Never
  raises: a shape it does not know says nothing.
  """

  # Tools by the last part of their name (`mcp__<server>__<tool>`).
  @posts ~w(burrow_reply burrow_reply_chunk burrow_reply_with_media
            suite_reply suite_reply_chunk suite_reply_with_media send_media)
  @reactions ~w(react)

  # What an agent does AFTER a whole answer. Nothing here fetches anything for
  # the person. Keep it short: what is missing costs a line too many.
  @tidying ~w(burrow_typing suite_typing memory_create memory_insert memory_str_replace
              task_ack intent_ack alarm_silence TodoWrite ToolSearch)

  @type t :: %{owed: [binary()], after_last_post: binary() | nil}

  @none %{owed: [], after_last_post: nil}

  @doc "Nothing known about the turn."
  @spec none() :: t()
  def none, do: @none

  @doc "The tools that are no work after an answer."
  @spec tidying() :: [String.t()]
  def tidying, do: @tidying

  @doc """
  Reads a decoded request body. Only the messages in `ids` count, those that
  still wait: one that has its line, or that nobody addressed to the agent, says
  nothing about the others.
  """
  @spec read(term(), [binary()]) :: t()
  def read(_body, []), do: @none

  def read(%{"messages" => messages}, ids) when is_list(messages),
    do: messages |> this_turn(&claude/1) |> judge(ids)

  def read(%{"input" => input}, ids) when is_list(input),
    do: input |> this_turn(&codex/1) |> judge(ids)

  def read(_body, _ids), do: @none

  # ── The events of a conversation ──────────────────────────────────────
  #
  # {:chat, [%{id, space, author}]}, the messages of one delivery; {:tool, name, input};
  # :words, something the agent said without calling a tool; :next, between the
  # tools it called at once and those it called after seeing what they returned.

  defp claude(%{"role" => "user", "content" => content}), do: chat(content)

  defp claude(%{"role" => "assistant", "content" => [_ | _] = blocks}) do
    case for %{"type" => type, "name" => name} = block
             when type in ["tool_use", "server_tool_use"] <- blocks,
             do: {:tool, last_part(name), block["input"]} do
      [] -> [:words]
      tools -> tools
    end
  end

  defp claude(%{"role" => "assistant"}), do: [:words]
  defp claude(_message), do: []

  defp codex(%{"role" => "user", "content" => content}), do: chat(content)
  defp codex(%{"role" => "assistant"}), do: [:words]

  defp codex(%{"type" => "function_call", "name" => name} = item),
    do: [{:tool, last_part(name), decoded(item["arguments"])}]

  # custom_tool_call, local_shell_call, web_search_call and the like.
  defp codex(%{"type" => type}) when is_binary(type) do
    cond do
      String.ends_with?(type, "_call") -> [{:tool, type, nil}]
      String.ends_with?(type, "_output") -> [:next]
      true -> []
    end
  end

  defp codex(_item), do: []

  defp chat(text) when is_binary(text), do: chat([%{"text" => text}])

  defp chat(blocks) when is_list(blocks) do
    case for %{"text" => text} when is_binary(text) <- blocks,
             [tag] <- Regex.scan(~r/<channel\s[^>]*>/, text),
             id = attribute(tag, "message_id"),
             do: %{id: id, space: attribute(tag, "space_id"), author: author(tag)} do
      [] -> [:next]
      messages -> [{:chat, messages}]
    end
  end

  defp chat(_content), do: []

  defp author(tag), do: attribute(tag, "author_id") || attribute(tag, "author")

  defp attribute(tag, name) do
    case Regex.run(~r/\s#{name}="([^"]+)"/, tag) do
      # The tag is part of a body of up to 32 MB: a copy lets go of it.
      [_, value] -> :binary.copy(value)
      nil -> nil
    end
  end

  defp decoded(arguments) when is_binary(arguments) do
    case Jason.decode(arguments) do
      {:ok, input} -> input
      _ -> nil
    end
  end

  defp decoded(_arguments), do: nil

  defp last_part(name) when is_binary(name), do: name |> String.split("__") |> List.last()
  defp last_part(_name), do: ""

  # ── The verdict ───────────────────────────────────────────────────────

  defp judge(turn, ids) do
    turn = posts_first(turn)
    # A reaction counts as a post only in a turn that has none.
    posts = if Enum.any?(turn, &tool?(&1, @posts)), do: @posts, else: @reactions

    turn
    |> Enum.with_index()
    |> Enum.reduce(%{messages: [], posts: 0, work?: false}, fn
      {{:chat, messages}, at}, acc -> chat(acc, messages, at, ids)
      {{:tool, name, input}, _at}, acc -> tool(acc, name, input, posts)
      {_event, _at}, acc -> acc
    end)
    |> verdict()
  end

  # Since the last chat message that came right after :words, or everything if none
  # did. Read from the end: the earlier turns can be many thousand messages. An item
  # is words, tools or a delivery, never two of them; its last event decides.
  defp this_turn(items, events) do
    items
    |> Enum.reverse()
    |> Enum.reduce_while([], fn item, turn ->
      found = events.(item)

      if List.last(found) == :words and match?([{:chat, _} | _], turn),
        do: {:halt, turn},
        else: {:cont, found ++ turn}
    end)
  end

  # Of the tools called at once, the posts first: a post cannot contain what a
  # tool beside it returned, wherever it stands.
  defp posts_first(turn) do
    turn
    |> Enum.chunk_by(&match?({:tool, _, _}, &1))
    |> Enum.flat_map(fn events ->
      {posts, others} = Enum.split_with(events, &tool?(&1, @posts ++ @reactions))
      posts ++ others
    end)
  end

  defp tool?({:tool, name, _input}, names), do: name in names
  defp tool?(_event, _names), do: false

  # Newest first. One that is delivered again keeps its place.
  defp chat(acc, messages, at, ids) do
    known = Enum.map(acc.messages, & &1.id)

    new =
      for %{id: id} = message <- messages,
          id in ids and id not in known,
          do: Map.merge(message, %{delivery: at, post: nil})

    %{acc | messages: new ++ acc.messages}
  end

  # `work?` starts again with every post: only what follows the last one counts.
  defp tool(acc, name, input, posts) do
    cond do
      name in posts ->
        %{messages: post(acc, name, input), posts: acc.posts + 1, work?: false}

      name in @tidying or name in @posts or name in @reactions ->
        acc

      true ->
        %{acc | work?: true}
    end
  end

  # Each message with the number of the last post to it.
  defp post(acc, name, input) do
    input = if is_map(input), do: input, else: %{}
    named = input["in_reply_to_message_id"] || input["message_id"]
    target = Enum.find(acc.messages, &(&1.id == named))

    for message <- acc.messages do
      to? =
        cond do
          name in @reactions -> message == target
          target -> before?(message, target)
          true -> input["space_id"] in [nil, message.space]
        end

      if to?, do: %{message | post: acc.posts + 1}, else: message
    end
  end

  # "Hey", then "can you read this?": a reply to the second is for both. The ids are
  # UUIDv7: their order is the order of the messages.
  defp before?(message, target) do
    message.id <= target.id and
      {message.space, message.author} == {target.space, target.author}
  end

  # Without any post core's own record decides alone.
  defp verdict(%{posts: 0}), do: @none

  defp verdict(acc) do
    {without, with_post} = Enum.split_with(acc.messages, &is_nil(&1.post))

    # Those of the newest delivery the last post was to.
    last =
      with_post
      |> Enum.filter(&(&1.post == acc.posts))
      |> Enum.chunk_by(& &1.delivery)
      |> List.first([])
      |> Enum.map(& &1.id)

    cond do
      acc.work? and without != [] -> %{@none | owed: Enum.map(without, & &1.id)}
      acc.work? -> %{@none | owed: last}
      without == [] -> %{@none | after_last_post: List.first(last)}
      true -> @none
    end
  end
end
