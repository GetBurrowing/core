defmodule Platform.Hosting.CodexAnswerTest do
  @moduledoc """
  What Codex gets of an answer that was cut at the output limit (task
  01a2ad97-697c): the stream alone. The relay's side is in
  `PlatformWeb.AgentLlmRelayCodexCutTest`.

  Mutants these name:

    * change any other reason too -> "every other reason" goes red;
    * hand a half call on -> "a half tool call is left out" goes red;
    * hold whole calls back too -> "a whole tool call goes on at once" goes red;
    * lose what waits when the stream just ends -> "the stream just ends" goes red;
    * keep the reasoning -> "lost reasoning" goes red;
    * end the turn after a whole call -> "a whole call, then a cut" goes red.
  """
  use ExUnit.Case, async: true

  alias Platform.Hosting.CodexAnswer

  @stopped "My last answer was cut off at the output limit, so I stopped here. " <>
             "I will not send the same long call again. " <>
             "Long content goes in several smaller parts, one call each."
  @went_on "The rest of this answer was cut off at the output limit. " <>
             "Long content goes in several smaller parts, one call each."

  defp event(type, data),
    do: "event: #{type}\ndata: #{Jason.encode!(Map.put(data, :type, type))}\n\n"

  defp created, do: event("response.created", %{response: %{id: "r"}})
  defp added(item), do: event("response.output_item.added", %{output_index: 0, item: item})
  defp done(item), do: event("response.output_item.done", %{output_index: 0, item: item})
  defp delta(text), do: event("response.output_text.delta", %{output_index: 0, delta: text})

  defp incomplete(reason \\ "max_output_tokens") do
    event("response.incomplete", %{
      response: %{
        id: "r",
        status: "incomplete",
        incomplete_details: %{reason: reason},
        usage: %{input_tokens: 10, output_tokens: 32_000}
      }
    })
  end

  defp completed,
    do: event("response.completed", %{response: %{id: "r", status: "completed", usage: %{}}})

  defp reasoning, do: done(%{type: "reasoning", id: "rs_1", encrypted_content: "x"})

  defp message(text),
    do: %{type: "message", role: "assistant", content: [%{type: "output_text", text: text}]}

  defp call(over \\ %{}) do
    Map.merge(
      %{
        type: "function_call",
        call_id: "c1",
        name: "exec_command",
        arguments: ~s({"cmd":"true"}),
        status: "completed"
      },
      over
    )
  end

  defp half_call, do: call(%{arguments: ~s({"cmd":"tr), status: "incomplete"})

  # Codex's stream, the verdict, and what was handed on with each piece.
  defp run(pieces) do
    {outs, {state, verdict}} =
      Enum.map_reduce(pieces, {CodexAnswer.new(), nil}, fn piece, {state, verdict} ->
        {out, state, now} = CodexAnswer.feed(state, piece)
        {IO.iodata_to_binary(out), {state, now || verdict}}
      end)

    left = IO.iodata_to_binary(CodexAnswer.close(state))
    {Enum.join(outs) <> left, verdict, outs}
  end

  defp events(stream) do
    for "event: " <> _ = part <- String.split(stream, "\n\n", trim: true) do
      ["event: " <> type, "data: " <> json] = String.split(part, "\n")
      data = Jason.decode!(json)
      assert data["type"] == type
      data
    end
  end

  # The finished items, as Codex puts them in its conversation.
  defp kept(stream) do
    for %{"type" => "response.output_item.done", "item" => item} <- events(stream) do
      case item do
        %{"type" => "message", "content" => [%{"text" => text}]} -> text
        %{"type" => type} -> type
      end
    end
  end

  test "an answer that ends properly is not changed, however it is split" do
    stream =
      created() <>
        reasoning() <> done(call()) <> ": ping\n\n" <> done(message("Hé!")) <> completed()

    for size <- [1, 7, 100, 100_000] do
      pieces = for <<piece::binary-size(size) <- stream>>, do: piece
      rest = binary_part(stream, size * length(pieces), rem(byte_size(stream), size))
      assert {^stream, :tool_use, _} = run(pieces ++ [rest])
    end

    text = created() <> done(message("Hi")) <> completed()
    assert {^text, :other, _} = run([text])
    # Windows line ends, and an end without its last blank line.
    crlf = String.replace(text, "\n", "\r\n")
    assert {^crlf, :other, _} = run([crlf])
    open = String.trim_trailing(text)
    assert {^open, nil, _} = run([open])
  end

  test "cut in the thinking, in text or before anything: the note, a proper end, the same usage" do
    for {before, texts} <- [
          {"", []},
          {reasoning(), ["reasoning"]},
          {reasoning() <> done(message("Half a")), ["reasoning", "Half a"]}
        ] do
      assert {stream, :end_turn, _} = run([created() <> before <> incomplete()])
      assert String.starts_with?(stream, created() <> before)
      assert kept(stream) == texts ++ [@stopped]
      refute stream =~ "response.incomplete"

      assert %{
               "type" => "response.completed",
               "response" => %{
                 "id" => "r",
                 "status" => "completed",
                 "end_turn" => true,
                 "incomplete_details" => nil,
                 "usage" => %{"input_tokens" => 10, "output_tokens" => 32_000}
               }
             } = List.last(events(stream))
    end
  end

  test "text whose item was still open is closed and kept; an empty one is not" do
    item = %{type: "message", id: "msg_1", role: "assistant", content: []}
    stream = created() <> added(item) <> delta("Half ") <> delta("a sen") <> incomplete()
    assert {out, :end_turn, _} = run([stream])
    assert kept(out) == ["Half a sen", @stopped]
    assert {out, :end_turn, _} = run([created() <> added(item) <> incomplete()])
    assert kept(out) == [@stopped]
  end

  test "every other reason, an unknown one and none at all go through unchanged" do
    for reason <- ["content_filter", "interrupted", "something_new", nil],
        before <- ["", done(half_call()), done(call())] do
      stream = created() <> before <> incomplete(reason)
      assert {^stream, nil, _} = run([stream]), inspect(reason)
    end

    bare = event("response.incomplete", %{response: %{id: "r"}})
    assert {^bare, nil, _} = run([bare])
    failed = event("response.failed", %{response: %{error: %{code: "server_error"}}})
    assert {^failed, nil, _} = run([failed])
  end

  test "a half tool call is left out, in every form a half one has" do
    for half <- [
          half_call(),
          # No status, or a wrong one: the arguments show it.
          Map.delete(half_call(), :status),
          %{half_call() | status: "completed"},
          # Whole JSON, but marked as cut.
          call(%{status: "incomplete"}),
          # Free text, where a half program can be a valid one.
          %{
            type: "custom_tool_call",
            call_id: "c",
            name: "exec",
            input: "a();",
            status: "incomplete"
          },
          %{type: "custom_tool_call", call_id: "c", name: "exec", input: "a();"}
        ],
        between <- ["", ": ping\n\n", event("keepalive", %{})] do
      assert {out, :end_turn, _} =
               run([created() <> reasoning() <> done(half) <> between <> incomplete()])

      assert kept(out) == ["reasoning", @stopped], inspect(half)
    end
  end

  test "a whole call, then a cut: the call goes on, the half one does not, and Codex goes on" do
    for {cut, texts} <- [
          {"", []},
          {done(message("Half a")), ["Half a"]},
          {done(half_call()), []},
          {reasoning(), ["reasoning"]}
        ] do
      assert {out, :cut, _} = run([created() <> done(call()) <> cut <> incomplete()])
      assert kept(out) == ["function_call"] ++ texts ++ [@went_on]
      assert %{"response" => response} = List.last(events(out))
      assert response["status"] == "completed"
      refute Map.has_key?(response, "end_turn")
    end
  end

  test "a whole tool call goes on at once, with the bytes that complete it" do
    free = %{
      type: "custom_tool_call",
      call_id: "c",
      name: "exec",
      input: "a();",
      status: "completed"
    }

    for whole <- [call(), Map.delete(call(), :status), call(%{arguments: ""}), free] do
      raw = done(whole)

      assert {_, _, ["", ^raw]} =
               run([binary_part(raw, 0, 40), binary_part(raw, 40, byte_size(raw) - 40)])
    end
  end

  test "a call that may be half goes on with the next item, or with a proper end" do
    free = %{type: "custom_tool_call", call_id: "c", name: "exec", input: "a();"}

    for item <- [free, half_call()], next <- [done(message("Hi")), completed()] do
      raw = done(item)
      rest = raw <> next
      assert {^rest, _, ["", ^rest]} = run([raw, next])
    end

    assert {_, :tool_use, _} = run([done(free), completed()])
  end

  test "the stream just ends: a whole call is not lost, a half one does not run" do
    free = %{type: "custom_tool_call", call_id: "c", name: "exec", input: "a();"}

    for item <- [call(), free] do
      raw = created() <> done(item)
      assert {^raw, nil, _} = run([raw])
    end

    before = created()
    assert {^before, nil, _} = run([created() <> done(half_call())])
  end

  test "an event longer than what is kept goes through, and the stream after it" do
    long = String.duplicate("x", 17 * 1024 * 1024)
    assert {out, nil, _} = run([created(), long, "\n\n", completed()])
    assert out == created() <> long <> "\n\n" <> completed()
  end

  test "lost reasoning is taken out of later requests, and no other" do
    decode = fn items -> items |> Jason.encode!() |> Jason.decode!() end
    r = %{type: "reasoning", encrypted_content: "x"}
    user = %{type: "message", role: "user", content: [%{type: "input_text", text: "hi"}]}
    output = %{type: "function_call_output", call_id: "c1", output: "ok"}

    for {input, expected} <- [
          {[user, r, message(@stopped), user], [user, message(@stopped), user]},
          {[r, r, message(@stopped)], [message(@stopped)]},
          {[r, call(), r, message(@went_on), output], [r, call(), message(@went_on), output]},
          # It has its item.
          {[r, message("Half a"), message(@stopped)], [r, message("Half a"), message(@stopped)]},
          {[r, call(), output, r, message("Done")], [r, call(), output, r, message("Done")]},
          # A person who quotes the note.
          {[r, %{user | content: [%{type: "input_text", text: @stopped}]}],
           [r, %{user | content: [%{type: "input_text", text: @stopped}]}]}
        ],
        do: assert(CodexAnswer.drop_lost_reasoning(decode.(input)) == decode.(expected))

    for none <- [nil, "text", []], do: assert(CodexAnswer.drop_lost_reasoning(none) == none)
  end

  test "core's own answer ends a turn and costs nothing" do
    stream = CodexAnswer.ended_turn()
    assert kept(stream) == [@stopped]
    assert %{"type" => "response.created"} = hd(events(stream))
    assert %{"response" => response} = List.last(events(stream))
    assert %{"status" => "completed", "end_turn" => true} = response
    assert %{"input_tokens" => 0, "output_tokens" => 0} = response["usage"]
  end
end
