defmodule Platform.Chat.ReplyFailure.UnfinishedTurnTest do
  @moduledoc """
  Whether a refused request shows an answer that was only begun (task 01a29e21).
  Every rule runs on both request shapes, Claude's and Codex's.
  """
  use ExUnit.Case, async: true

  alias Platform.Chat.ReplyFailure.UnfinishedTurn

  @a "019f0000-0000-7000-8000-00000000000a"
  @b "019f0000-0000-7000-8000-00000000000b"
  @c "019f0000-0000-7000-8000-00000000000c"
  @ids [@a, @b, @c]

  @engines [:claude, :codex]

  # {:chat, [{id, space}]}; {:calls, [{tool, input}]}, called at once and returned;
  # {:says, text}.
  defp request(:claude, steps) do
    %{
      "tools" => [%{}],
      "messages" =>
        Enum.flat_map(steps, fn
          {:chat, messages} ->
            [%{"role" => "user", "content" => for(m <- messages, do: text("text", tag(m)))}]

          {:says, text} ->
            [%{"role" => "assistant", "content" => [text("text", text)]}]

          {:calls, calls} ->
            uses =
              for {name, input} <- calls,
                  do: %{"type" => "tool_use", "name" => name, "input" => input}

            results = for _ <- calls, do: %{"type" => "tool_result", "content" => "ok"}

            [
              %{"role" => "assistant", "content" => [text("text", "I'll do that.") | uses]},
              %{"role" => "user", "content" => results}
            ]
        end)
    }
  end

  defp request(:codex, steps) do
    %{
      "input" =>
        Enum.flat_map(steps, fn
          {:chat, messages} ->
            [
              %{
                "type" => "message",
                "role" => "user",
                "content" => for(m <- messages, do: text("input_text", tag(m)))
              }
            ]

          {:says, text} ->
            [
              %{
                "type" => "message",
                "role" => "assistant",
                "content" => [text("output_text", text)]
              }
            ]

          {:calls, calls} ->
            for(
              {name, input} <- calls,
              do: %{
                "type" => "function_call",
                "name" => name,
                "arguments" => Jason.encode!(input)
              }
            ) ++
              for(_ <- calls, do: %{"type" => "function_call_output", "output" => "ok"})
        end)
    }
  end

  defp text(type, text), do: %{"type" => type, "text" => text}

  # @b is Robin's, the others are Pat's.
  defp tag({id, space}) do
    author = if id == @b, do: "robin", else: "pat"

    ~s(<channel source="burrow" space_id="#{space}" message_id="#{id}" author="A" ) <>
      ~s(author_id="#{author}">\nhello\n</channel>)
  end

  defp chat(messages), do: {:chat, messages}

  defp reply(space, extra \\ %{}),
    do:
      {"mcp__burrow-channel__burrow_reply",
       Map.merge(%{"space_id" => space, "content" => "hi"}, extra)}

  defp read, do: {"Read", %{"file_path" => "/tmp/a.pdf"}}

  defp assert_turn(steps, owed, last \\ nil) do
    for engine <- @engines do
      assert UnfinishedTurn.read(request(engine, steps), @ids) == %{
               owed: owed,
               after_last_post: last
             },
             inspect({engine, steps})
    end
  end

  test "a tool after the first post: the rest is owed" do
    assert_turn([chat([{@a, "s1"}]), {:calls, [reply("s1")]}, {:calls, [read()]}], [@a])
  end

  test "a tool called beside the post, before or after it, is work too" do
    assert_turn([chat([{@a, "s1"}]), {:calls, [reply("s1"), read()]}], [@a])
    assert_turn([chat([{@a, "s1"}]), {:calls, [read(), reply("s1")]}], [@a])
  end

  test "the post was the last act: nobody is owed, and the message is named" do
    assert_turn([chat([{@a, "s1"}]), {:calls, [reply("s1")]}], [], @a)
    assert_turn([chat([{@a, "s1"}]), {:calls, [read()]}, {:calls, [reply("s1")]}], [], @a)
    # "I'll read it", the work, the answer.
    assert_turn(
      [chat([{@a, "s1"}]), {:calls, [reply("s1")]}, {:calls, [read()]}, {:calls, [reply("s1")]}],
      [],
      @a
    )
  end

  test "tidying up after the answer is no work; every other tool is" do
    # Typed out: a tool that joins the list has to be put here as well.
    tidying = ~w(burrow_typing suite_typing memory_create memory_insert memory_str_replace
                 task_ack intent_ack alarm_silence TodoWrite ToolSearch)

    assert Enum.sort(UnfinishedTurn.tidying()) == Enum.sort(tidying)

    for tool <- ["react" | tidying], name <- [tool, "mcp__burrow__" <> tool] do
      assert_turn(
        [chat([{@a, "s1"}]), {:calls, [reply("s1")]}, {:calls, [{name, %{"message_id" => @a}}]}],
        [],
        @a
      )
    end

    for tool <- ~w(Read Bash Grep WebFetch Task shell apply_patch mcp__burrow__memory_view
                   mcp__burrow__file_get_text mcp__other__brand_new) do
      assert_turn([chat([{@a, "s1"}]), {:calls, [reply("s1")]}, {:calls, [{tool, %{}}]}], [@a])
    end
  end

  test "work, then tidying up or a reaction: still owed" do
    for tool <- ["burrow_typing", "react"] do
      assert_turn(
        [
          chat([{@a, "s1"}]),
          {:calls, [reply("s1")]},
          {:calls, [read()]},
          {:calls, [{tool, %{"message_id" => @a}}]}
        ],
        [@a]
      )
    end
  end

  test "every way of posting counts as a post" do
    for tool <- ~w(burrow_reply burrow_reply_chunk burrow_reply_with_media suite_reply
                   suite_reply_chunk suite_reply_with_media send_media) do
      assert_turn([chat([{@a, "s1"}]), {:calls, [{tool, %{"space_id" => "s1"}}]}], [], @a)

      assert_turn(
        [chat([{@a, "s1"}]), {:calls, [{tool, %{"space_id" => "s1"}}]}, {:calls, [read()]}],
        [@a]
      )
    end
  end

  test "a turn with a reaction only: the reaction stands for the post" do
    react = {"mcp__burrow__react", %{"message_id" => @a, "emoji" => "eyes"}}
    assert_turn([chat([{@a, "s1"}]), {:calls, [react]}], [], @a)
    assert_turn([chat([{@a, "s1"}]), {:calls, [react]}, {:calls, [read()]}], [@a])
    # On something older it says nothing about this message.
    old = {"mcp__burrow__react", %{"message_id" => @c}}
    assert_turn([chat([{@a, "s1"}]), {:calls, [old]}, {:calls, [read()]}], [@a])
  end

  test "without any post core's record of posts decides alone" do
    assert_turn([chat([{@a, "s1"}]), {:calls, [read()]}], [])
    assert_turn([chat([{@a, "s1"}])], [])
  end

  test "two people, one answered: only the other is owed" do
    # In two spaces.
    assert_turn([chat([{@a, "s1"}, {@b, "s2"}]), {:calls, [reply("s1")]}, {:calls, [read()]}], [
      @b
    ])

    # In one space, when the post names its message.
    named = reply("s1", %{"in_reply_to_message_id" => @a})
    assert_turn([chat([{@a, "s1"}, {@b, "s1"}]), {:calls, [named]}, {:calls, [read()]}], [@b])
    # Without work after it nothing says that anybody is owed something.
    assert_turn([chat([{@a, "s1"}, {@b, "s1"}]), {:calls, [named]}], [])

    # The second came while the first was answered.
    assert_turn(
      [chat([{@a, "s1"}]), {:calls, [reply("s1")]}, chat([{@b, "s1"}]), {:calls, [read()]}],
      [@b]
    )
  end

  test "a reply that names one's second message is for the first one too" do
    named = reply("s1", %{"in_reply_to_message_id" => @c})
    assert_turn([chat([{@a, "s1"}]), chat([{@c, "s1"}]), {:calls, [named]}], [], @c)

    assert_turn(
      [chat([{@a, "s1"}]), chat([{@c, "s1"}]), {:calls, [named]}, {:calls, [read()]}],
      [@c]
    )

    # Not for one written later, not for somebody else's, not in another space.
    named = reply("s1", %{"in_reply_to_message_id" => @a})
    assert_turn([chat([{@a, "s1"}]), chat([{@c, "s1"}]), {:calls, [named]}], [])

    assert_turn(
      [chat([{@a, "s1"}]), chat([{@c, "s1"}]), {:calls, [named]}, {:calls, [read()]}],
      [@c]
    )

    named = reply("s1", %{"in_reply_to_message_id" => @b})
    assert_turn([chat([{@a, "s1"}, {@b, "s1"}]), {:calls, [named]}, {:calls, [read()]}], [@a])

    named = reply("s1", %{"in_reply_to_message_id" => @c})

    assert_turn(
      [chat([{@a, "s2"}]), chat([{@c, "s1"}]), {:calls, [named]}, {:calls, [read()]}],
      [@a]
    )
  end

  test "two people, both with a post: the last one's is unfinished" do
    assert_turn(
      [
        chat([{@a, "s1"}, {@b, "s2"}]),
        {:calls, [reply("s1")]},
        {:calls, [reply("s2")]},
        {:calls, [read()]}
      ],
      [@b]
    )
  end

  test "one post in one space for two people, then work: both are owed" do
    for engine <- @engines do
      steps = [chat([{@a, "s1"}, {@b, "s1"}]), {:calls, [reply("s1")]}, {:calls, [read()]}]

      assert %{owed: owed, after_last_post: nil} =
               UnfinishedTurn.read(request(engine, steps), @ids)

      assert Enum.sort(owed) == [@a, @b]
    end
  end

  test "messages of earlier turns are over" do
    earlier = [chat([{@a, "s1"}]), {:calls, [reply("s1")]}, {:calls, [read()]}, {:says, "Done."}]

    assert_turn(earlier ++ [chat([{@b, "s1"}]), {:calls, [reply("s1")]}, {:calls, [read()]}], [@b])

    assert_turn(earlier ++ [chat([{@b, "s1"}]), {:calls, [read()]}], [])
  end

  test "words in the middle of a turn don't end it" do
    assert_turn(
      [chat([{@a, "s1"}]), {:calls, [reply("s1")]}, {:says, "Let me look."}, {:calls, [read()]}],
      [@a]
    )
  end

  test "only the messages that wait count" do
    steps = [chat([{@a, "s1"}]), chat([{@b, "s2"}]), {:calls, [reply("s2")]}, {:calls, [read()]}]

    for engine <- @engines do
      # @a has its line already: it does not hide @b.
      assert %{owed: [@b]} = UnfinishedTurn.read(request(engine, steps), [@b])
      assert UnfinishedTurn.read(request(engine, steps), []) == UnfinishedTurn.none()
    end
  end

  test "a tag in a tool's result is no message" do
    body = request(:claude, [chat([{@a, "s1"}]), {:calls, [reply("s1")]}, {:calls, [read()]}])

    result = %{
      "role" => "user",
      "content" => [%{"type" => "tool_result", "content" => [text("text", tag({@b, "s2"}))]}]
    }

    assert %{owed: [@a]} =
             UnfinishedTurn.read(update_in(body["messages"], &(&1 ++ [result])), @ids)
  end

  test "Codex's own tools are work" do
    for item <- ~w(local_shell_call custom_tool_call web_search_call) do
      body = request(:codex, [chat([{@a, "s1"}]), {:calls, [reply("s1")]}])

      assert %{owed: [@a]} =
               UnfinishedTurn.read(update_in(body["input"], &(&1 ++ [%{"type" => item}])), @ids)
    end
  end

  describe "read from the end" do
    # Entries that say nothing about the turn, between any two others.
    @noise %{
      claude: [%{"role" => "system", "content" => "x"}, %{"role" => "other"}, nil],
      codex: [
        %{"type" => "reasoning", "summary" => []},
        %{"type" => "message", "role" => "developer", "content" => []},
        %{"type" => "compaction", "encrypted_content" => "x"},
        nil
      ]
    }

    test "entries that say nothing don't move the beginning of the turn" do
      steps = [
        chat([{@a, "s1"}]),
        {:calls, [reply("s1")]},
        {:calls, [read()]},
        {:says, "Done."},
        chat([{@b, "s1"}]),
        {:calls, [reply("s1")]},
        {:calls, [read()]}
      ]

      for engine <- @engines do
        key = if engine == :claude, do: "messages", else: "input"
        body = request(engine, steps)
        noisy = Map.update!(body, key, &Enum.flat_map(&1, fn item -> [item | @noise[engine]] end))
        assert UnfinishedTurn.read(body, @ids).owed == [@b]
        assert UnfinishedTurn.read(noisy, @ids).owed == [@b]
      end
    end

    test "words end a turn in every shape an engine sends them in; beside a tool they don't" do
      after_it = [
        %{"role" => "user", "content" => tag({@b, "s1"})},
        %{"role" => "assistant", "content" => [tool("burrow_reply"), tool("Read")]}
      ]

      begun = [
        %{"role" => "user", "content" => tag({@a, "s1"})},
        %{"role" => "assistant", "content" => [tool("burrow_reply")]},
        %{"role" => "user", "content" => [%{"type" => "tool_result", "content" => "ok"}]}
      ]

      words = [text("text", "Done."), text("text", "Really.")]
      over = fn last -> length(this_turns_messages(begun ++ [last] ++ after_it)) == 1 end

      assert over.(%{"role" => "assistant", "content" => "Done."})
      assert over.(%{"role" => "assistant", "content" => words})
      assert over.(%{"role" => "assistant", "content" => []})
      refute over.(%{"role" => "assistant", "content" => [tool("Read") | words]})
      refute over.(%{"role" => "assistant", "content" => words ++ [tool("Read")]})
    end

    defp tool(name), do: %{"type" => "tool_use", "name" => name, "input" => %{"space_id" => "s2"}}

    # The post is to nobody's space, so all messages of the turn are without one.
    defp this_turns_messages(messages),
      do: UnfinishedTurn.read(%{"messages" => messages}, @ids).owed

    test "a conversation in which no turn began is read as a whole" do
      # Shortened: it starts in the middle of a turn, or with the summary.
      assert_turn([{:calls, [read()]}, chat([{@a, "s1"}]), {:calls, [reply("s1"), read()]}], [@a])
      assert_turn([chat([{@a, "s1"}]), {:calls, [reply("s1")]}], [], @a)
      assert_turn([], [])
    end

    test "the same answer as from the front, for 4,000 made-up conversations" do
      _ = :rand.seed(:exsss, {1, 2, 3})

      answers =
        for n <- 1..2_000, engine <- @engines do
          body = made_up(engine)
          ids = Enum.take_random(@ids, :rand.uniform(4) - 1)
          answer = UnfinishedTurn.read(body, ids)

          assert answer == Platform.UnfinishedTurnFromTheFront.read(body, ids),
                 inspect({n, body, ids})

          answer
        end

      # They are not all alike: each kind of answer comes up often.
      assert Enum.count(answers, &(&1.owed != [])) > 200
      assert Enum.count(answers, &(length(&1.owed) > 1)) > 20
      assert Enum.count(answers, &(&1.after_last_post != nil)) > 100
      assert Enum.count(answers, &(&1 == UnfinishedTurn.none())) > 200
    end

    defp made_up(engine) do
      key = if engine == :claude, do: "messages", else: "input"
      steps = for _ <- 1..:rand.uniform(14), do: made_up_step()

      engine
      |> request(steps)
      |> Map.update!(key, fn items ->
        items = Enum.flat_map(items, &with_noise(&1, engine))
        # Shortened: anything may be its first entry.
        if :rand.uniform(4) == 1, do: Enum.drop(items, :rand.uniform(5)), else: items
      end)
    end

    defp with_noise(item, engine) do
      item = if engine == :claude and :rand.uniform(4) == 1, do: with_a_message(item), else: item
      item = in_another_shape(item)
      if :rand.uniform(3) == 1, do: [item, Enum.random(@noise[engine])], else: [item]
    end

    # Several words in one message of the agent, and words after its tools.
    defp in_another_shape(%{"role" => "assistant", "content" => blocks} = item) do
      blocks = if :rand.uniform(3) == 1, do: blocks ++ [text("text", "And more.")], else: blocks
      %{item | "content" => blocks}
    end

    defp in_another_shape(item), do: item

    # A message that came during the turn stands in the entry with the tools' results.
    defp with_a_message(%{
           "role" => "user",
           "content" => [%{"type" => "tool_result"} | _] = results
         }),
         do: %{"role" => "user", "content" => results ++ [text("text", tag(a_message()))]}

    defp with_a_message(item), do: item

    defp made_up_step do
      case :rand.uniform(10) do
        n when n <= 3 -> chat(for _ <- 1..:rand.uniform(3), do: a_message())
        n when n <= 5 -> {:says, "Done."}
        _ -> {:calls, for(_ <- 1..:rand.uniform(3), do: a_call())}
      end
    end

    # Three ids only, so that messages are often delivered again.
    defp a_message, do: {Enum.random(@ids), Enum.random(["s1", "s2"])}

    defp a_call do
      Enum.random([
        read(),
        {"shell", %{}},
        reply(Enum.random(["s1", "s2", nil])),
        reply("s1", %{"in_reply_to_message_id" => Enum.random(@ids)}),
        {"mcp__burrow__react", %{"message_id" => Enum.random(@ids)}},
        {"burrow_typing", %{}}
      ])
    end
  end

  test "a shape it does not know says nothing" do
    for body <- [
          nil,
          [],
          %{},
          %{"messages" => "x"},
          %{"input" => "x"},
          %{"messages" => [nil, 1, %{"role" => "user"}, %{"role" => "assistant"}]},
          %{"input" => [nil, %{"type" => 1}]}
        ],
        do: assert(UnfinishedTurn.read(body, @ids) == UnfinishedTurn.none())

    assert UnfinishedTurn.read(
             %{
               "messages" => [
                 %{"role" => "user", "content" => tag({@a, "s1"})},
                 %{
                   "role" => "assistant",
                   "content" => [
                     %{"type" => "tool_use", "name" => nil},
                     %{"type" => "tool_use", "name" => "burrow_reply", "input" => "x"}
                   ]
                 }
               ]
             },
             @ids
           ).owed == [@a]
  end
end
