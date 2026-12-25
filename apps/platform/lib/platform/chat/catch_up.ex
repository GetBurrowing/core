defmodule Platform.Chat.CatchUp do
  @moduledoc """
  What an agent reads right after its conversation was shortened (task
  01a2ac7d): the messages it had already received and still owes an answer.

  A Claude agent on credits shortens its history at about 70,000 tokens, also
  in the middle of an answer. The message it was answering and its chat's id
  are then only in a summary, and in the rig the reply never came. The agent
  host's hook asks `GET /api/runtime/catch_up` and Claude Code puts the text in
  front of the very next model call.

  ## Which messages

  The relay already stamps every delivered message a model call carried
  (`Platform.Chat.ReplyFailure.note_carried/2`), and that stamp is "received".
  There is no second record, and reading takes none away: the notices for
  unanswered messages depend on them (`Dedupe.list_waiting/2`). A message
  without the stamp is left out altogether, because it still arrives as usual.

  ## Answered

  Stricter than `ReplyFailure`'s rule, because here a wrong "answered" loses a
  reply:

    * replied: a reply of the agent names the message (`reply_to_message_id`);
    * perhaps: it posted in that chat after it had the message, without naming
      any. The message and those posts are both shown, and the agent decides.
      With Codex every answer is one of these: its reply tool can't name one;
    * reacted: its own reaction is on the message, and nothing else;
    * open: anything else.

  A message nobody addressed to the agent may rightly get no reply, so an open
  one is listed apart.

  The replies are named too, shortly: the call that sent one is gone from the
  history, the question often isn't, and an agent then answered the same message
  a second time (task 01a2adc3).

  But a reply is not the end of the work. "I'll look into it", an hour of work,
  and the shortening in the middle of it is the usual case, and a result that
  never comes is worse than a second reply. Core can't tell an announcement from
  an answer, so the text never calls a message done: it says what was posted,
  not to send that again, and to finish what was only announced. The same goes
  for a reaction. And only with nothing listed at all does it say that nothing
  is waiting.

  ## What core does not know

  The records live in memory for `Dedupe.waiting_ttl_ms/0`. So the text always
  says since when it speaks, and it never says that nothing is open beyond
  that. When core started later than that window and the agent is older than
  core's start, it says that it doesn't know, and to look the chats up.

  ## An agent on its owner's own plan

  Its model calls don't pass Burrow, so nobody knows which messages reached it
  (task 01a2adc3; Codex shortens on every plan). It gets only what is certain:
  the messages it answered, and those after which it posted in the same chat.
  Nothing is ever called open there, and the text never says that nothing is.

  ## What people wrote

  Names and messages are other people's text, and this text comes from Burrow.
  A name and a line of context are kept to one line (`one_line/1`), so nobody
  can write a heading there, and a name never looks like the agent's own
  "you". Only a listed message keeps its line breaks, inside its `<message>`,
  and no text can open or close a tag that means something here (`tame/1`).
  Nothing else in the text is written by a person: chats and threads are named
  by id, never by title.

  ## Size

  Claude Code cuts a hook's text at 10,000 characters. Open messages come
  first; what does not fit is counted at the end.
  """

  import Ecto.Query, only: [from: 2]

  alias Platform.Access
  alias Platform.Agents.{Agent, AgentRuntime, NativeLogin}
  alias Platform.Chat
  alias Platform.Chat.{Message, Participant, ReplyFailure}
  alias Platform.Chat.ReplyFailure.Dedupe
  alias Platform.Repo

  # Below Claude Code's 10,000, which it counts in UTF-16 units.
  @max_units 9_500
  # Kept free for the last lines.
  @reserved 900
  @open_chars 3_000
  @post_chars 600
  @recent_chars 400
  @recent 10
  # The latest messages with a reply, or a reaction, and how much of each text.
  # Enough of the question to go on with the work it asked for.
  @latest 5
  @asked_chars 400
  @reply_chars 200
  @name_chars 80

  @look_up "Burrow doesn't know whether you were answering someone before that. " <>
             "Look up the chats you were working in with space_get_messages before you " <>
             "go on, and answer what is still open there."

  @own_plan "Burrow can't see which other messages reached you. If you aren't sure what is " <>
              "still open, look up the chats you were working in with space_get_messages."

  @doc "The text for `runtime`'s agent. Read-only."
  @spec text(AgentRuntime.t()) :: String.t()
  def text(%AgentRuntime{agent_id: agent_id} = runtime) when is_binary(agent_id) do
    {started_at, records} = Dedupe.list_waiting(agent_id)
    scope = Access.Scope.for_runtime(runtime)

    if NativeLogin.metered?(Repo.get(Agent, agent_id)),
      do: relayed(records, started_at, agent_id, scope),
      else: own_plan(records, started_at, agent_id, scope)
  end

  defp own_plan(records, started_at, agent_id, scope) do
    items = records |> load(agent_id, scope) |> Enum.reject(&(&1.state == :open))
    render(items, since(started_at), :own_plan, %{agent_id: agent_id})
  end

  defp relayed(records, started_at, agent_id, scope) do
    {seen, unseen} = Enum.split_with(records, & &1.seen_at)

    seen
    |> load(agent_id, scope)
    |> render(since(started_at), knows?(started_at, agent_id), %{
      agent_id: agent_id,
      unseen: Enum.map(unseen, & &1.message_id),
      last_call: seen |> Enum.map(& &1.seen_at) |> Enum.max(DateTime, fn -> nil end)
    })
  end

  # ── What core knows ──────────────────────────────────────────────────

  defp window_start,
    do: DateTime.add(DateTime.utc_now(), -Dedupe.waiting_ttl_ms(), :millisecond)

  defp since(nil), do: DateTime.utc_now()
  defp since(started_at), do: Enum.max([started_at, window_start()], DateTime)

  defp knows?(nil, _agent_id), do: false

  defp knows?(started_at, agent_id) do
    DateTime.compare(started_at, window_start()) != :gt or
      Repo.exists?(from(a in Agent, where: a.id == ^agent_id and a.inserted_at > ^started_at))
  end

  # ── The messages ─────────────────────────────────────────────────────

  defp load(records, agent_id, scope) do
    records = Map.new(records, &{&1.message_id, &1})
    ids = Map.keys(records)

    messages =
      Repo.all(
        from(m in Message, where: m.id in ^ids and is_nil(m.deleted_at), order_by: [asc: m.id])
      )

    seats =
      for space_id <- messages |> Enum.map(& &1.space_id) |> Enum.uniq(),
          # The agent's own seat, and the same right `space_get_messages` asks for.
          %Participant{} = seat <- [Chat.get_agent_participant(space_id, agent_id)],
          Access.can?(scope, "chat.read", space_id),
          into: %{},
          do: {space_id, seat}

    for message <- messages, seat = seats[message.space_id], granted?(seat, message) do
      record = records[message.id]
      {state, posts} = state(message, record, seat)
      %{message: message, seat: seat, reason: record.reason, state: state, posts: posts}
    end
  end

  defp granted?(%Participant{history_visible_from: nil}, _message), do: true

  defp granted?(%Participant{history_visible_from: from}, message),
    do: DateTime.compare(message.inserted_at, from) != :lt

  defp state(message, %{seen_at: seen_at}, seat) do
    posts =
      Repo.all(
        from(m in Message,
          where:
            m.space_id == ^message.space_id and m.participant_id == ^seat.id and
              m.inserted_at > ^message.inserted_at and is_nil(m.deleted_at),
          order_by: [asc: m.id]
        )
      )

    unnamed =
      Enum.filter(posts, fn post ->
        # Without a mark: after the message was written.
        is_nil(named(post)) and
          DateTime.compare(post.inserted_at, seen_at || message.inserted_at) == :gt
      end)

    replies = Enum.filter(posts, &(named(&1) == message.id))

    cond do
      replies != [] -> {:replied, replies}
      unnamed != [] -> {:perhaps, unnamed}
      reacted?(message, seat) -> {:reacted, []}
      true -> {:open, []}
    end
  end

  defp named(%Message{metadata: metadata}), do: (metadata || %{})["reply_to_message_id"]

  # `Chat.list_reactions/1` leaves removed reactions out.
  defp reacted?(message, seat),
    do: Enum.any?(Chat.list_reactions(message.id), &(&1.participant_id == seat.id))

  # The chat, or the thread, around a listed message. A message that arrived
  # since the last model call is not here: it still reaches the agent.
  defp recent({space_id, thread_id}, seat, listed, context) do
    where = if thread_id, do: [thread_id: thread_id], else: [top_level_only: true]

    space_id
    |> Chat.list_messages([limit: @recent * 3, as_participant: seat] ++ where)
    |> Enum.reject(fn m ->
      m.id in listed or m.id in context.unseen or m.log_only or ReplyFailure.notice?(m) or
        (m.participant_id != seat.id and
           DateTime.compare(m.inserted_at, context.last_call) == :gt)
    end)
    |> Enum.take(@recent)
    |> Enum.reverse()
  end

  # ── The text ─────────────────────────────────────────────────────────

  defp render(items, since, knows?, context) do
    by_state = Enum.group_by(items, & &1.state)

    [replied, reacted, perhaps, open] =
      for s <- [:replied, :reacted, :perhaps, :open], do: by_state[s] || []

    waiting = Enum.filter(items, &(&1.state in [:perhaps, :open]))
    {asked, ambient} = Enum.split_with(open, &ReplyFailure.addressed_reason?(&1.reason))
    files = Chat.list_attachments_for_messages(Enum.map(waiting, & &1.message.id))

    head = "Your conversation was just shortened. This comes from Burrow, not from a person.\n"

    {[head], @max_units - @reserved - units(head),
     %{
       replied: max(length(replied) - @latest, 0),
       reacted: max(length(reacted) - @latest, 0)
     }}
    |> section(
      :open,
      "Messages you received and have not answered. They won't arrive again. Answer each one " <>
        "once, with burrow_reply: its space_id, and its message_id as in_reply_to_message_id. " <>
        "Carry nothing from one chat into another.",
      Enum.map(asked, &item(&1, files))
    )
    |> section(
      :open,
      "Messages you received that were not addressed to you. Answer one only if it needs you.",
      Enum.map(ambient, &item(&1, files))
    )
    |> section(
      :reacted,
      "You only reacted to these. If you still owe an answer, give it.",
      reacted |> Enum.take(-@latest) |> Enum.map(&line/1)
    )
    |> section(
      :replied,
      "You already posted these replies. Don't send the same again. If a reply only announced " <>
        "something, finish the work and send the result.",
      replied |> Enum.take(-@latest) |> Enum.map(&line/1)
    )
    |> section(:perhaps, perhaps_title(knows?), Enum.map(perhaps, &item(&1, files)))
    |> recents(if(knows? == :own_plan, do: [], else: waiting), context)
    |> finish(items, since, knows?)
  end

  # On an own plan the message may not have reached the agent yet.
  defp perhaps_title(:own_plan),
    do:
      "Perhaps answered: you posted in the same chat after these came in, without naming one. " <>
        "Compare before you answer one of them, and don't send the same again. If a post only " <>
        "announced something, finish the work and send the result."

  defp perhaps_title(_knows?),
    do:
      "Perhaps answered: you posted in the same chat afterwards, without naming the message. " <>
        "Read both, and answer only what your post didn't. Don't send the same again. If a post " <>
        "only announced something, finish the work and send the result."

  defp recents(acc, waiting, context) do
    listed = Enum.map(waiting, & &1.message.id)

    waiting
    |> Enum.uniq_by(&{&1.message.space_id, &1.message.thread_id})
    |> Enum.reduce(acc, fn %{message: m, seat: seat}, acc ->
      lines =
        for r <- recent({m.space_id, m.thread_id}, seat, listed, context) do
          who =
            if r.participant_id == seat.id,
              do: "you",
              else: ~s("#{attribute(r.author_display_name)}")

          "- #{clock(r.inserted_at)} #{who}: #{r.content |> one_line() |> cut(@recent_chars)}"
        end

      # Newest first into the budget, oldest first on the page.
      section(
        acc,
        :recent,
        "Recent messages around it, in the chat with space_id #{m.space_id}. For context only: " <>
          "don't answer anything from here.",
        lines,
        :newest
      )
    end)
  end

  defp item(%{message: m, posts: posts}, files) do
    thread = if m.thread_id, do: ~s( thread_id="#{m.thread_id}"), else: ""

    attached =
      case length(Map.get(files, m.id, [])) do
        0 -> ""
        n -> "\n(#{n} attached: read them with space_get_messages)"
      end

    message =
      ~s(<message space_id="#{m.space_id}" message_id="#{m.id}"#{thread} ) <>
        ~s(author="#{attribute(m.author_display_name)}" sent="#{clock(m.inserted_at)}">\n) <>
        cut(m.content, @open_chars) <> attached <> "\n</message>"

    [
      message
      | Enum.map(
          Enum.take(posts, -3),
          &("Your later post, already posted at #{clock(&1.inserted_at)}: " <>
              (&1.content |> one_line() |> cut(@post_chars)))
        )
    ]
    |> Enum.join("\n")
  end

  # One line for the question and one for the last reply, if any. The id stands without quotes:
  # the relay reads `message_id="..."` as a message the model is being handed.
  defp line(%{message: m, posts: replies}) do
    reply =
      case List.last(replies) do
        nil ->
          ""

        post ->
          "\n  Your reply, already posted at #{clock(post.inserted_at)}: " <>
            (post.content |> one_line() |> cut(@reply_chars, " …"))
      end

    "- message_id #{m.id} in space_id #{m.space_id}, from " <>
      ~s("#{attribute(m.author_display_name)}": ) <>
      (m.content |> one_line() |> cut(@asked_chars)) <> reply
  end

  # Adds the title and the entries that fit; counts the others.
  defp section(acc, kind, title, entries, keep \\ :oldest)
  defp section(acc, _kind, _title, [], _keep), do: acc

  defp section({parts, left, out}, kind, title, entries, keep) do
    title = "\n## " <> title <> "\n"
    ordered = if keep == :newest, do: Enum.reverse(entries), else: entries

    {taken, room} =
      Enum.reduce_while(ordered, {[], left - units(title)}, fn entry, {taken, room} ->
        need = units(entry) + 1
        if need <= room, do: {:cont, {[entry | taken], room - need}}, else: {:halt, {taken, room}}
      end)

    out =
      Map.update(
        out,
        kind,
        length(entries) - length(taken),
        &(&1 + length(entries) - length(taken))
      )

    if taken == [] do
      {parts, left, out}
    else
      page = if keep == :newest, do: taken, else: Enum.reverse(taken)
      {[Enum.join(page, "\n") <> "\n", title | parts], room, out}
    end
  end

  defp finish({parts, _left, out}, items, since, knows?) do
    left_out =
      case for {kind, n} <- out, n > 0, do: "#{n} #{label(kind)}" do
        [] ->
          nil

        some ->
          "Left out here for length: #{Enum.join(some, ", ")}. Read them with space_get_messages."
      end

    none =
      if items == [] and knows? == true,
        do: "No message that reached you since then is waiting for your answer."

    last = [
      left_out,
      if(knows? == :own_plan,
        do: "This covers messages written to you since #{clock(since)}.",
        else: "This covers messages that reached you since #{clock(since)}."
      ),
      none,
      case knows? do
        true -> "If you were working on something older, look it up with space_get_messages."
        false -> @look_up
        :own_plan -> @own_plan
      end
    ]

    IO.iodata_to_binary([
      Enum.reverse(parts),
      "\n",
      last |> Enum.reject(&is_nil/1) |> Enum.join("\n"),
      "\n"
    ])
  end

  defp label(:open), do: "unanswered"
  defp label(:perhaps), do: "perhaps answered"
  defp label(:replied), do: "with a reply of yours"
  defp label(:reacted), do: "with only a reaction of yours"
  defp label(:recent), do: "recent"

  defp clock(at), do: at |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  # A person's text can't open or close a tag that means something here: the
  # one it stands in, the one a message arrives in, or Claude Code's own.
  defp tame(text),
    do: String.replace(text, ~r{<(?=\s*/?\s*(?:message|channel|system-reminder))}iu, "&lt;")

  # Every kind of line break, not only \n, becomes a space.
  defp one_line(text), do: String.replace(text || "", ~r/[\s\p{Cc}\x{2028}\x{2029}]+/u, " ")

  defp cut(text, max, end_mark \\ " … (cut; the rest is in space_get_messages)") do
    text = tame(text || "")

    if String.length(text) > max,
      do: String.slice(text, 0, max) <> end_mark,
      else: text
  end

  defp attribute(text),
    do: text |> one_line() |> String.replace(~r/["<>]/, " ") |> String.slice(0, @name_chars)

  defp units(text),
    do: text |> :unicode.characters_to_binary(:utf8, {:utf16, :big}) |> byte_size() |> div(2)
end
