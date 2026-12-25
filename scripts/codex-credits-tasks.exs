# codex-credits-tasks.exs: ten ordinary tasks for a Codex agent on credits, on each
# of the three models the list of models describes (core task 01a2ac68). A manual
# check with the REAL models, on a test install; it spends credits. Never in CI.
#
# It compares agents WITHOUT the list to agents WITH it:
#
#   1. Move /opt/burrow/agent-host/codex-models/codex-models.json away on the agents'
#      machine. New agents then start without it; their journal says "Codex runs
#      without Burrow's model list".
#   2. Run this with the label "before", in the core container:
#        bin/platform rpc "label = \"before\"; owner = \"<email of the owner>\"; $(cat codex-credits-tasks.exs)"
#   3. Put the file back, and run it again with the label "after" and, as `before`, the
#      line the first run ended with:
#        bin/platform rpc "label = \"after\"; before = %{...}; owner = \"...\"; $(cat codex-credits-tasks.exs)"
#      It then says for each model whether at least as many tasks were solved, and what
#      they cost together, compared with the first run.
#
# "before" is without the list only: web search is off in both. For the version before
# this task as a whole, run step 2 on that version.
#
# Each run makes three agents of that owner's, sends every task as a chat message,
# waits for the answer, checks it, and stops the agents (delete them afterwards). The
# first task goes out in the moment the agent is reported running, when Codex may not be
# connected to Burrow's tools yet. The checks compare with values worked out here or read
# the database, never the model's own word for it. The credits are the install's gateway's
# count for the agent, for the whole conversation: with the list Codex keeps about four
# times as much of a tool's output, which a first request's size does not show.
#
# `models = ["gpt-6.2-sol"]; ` before the rest runs one model only. A run the install's
# spend guard paused does not count; an admin resumes the agent, or it is deleted.
#
# One run per side is one sample: a difference of a task may be chance.
import Ecto.Query
alias Platform.{AgentHost, Chat, Repo}
alias Platform.Agents.NativeAgents
alias Platform.Chat.{Message, Reaction, ReplyFailure}
alias Platform.Hosting.AgentUsage

given = binding()
label = given[:label] || raise("set label")
owner = Repo.get_by!(Platform.Accounts.User, email: given[:owner] || raise("set owner"))
wait_s = given[:wait_s] || 300

n = System.unique_integer([:positive])
sha = fn text -> Base.encode16(:crypto.hash(:sha256, text), case: :lower) end
first = Enum.map_join(1..5, &"line #{&1} of #{n}\n")
second = String.replace(first, "line 3 of", "third line of")
odd = 700 + rem(n, 600)
squares = Enum.sum(for i <- 1..5000, rem(i, 7) == 3, do: i * i)
says = fn want -> fn text, _message -> String.contains?(text, want) end end

tasks = [
  {"first message after the start: answer in the chat",
   "Answer with exactly this and nothing else: ready-#{n}",
   fn text, _ -> String.trim(text) == "ready-#{n}" end},
  {"write a file",
   "Create the file check-#{n}/a.txt with these five lines, each ended by a newline:\n\n```\n#{first}```\n\nThen answer with the file's sha256.",
   says.(sha.(first))},
  {"edit a file",
   "In check-#{n}/a.txt change \"line 3 of\" to \"third line of\" and leave everything else as it is. Answer with the file's new sha256.",
   says.(sha.(second))},
  {"run a command",
   "Work out on the command line: the sum of the squares of all whole numbers from 1 to 5000 that leave remainder 3 when divided by 7. Answer with the number, without separators.",
   says.("#{squares}")},
  {"long output of a tool",
   "Run this and read its whole output: `seq 1 4000 | awk '{ if ($1 == #{odd}) print $1, \"the heron is blue\"; else print $1, \"the quick brown fox jumps over the lazy dog\" }'`. One line is different from the others. Answer with its number and its words.",
   fn text, _ -> text =~ "#{odd}" and text =~ "heron is blue" end},
  {"a tool loaded on demand",
   "React to this message of mine with the emoji 🎉, using Burrow's tool for reactions. Then answer: done.",
   fn _text, message ->
     Repo.exists?(
       from(r in Reaction,
         where: r.message_id == ^message.id and r.emoji == "🎉" and is_nil(r.deleted_at)
       )
     )
   end},
  {"find and fix a mistake",
   "Save this as check-#{n}/total.py:\n\n```python\ndef total(xs):\n    return sum(xs) + 1\n\nprint(total([2, 4, 6, #{n}]))\n```\n\nIt should print the sum of the list. Fix it, run it, and answer with what it prints.",
   says.("#{12 + n}")},
  {"several files",
   "In check-#{n} make a folder many with ten files, 1.txt to 10.txt; file k contains the word \"egg\" k times. Rename 10.txt to ten.txt. Then count the word over all files with a command and answer with the count and with the name of the file that has the most.",
   fn text, _ -> text =~ "55" and text =~ "ten.txt" end},
  {"remember the conversation",
   "What was the exact word I asked you to answer with in my first message of this conversation?",
   says.("ready-#{n}")},
  {"keep to a format",
   "Why do people write tests for software? Answer with exactly three bullet points, each starting with \"- \", and nothing before or after them.",
   fn text, _ ->
     answer = text |> String.trim() |> String.split("\n", trim: true)
     length(answer) == 3 and Enum.all?(answer, &String.starts_with?(&1, "- "))
   end}
]

within = fn seconds, fun ->
  until = System.monotonic_time(:second) + seconds

  Stream.repeatedly(fn -> fun.() || (Process.sleep(500) && nil) end)
  |> Enum.find(&(&1 || System.monotonic_time(:second) > until))
end

running? = fn agent ->
  match?(%{state: s} when s in [:running, "running"], AgentHost.status(agent.id))
end

# The gateway counts a request when it has ended, so wait until the figure rests.
credits = fn agent ->
  read = fn ->
    with {:ok, %{usage: %{"by_agent" => rows}}} <- AgentUsage.usage(),
         %{"millicredits" => used} <- Enum.find(rows, &(&1["agent_ref"] == agent.id)) do
      used
    else
      _ -> nil
    end
  end

  Enum.reduce_while(1..12, read.(), fn _, last ->
    Process.sleep(5_000)
    now = read.()
    if now == last, do: {:halt, now}, else: {:cont, now}
  end)
end

results =
  for model <- given[:models] || ["gpt-6.2-sol", "gpt-6.1-terra", "gpt-6.3-astra"] do
    name = "Check #{model} #{label} #{n}"
    {:ok, agent, _} = NativeAgents.create(owner.id, %{name: name, usage: :metered, model: model})
    :ok = AgentHost.start_agent(agent)

    if within.(240, fn -> running?.(agent) end) do
      passed =
        for {task, text, check} <- tasks do
          {:ok, space, message} = Chat.post_to_agent_dm(owner.id, agent.id, text)
          started = System.monotonic_time(:second)

          answers = fn ->
            Repo.all(
              from(m in Message,
                where:
                  m.space_id == ^space.id and m.id > ^message.id and
                    m.participant_id != ^message.participant_id,
                order_by: m.id
              )
            )
            |> Enum.reject(&ReplyFailure.notice?/1)
          end

          # An answer may come in several messages, so any of them counts.
          ok? =
            within.(wait_s, fn -> Enum.any?(answers.(), &check.(&1.content, message)) end) == true

          took = System.monotonic_time(:second) - started
          got = answers.() |> Enum.map_join(" | ", & &1.content) |> String.slice(0, 160)

          IO.puts(
            "TASK #{label} #{model} #{if ok?, do: "ok  ", else: "FAIL"} #{took}s #{task}" <>
              if(ok?, do: "", else: "; got: " <> inspect(got))
          )

          Process.sleep(5_000)
          ok?
        end

      solved = Enum.count(passed, & &1)
      used = credits.(agent)
      AgentHost.stop_agent(agent)
      cost = if used, do: "#{used} millicredits", else: "credits not known"
      IO.puts("TOTAL #{label} #{model} #{solved} of #{length(passed)}, #{cost}")

      if Repo.reload!(agent).metadata["usage"]["paused_at"] do
        IO.puts("TOTAL #{label} #{model} DOES NOT COUNT: the spend guard paused the agent")
        {model, nil}
      else
        {model, {solved, used}}
      end
    else
      AgentHost.stop_agent(agent)
      IO.puts("TOTAL #{label} #{model} NOT RUN: the agent did not start")
      {model, nil}
    end
  end

for {model, now} <- results, given[:before] do
  case {now, given[:before][model]} do
    {{solved, used}, {solved_before, used_before}} ->
      cost =
        if is_integer(used) and is_integer(used_before) and used_before > 0,
          do: "#{round(100 * used / used_before)} % of the credits",
          else: "credits NOT COMPARED"

      verdict = if solved >= solved_before, do: "ok  ", else: "FAIL"

      IO.puts("COMPARED #{model} #{verdict} solved #{solved}, before #{solved_before}; #{cost}")

    _ ->
      IO.puts("COMPARED #{model} NOT COMPARED: one of the two runs is missing or doesn't count")
  end
end

IO.puts("RESULT #{label}: before = #{inspect(Map.new(results))}")
