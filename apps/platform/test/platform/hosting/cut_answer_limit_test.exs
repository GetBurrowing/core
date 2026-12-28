defmodule Platform.Hosting.CutAnswerLimitTest do
  @moduledoc """
  When a turn of cut-off answers is ended (task 01a29e24): the counts alone. The
  relay's side, with the mutants, is in
  `PlatformWeb.AgentLlmRelayWaitingTest`.
  """
  # The config and the table's owner are global.
  use ExUnit.Case, async: false

  alias Platform.Hosting.CutAnswerLimit

  @result %{"role" => "user", "content" => [%{"type" => "tool_result", "content" => "x"}]}
  @text %{"role" => "user", "content" => [%{"type" => "text", "text" => "Summarize."}]}

  setup do
    config = Application.get_env(:platform, CutAnswerLimit)

    on_exit(fn ->
      if config,
        do: Application.put_env(:platform, CutAnswerLimit, config),
        else: Application.delete_env(:platform, CutAnswerLimit)
    end)

    Application.delete_env(:platform, CutAnswerLimit)
    %{agent: Ecto.UUID.generate()}
  end

  defp ask(agent, ids, last \\ @result, thread \\ :main),
    do: CutAnswerLimit.check(agent, thread, ids, last)

  # Requests that go through, each with its answer: U cut, V broken, B a good tool
  # call, G a good answer without one.
  defp answers(agent, ids, letters, last \\ @result) do
    for letter <- String.graphemes(letters) do
      assert ask(agent, ids, last) == :ok, "ended at #{letter} of #{letters}"
      outcome = %{"U" => :cut, "V" => :broken, "B" => :tool_use, "G" => :other}[letter]
      assert CutAnswerLimit.ended({agent, :main}, outcome) == :ok
    end
  end

  test "the numbers are 6 and 20, and both are read per call", %{agent: agent} do
    assert CutAnswerLimit.config() == [max: 6, max_total: 20]
    answers(agent, ["a"], "UU")
    Application.put_env(:platform, CutAnswerLimit, max: 2)
    assert {:end_turn, %{row: 2, total: 2}} = ask(agent, ["a"])

    answers(agent, ["a"], "UBUBUB")
    Application.put_env(:platform, CutAnswerLimit, max_total: 3)
    assert {:end_turn, %{row: 0, total: 3}} = ask(agent, ["a"])
  end

  test "what ends a turn and what does not" do
    for {letters, ended?} <- [
          {"UUUUU", false},
          {"UUUUUU", true},
          {"UUUUUGU", true},
          {"UUUUUBU", false},
          {"UUUVUU", true},
          {"UUUUUVV", false},
          {"VVVVVV", false},
          {"VVVVVU", true},
          {String.duplicate("UB", 19) <> "U", true},
          {String.duplicate("UB", 19), false}
        ] do
      {agent, ids} = {Ecto.UUID.generate(), [Ecto.UUID.generate()]}
      answers(agent, ids, letters)
      assert match?({:end_turn, %{ids: ^ids}}, ask(agent, ids)) == ended?, letters
    end
  end

  test "broken streams are not in the total", %{agent: agent} do
    answers(agent, ["a"], String.duplicate("UVB", 19) <> "VVVB")
    assert ask(agent, ["a"]) == :ok
    answers(agent, ["a"], "U")
    assert {:end_turn, %{row: 1, total: 20}} = ask(agent, ["a"])
  end

  test "only a request in the tool loop, for both counts", %{agent: agent} do
    others = [
      @text,
      %{@result | "content" => @result["content"] ++ @text["content"]},
      %{"role" => "user", "content" => "a plain string"},
      %{"role" => "user", "content" => []},
      %{"role" => "user"},
      nil
    ]

    for letters <- ["UUUUUU", String.duplicate("UB", 19) <> "U"] do
      ids = [Ecto.UUID.generate()]
      answers(agent, ids, letters)
      for last <- others, do: assert(ask(agent, ids, last) == :ok, inspect(last))
      assert {:end_turn, _counts} = ask(agent, ids)
    end
  end

  test "twice the row ends any request, but not after a broken stream", %{agent: agent} do
    answers(agent, ["a"], String.duplicate("U", 11), @text)
    assert ask(agent, ["a"], @text) == :ok
    answers(agent, ["a"], "V", @text)
    assert ask(agent, ["a"], @text) == :ok
    answers(agent, ["a"], "U", @text)
    assert {:stop, %{ids: ["a"], row: 13, total: 12}} = ask(agent, ["a"], @text)
    # The total has no such end: its request must be in the tool loop.
    answers(agent, ["b"], String.duplicate("UB", 30), @text)
    assert ask(agent, ["b"], @text) == :ok
  end

  test "a new id starts both counts again; fewer or none do not", %{agent: agent} do
    answers(agent, ["a", "b"], "UUU")
    answers(agent, ["b"], "U")
    answers(agent, [], "U")
    answers(agent, ["b", "c"], "UUUUU")
    answers(agent, [], "U")
    # Every id that a request of the row carried.
    assert {:end_turn, %{ids: ["a", "b", "c"], row: 6, total: 6}} = ask(agent, [])

    # A first message after own work is new, too.
    answers(agent, [], "UUUUU")
    answers(agent, ["d"], "UUUUUU")
    assert {:end_turn, %{ids: ["d"]}} = ask(agent, ["d"])
  end

  test "a request with fewer ids takes none away: the end names both", %{agent: agent} do
    answers(agent, ["a", "b"], "UUU")
    answers(agent, ["b"], "UUU")
    assert {:end_turn, %{ids: ["a", "b"], row: 6}} = ask(agent, ["b"])
  end

  test "a new id without the older one starts the counts again, and the end names both", %{
    agent: agent
  } do
    answers(agent, ["a"], "UUUUU")
    answers(agent, ["b"], "UUUUUU")
    assert {:end_turn, %{ids: ["a", "b"], row: 6, total: 6}} = ask(agent, ["b"])
  end

  test "a row keeps the newest 50 ids", %{agent: agent} do
    ids = for n <- 1..60, do: "m#{n}"
    for id <- ids, do: answers(agent, [id], "U")
    # The oldest one left is no new message.
    answers(agent, ["m11"], "UUUUU")
    assert {:end_turn, %{ids: kept, row: 6}} = ask(agent, [])
    assert kept == Enum.drop(ids, 10)
  end

  test "a conversation that carries more than 50 ids is ended too", %{agent: agent} do
    ids = for n <- 1..60, do: "m#{n}"
    answers(agent, ["older"], "U")
    answers(agent, ids, "UUUUUU")
    assert {:end_turn, %{ids: kept, row: 6, total: 6}} = ask(agent, ids)
    assert kept == Enum.drop(ids, 10)
  end

  test "an ended turn leaves nothing behind", %{agent: agent} do
    for _ <- 1..2 do
      answers(agent, ["a"], "UUUUUU")
      assert {:end_turn, %{total: 6}} = ask(agent, ["a"])
    end

    answers(agent, ["b"], "UUUUUU")
    assert {:end_turn, %{ids: ["b"]}} = ask(agent, ["b"])
  end

  test "a sub-agent has its own row and nobody to tell", %{agent: agent} do
    for thread <- ["s1", "s2", :main], _ <- 1..5 do
      assert ask(agent, ["a"], @result, thread) == :ok
      CutAnswerLimit.ended({agent, thread}, :cut)
    end

    CutAnswerLimit.ended({agent, "s1"}, :cut)
    assert {:end_turn, %{ids: [], row: 6}} = ask(agent, ["a"], @result, "s1")
    assert ask(agent, ["a"], @result, "s2") == :ok
    assert ask(agent, ["a"]) == :ok
    # Another agent's counts are its own.
    assert ask(Ecto.UUID.generate(), ["a"]) == :ok
  end

  test "finish forgets the row and answers whom to tell", %{agent: agent} do
    answers(agent, ["a"], "U")
    answers(agent, ["b"], "UUUUU")
    key = {agent, :main}
    ids = CutAnswerLimit.turn_ids(key, ["b"])
    assert CutAnswerLimit.finish(key, ids) == ["a", "b"]
    assert CutAnswerLimit.turn_ids(key, ["b"]) == ["b"]
    assert ask(agent, ["b"]) == :ok
    assert CutAnswerLimit.finish({agent, "sub"}, ["b"]) == []
  end

  test "finish leaves the row when somebody has written since", %{agent: agent} do
    key = {agent, :main}
    answers(agent, ["a"], "U")
    ids = CutAnswerLimit.turn_ids(key, ["a"])
    answers(agent, ["a", "b"], "U")
    assert CutAnswerLimit.finish(key, ids) == ["a"]
    assert CutAnswerLimit.turn_ids(key, []) == ["a", "b"]
  end

  test "on Codex the tool loop ends with a call's output, developer messages left out", %{
    agent: agent
  } do
    developer = %{"type" => "message", "role" => "developer", "content" => []}
    user = %{"type" => "message", "role" => "user", "content" => [%{"type" => "input_text"}]}
    thread = {:codex, "t1"}

    for output <- ["function_call_output", "custom_tool_call_output"] do
      last = CutAnswerLimit.last_message([user, %{"type" => output}, developer])
      assert last == %{"type" => output}

      for _ <- 1..6 do
        assert ask(agent, ["a"], last, thread) == :ok
        CutAnswerLimit.ended({agent, thread}, :cut)
      end

      assert ask(agent, ["a"], user, thread) == :ok
      assert {:end_turn, %{ids: ["a"]}} = ask(agent, ["a"], last, thread)
    end
  end

  test "a call that is not counted has no thread" do
    assert CutAnswerLimit.ended(nil, :cut) == :ok
  end

  test "the last message, system messages left out" do
    system = %{"role" => "system", "content" => "a hook's note"}
    assert CutAnswerLimit.last_message([@text, @result, system, system]) == @result
    assert CutAnswerLimit.last_message([@result, @text]) == @text

    for none <- [[], [system], nil, "text", %{}, [1, "x", nil]],
        do: assert(CutAnswerLimit.last_message(none) == nil)
  end

  test "rows not touched for an hour go, others stay", %{agent: agent} do
    other = Ecto.UUID.generate()
    for id <- [agent, other], do: answers(id, ["a"], "UUUUUU")
    hours_ago = System.monotonic_time(:millisecond) - 61 * 60 * 1000
    true = :ets.update_element(CutAnswerLimit, {agent, :main}, {6, hours_ago})

    send(CutAnswerLimit, :prune)
    _ = :sys.get_state(CutAnswerLimit)
    assert ask(agent, ["a"]) == :ok
    assert {:end_turn, _counts} = ask(other, ["a"])
  end

  test "without the table there is no limit, and nothing raises", %{agent: agent} do
    answers(agent, ["a"], "UUUUUU")
    :ok = Supervisor.terminate_child(Platform.Supervisor, CutAnswerLimit)

    try do
      answers(agent, ["a"], String.duplicate("U", 30) <> "VBG")
    after
      {:ok, _pid} = Supervisor.restart_child(Platform.Supervisor, CutAnswerLimit)
    end

    # A restart forgets the counts, and then it counts again.
    answers(agent, ["a"], "UUUUUU")
    assert {:end_turn, _counts} = ask(agent, ["a"])
  end
end
