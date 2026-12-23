defmodule PlatformWeb.AgentLlmAnswerStartTest do
  @moduledoc """
  Task 01a29e21: when an answer has begun. The examples are data, the same file in the
  usage gateway's repository, which has the same rule.
  """
  use ExUnit.Case, async: true

  alias PlatformWeb.AgentLlmAnswerStart, as: AnswerStart

  @path "test/fixtures/gateway/answer_start_examples.json"
  @external_resource @path
  @file_ File.read!(@path)
  @examples Jason.decode!(@file_)["examples"]

  # The gateway's test holds the same sum. Change the file in both repositories.
  @sha256 "f51a40b99bd6f2ca2fe793fdd9d9556f15042e9b5f415f23466ce94cb28aa2e7"

  test "the examples are the ones the gateway is tested with" do
    assert Base.encode16(:crypto.hash(:sha256, @file_), case: :lower) == @sha256
  end

  defp body(example) do
    Enum.map_join(example["body"], fn
      %{"repeat" => text, "times" => n} -> String.duplicate(text, n)
      text -> text
    end)
  end

  defp bodies(%{"both_line_ends" => true} = example),
    do: [body(example), String.replace(body(example), "\n", "\r\n")]

  defp bodies(example), do: [body(example)]

  defp fed(example, pieces) do
    Enum.reduce_while(pieces, {:waiting, AnswerStart.new()}, fn piece, {:waiting, start} ->
      case AnswerStart.feed(start, example["status"], example["content_type"], piece) do
        {:waiting, _} = waiting -> {:cont, waiting}
        :begun -> {:halt, :begun}
      end
    end)
    |> case do
      :begun -> "begun"
      {:waiting, _} -> "waiting"
    end
  end

  defp chunks(body, size) when byte_size(body) <= size, do: [body]

  defp chunks(body, size) do
    <<chunk::binary-size(^size), rest::binary>> = body
    [chunk | chunks(rest, size)]
  end

  # Every place for a short body; for a long one the ends and around 64 KB.
  defp places(size) when size < 3_000, do: 1..(size - 1)//1

  defp places(size),
    do: for(n <- [1, 2, 3, 40_000, 65_535, 65_536, 65_537, size - 2, size - 1], n < size, do: n)

  for {example, n} <- Enum.with_index(@examples) do
    @example example
    test "#{n + 1}, #{example["provider"]}: #{example["name"]} (#{example["expect"]})" do
      for body <- bodies(@example), body != "" do
        assert fed(@example, [body]) == @example["expect"]

        for n <- places(byte_size(body)) do
          <<one::binary-size(^n), two::binary>> = body
          assert {n, fed(@example, [one, two])} == {n, @example["expect"]}
        end

        # Byte by byte; a long one in many chunks.
        for size <- if(byte_size(body) < 3_000, do: [1], else: [997, 1_448, 65_536]) do
          assert {size, fed(@example, chunks(body, size))} == {size, @example["expect"]}
        end
      end
    end
  end

  test "no more than 64 KB of a line is kept, nothing of what is read past, line after line" do
    long = fn type ->
      ~s(data: {"type":"#{type}","a":") <> String.duplicate("x", 5_000_000) <> ~s("}\n\n)
    end

    sizes =
      (long.("response.created") <> long.("response.in_progress"))
      |> chunks(10_000)
      |> Enum.scan(AnswerStart.new(), fn chunk, start ->
        {:waiting, start} = AnswerStart.feed(start, 200, "text/event-stream", chunk)
        start
      end)
      |> Enum.map(&:erlang.external_size/1)

    assert Enum.max(sizes) < 66_000
    # While a line is read past, and after both.
    assert Enum.at(sizes, 400) < 100
    assert List.last(sizes) < 100
  end

  test "every kind of line and every provider is there, with both results" do
    by = Enum.group_by(@examples, & &1["expect"], & &1["provider"])
    assert Map.keys(by) == ["begun", "waiting"]
    for provider <- ~w(anthropic openai openrouter), {_, all} <- by, do: assert(provider in all)
    # Google sends nothing that is no beginning.
    assert "google" in by["begun"]
  end
end
