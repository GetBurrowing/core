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
#   3. Put the file back, and run it again with the label "after".
#
# "before" is without the list only: web search is off in both. For the version before
# this task as a whole, run step 2 on that version.
#
# Each run makes three agents of that owner's, sends every task as a chat message,
# waits for the answer, checks it, and stops the agents (delete them afterwards). The
# checks compare with values worked out here or read the database, never the model's
# own word for it. One line per task, a total per model; what an agent cost is on the
# install's credits page.
import Ecto.Query
alias Platform.{AgentHost, Chat, Repo}
alias Platform.Agents.NativeAgents
alias Platform.Chat.{Message, Reaction, ReplyFailure}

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
  {"answer in the chat", "Answer with exactly this and nothing else: ready-#{n}",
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

for model <- ["gpt-6.2-sol", "gpt-6.1-terra", "gpt-6.3-astra"] do
  name = "Check #{model} #{label} #{n}"
  {:ok, agent, _} = NativeAgents.create(owner.id, %{name: name, usage: :metered, model: model})
  :ok = AgentHost.start_agent(agent)

  if within.(240, fn -> running?.(agent) end) do
    Process.sleep(5_000)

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

    IO.puts("TOTAL #{label} #{model} #{Enum.count(passed, & &1)} of #{length(passed)}")
  else
    IO.puts("TOTAL #{label} #{model} NOT RUN: the agent did not start")
  end

  AgentHost.stop_agent(agent)
end

:ok
