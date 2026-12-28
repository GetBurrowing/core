defmodule Platform.Chat.ReplyFailure.CutAnswerTest do
  @moduledoc """
  Was an answer cut off with nothing left for the engine to do (task 01a29e0c)?

  Mutant: ignore `tool_use` -> "a tool call" goes red.

  And how it ended, for `Platform.Hosting.CutAnswerLimit` (task 01a29e24).
  Mutant: a cut answer with a tool call is `:tool_use` -> "how it ended" goes red.
  """
  use ExUnit.Case, async: true

  alias Platform.Chat.ReplyFailure.CutAnswer

  @thinking %{"type" => "thinking", "thinking" => ""}
  @text %{"type" => "text", "text" => ""}
  @tool %{"type" => "tool_use", "id" => "toolu_1", "name" => "Write", "input" => %{}}

  # The events of one streamed answer, as Anthropic sends them.
  defp events(blocks, stop_reason, output_tokens \\ 16_384) do
    [%{"type" => "message_start", "message" => %{"type" => "message", "stop_reason" => nil}}] ++
      Enum.flat_map(blocks, fn block ->
        [
          %{"type" => "content_block_start", "index" => 0, "content_block" => block},
          %{"type" => "content_block_delta", "index" => 0, "delta" => %{"type" => "text_delta"}},
          %{"type" => "content_block_stop", "index" => 0}
        ]
      end) ++
      [
        %{
          "type" => "message_delta",
          "delta" => %{"stop_reason" => stop_reason, "stop_sequence" => nil},
          "usage" => %{"output_tokens" => output_tokens}
        },
        %{"type" => "message_stop"}
      ]
  end

  defp cut?(events), do: events |> read() |> CutAnswer.cut?()
  defp outcome(events), do: events |> read() |> CutAnswer.outcome()
  defp read(events), do: Enum.reduce(events, CutAnswer.new(), &CutAnswer.read(&2, &1))

  # The same answer, not streamed.
  defp json(blocks, stop_reason),
    do: [%{"type" => "message", "content" => blocks, "stop_reason" => stop_reason}]

  test "thinking, text, both or nothing, stopped for lack of room" do
    for blocks <- [[@thinking], [@text], [@thinking, @text], []],
        reason <- ["max_tokens", "model_context_window_exceeded"] do
      assert cut?(events(blocks, reason)), inspect({blocks, reason})
      assert cut?(json(blocks, reason)), inspect({blocks, reason})
    end
  end

  test "a tool call, whole or cut, first or last: the engine goes on" do
    for blocks <- [[@tool], [@tool, @text], [@thinking, @tool]] do
      refute cut?(events(blocks, "max_tokens")), inspect(blocks)
      refute cut?(json(blocks, "max_tokens")), inspect(blocks)
    end
  end

  test "any other end is no cut" do
    for reason <- ["end_turn", "tool_use", "stop_sequence", "refusal", "pause_turn", nil] do
      refute cut?(events([@text], reason)), inspect(reason)
      refute cut?(json([@text], reason)), inspect(reason)
    end
  end

  test "how it ended: cut with or without a tool call, a tool call, anything else" do
    for {blocks, reason, outcome} <- [
          {[@thinking], "max_tokens", :cut},
          {[@tool], "max_tokens", :cut},
          {[@tool, @text], "model_context_window_exceeded", :cut},
          {[@tool], "tool_use", :tool_use},
          {[@text, @tool], "end_turn", :tool_use},
          {[@text], "end_turn", :other},
          {[@text], "refusal", :other},
          {[], nil, :other}
        ],
        answer <- [events(blocks, reason), json(blocks, reason)] do
      assert outcome(answer) == outcome, inspect({blocks, reason})
    end
  end

  test "the number of tokens says nothing" do
    for tokens <- [1, 16_384, 32_000, 128_000] do
      assert cut?(events([@text], "max_tokens", tokens))
      refute cut?(events([@text], "end_turn", tokens))
    end
  end

  test "what is no answer is ignored" do
    for event <- [nil, [], "text", 1, %{}, %{"type" => "ping"}, %{"type" => "message_delta"}],
        do: refute(cut?([event]))

    refute cut?([%{"type" => "message", "stop_reason" => "end_turn", "content" => "text"}])
  end
end
