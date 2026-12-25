defmodule Platform.Chat.ReplyFailure do
  @moduledoc """
  A visible notice when an agent could not reply to a message addressed to it
  (task 01a10322 stage 1).

  Before this, every failure branch in `Platform.Chat.AgentResponder` ended in
  a log line: the person who asked saw nothing, and could not tell a slow agent
  from a stopped one. `notify/2` posts ONE `content_type: "system"` message
  into the space, authored by the space's system participant, with metadata

      %{"kind" => "reply_failure", "agent_id" => ..., "message_id" => ...,
        "cause" => "needs_login" | "stopped" | "crashed" | "unknown" | ...}

  and the two lines of copy from the design canvas
  (01a10325-8f2d-7001-b858-b92639451ceb), verbatim:

    * line 1: "<Name> couldn't reply to this message."
    * line 2, by cause: see `cause_line/2`.

  ## Callers

  `AgentResponder` calls it from the built-in `{:error, _}` branch and its
  fallthrough, and from the external `:no_runtime` and `:runtime_offline`
  branches.

  A native agent can also fail AFTER the dispatch was delivered: its runtime
  is connected, but Claude Code's first turn fails (an invalid API key). The
  delivery is remembered (`remember_delivery/1`), and when the agent host
  then reports the agent `needs_login` or `crashed`,
  `Platform.AgentHost.Reconciler` calls `notify_pending/1`, which posts the
  notice for that message if the agent has not answered it (stage 7).

  A native agent can also fail with NOTHING observable: a turn that ends
  without `burrow_reply`, or a key that went bad after the agent worked, so
  the dev channel drops the message and no turn runs (stage 7 round 2, gate
  cases 7008 and 7009). `remember_delivery/1` therefore also arms
  `Platform.Chat.ReplyFailure.Watchdog`, which calls `no_response/1` when the
  agent neither replies nor shows turn activity inside its window.

  ## Typing

  `notify/2` also clears the agent's typing indicator in that space, whether
  or not a notice is posted (it may be deduped): the agent is not replying,
  so "<Name> is thinking…" under the notice would contradict it (stage 7).

  ## Not routed

  The notice is not a conversational turn and must never wake an agent:
  `Platform.Chat.AttentionRouter` returns no decisions for a message that
  `notice?/1` recognises. Without that exit, an un-addressed system message in
  a channel whose active-agent mutex is held by the failed agent would be
  routed straight back to it as `:active_agent`.

  ## Dedupe

  At most one notice per `(agent_id, message_id)`, always, whichever path
  posts it: a refused model call, the watchdog and the agent host all claim
  the same key.

  By default there is also at most one per agent inside the dedupe window
  (`REPLY_FAILURE_NOTICE_DEDUPE_S`, default 300 s, read per call), across all
  people and spaces. THE REASON FOR THAT LIMIT: without it an agent that is
  down posts a notice under every message in a busy channel, including the
  many that nobody addressed to it.

  Three kinds of notice skip the window and are claimed per message only,
  because each has a person waiting for that answer:

    * a Voice turn (`voice_turn?/1`): its waiters end the turn only on the
      notice (task 01a2239d stage 6);
    * `needs_login` for an addressed delivery (task 01a27560 stage 2, below);
    * a refused model call (`usage_causes/0`) for an addressed delivery of a
      message A PERSON WROTE (task 01a29c15). Everyone who addressed the agent
      gets the line under their own message, however soon after another. The
      same holds for a FAILED model call (task 01a29c1b), whatever its cause.

  "Addressed" is the routing reason (`addressed_reason?/1`), not the kind of
  space: a DM, an @-mention, a reply to the agent, a post in a thread it
  started, or a channel whose policy picked it. One message naming several
  agents gets one line per agent. Ambient deliveries keep the window.

  AGENTS ADDRESSING AGENTS keep the window too. Who wrote the message is read
  from its participant row, never from the author snapshot, which callers can
  set. So two failing agents that message each other cause at most one line
  per agent per window, however many messages they send, and a line wakes
  nobody (see "Not routed"). System authors (inbound email, a peer install)
  count as agents here, and so does a message whose participant is gone.

  CLAIMED IS NOT TOLD (task 01a29c1b). A claim only says who may post. The
  window can hold the line back after the message was claimed, and a post can
  fail after it, so a claimed message may have no line. `notify/2` therefore
  marks a message TOLD (`Dedupe.mark_told/3`) once its line is posted, and
  only that ends "is busy" for it: its watch is dropped, and no later check or
  running verdict says busy because of it. Someone whose line was held back
  still reads busy, which is all they see.

  THE ORDER THAT MAKES THIS SAFE. `notify/2` posts, marks told, drops the
  watch, and THEN broadcasts `busy: nil`. `busy/3` broadcasts busy and THEN
  reads the mark. If that read finds the mark, `busy/3` broadcasts nil itself.
  If it does not, the mark was written after the read, so `notify/2`'s nil
  comes after the busy broadcast. Either way nil is the last word. The
  watchdog's own entry follows the same rule: its `{:busy, ...}` cast reads
  the mark, and `settle/2` is cast after the mark is written. This holds on
  one node, which is the scope of the dedupe state and the watches.

  The state is ephemeral (`Platform.Chat.ReplyFailure.Dedupe`, ETS, per node).
  A restart may let one extra notice through for a message already told, and
  forgets which messages were waiting, so a message in flight may get no line
  from a refused call. Both are the cheaper failure.

  ## A refused model call (task 01a29c15)

  Every delivery is kept as a waiting record with its routing reason
  (`remember_delivery/1`), not only the agent's last one. `note_carried/2`
  stamps the records of the messages a model call carried, and
  `notify_refused/4` posts the line for each waiting message a refused call
  belongs to.

  For this path a message is ANSWERED when the agent posted in its space after
  a model call first carried it. A post made before that answers something
  else: a reply to message 1 can land after message 2 arrived. A message no
  call has carried is unanswered.

  A FIRST POST IS NOT ALWAYS THE ANSWER (task 01a29e21). "I'll read it" also
  counts as one, but when the turn then ends with a refused or failed call, the
  person waits for the rest. The request says so: the agent went on working after
  its last post (`Platform.Chat.ReplyFailure.UnfinishedTurn`, noted by
  `note_turn/3` on every main call). Such a message waits until the agent posts
  again, and its line says "couldn't finish". When the post was the last thing the
  agent did, it may have been the whole answer: nobody is told, and one log line
  counts it.

  A REACTION ANSWERS TOO, on this path only: an agent often acknowledges a
  message with an emoji and no post. Its own live reaction on that very
  message counts; one it removed, or anybody else's, does not.

  ## A failed model call (task 01a29c1b)

  A refusal is final at the first try. A failure is not: Claude Code retries it,
  and `Platform.Chat.ReplyFailure.FailedCalls` finds out when that is over.
  `notify_failed_call/4` then posts the line, with the same records, the same
  idea of ANSWERED and the same one claim per message as a refused call. Two
  causes, both with their existing words: `gateway_provider_unavailable` when
  the model service is at fault, else `unknown`. The provider's own text never
  gets here.

  ## An answer that was cut off (task 01a29e0c)

  The model ran out of room before it finished, several times, and Claude Code
  gave up. `FailedCalls` finds that out too. The cause is `answer_cut_off` and
  the notice is ONE line, `answer_cut_off_line/1`, without the headline: nothing
  is broken, and "couldn't reply, something went wrong" makes people send the
  same message again, at the same cost. It is not one of `usage_causes/0`.

  Known and accepted: ANSWERED is the rule above here too. An agent that first
  posts "On it" and then runs out of room has replied, so there is no line. If it
  used a tool after that post, the answer was only begun, and the line is the one
  about room: one line per message, and the most precise reason wins.

  ## Declined chat (task 01a1b20f)

  An agent with `accepts_chat: false` is single-purpose: it answers
  responsibility dispatches, not people. `chat_declined/1` tells the person
  who addressed it with ONE line, "<Name> doesn't take chat messages.",
  posted the same way and with the same `kind`, so `notice?/1` and the
  router's exit cover it too. Its metadata `cause` is `"chat_declined"`.

  It is deduped per `(agent_id, message_id)` only. The per-agent window
  does not apply: the opt-out is a standing fact, not a failure storm, and a
  second person addressing the agent a minute later must still be told. The
  claim is an ETS `insert_new` (two concurrent dispatches of one message
  cannot both post), backed by a lookup of an existing notice row for that
  message, so a restart or a second node does not post a second one either.

  ## An expired sign-in (task 01a27560 stage 2)

  `needs_login` is a standing state like `chat_declined`, not a failure
  storm: every message a person addresses to the agent goes unanswered until
  someone renews the sign-in. So a `needs_login` notice for an ADDRESSED
  delivery (`addressed_reason?/1` on the context's `:reason`) is claimed per
  message, and a second person who addresses the agent inside the dedupe
  window is still told. An ambient delivery keeps the per-agent window.

  WAITING MESSAGES ARE NOT REDELIVERED. A message delivered to an agent whose
  sign-in had failed is not sent again when the sign-in is renewed. Its
  sender gets the existing notice ("<Name> couldn't reply to this message." /
  "<Name>'s Claude login has expired.", with the Log in action for managers)
  and can send it again. Claude Code already consumed and failed those turns;
  redelivering hours-old questions after renewal would make the agent act on
  stale requests nobody is waiting for; and core's only redelivery queue
  (`Platform.Federation.DeliveryQueue`) is for offline runtimes.

  THE BUSY BOUND. Busy (see `no_response/1`) stays the reading only while no
  auth failure is observed. Once the agent host observes the agent
  `needs_login`, the next watchdog check (`NATIVE_REPLY_WATCHDOG_S`, 45 s)
  posts the `needs_login` notice whatever the heartbeat says. A sign-in that
  fails while a message waits is found within `auth_recheck_ms/0`
  (`NATIVE_REPLY_AUTH_RECHECK_S`, default 300 s): busy re-checks ask the host
  again at most once per agent per interval. The existing busy cap
  (`NATIVE_REPLY_BUSY_MAX_S`, 30 min) still posts the generic notice for
  causes nobody can name.
  """

  require Logger

  alias Platform.AgentHost
  alias Platform.Agents.{Agent, AgentRuntime}
  alias Platform.Chat
  alias Platform.Chat.{Message, Participant, Space}
  alias Platform.Chat.ReplyFailure.{Dedupe, UnfinishedTurn, Watchdog}
  alias Platform.Chat.PubSub, as: ChatPubSub
  alias Platform.Federation
  alias Platform.Federation.RuntimePresence
  alias Platform.Orchestration.ExecutionSpace
  alias Platform.Repo

  import Ecto.Query, only: [from: 2]

  @kind "reply_failure"
  @chat_declined_cause "chat_declined"

  # Routing reasons that mean a person addressed this agent (an @mention, a
  # DM, a reply to its message). Only these are watched for a missing reply:
  # an ambient delivery (`:active_agent`, `:watch`) reaches the agent because
  # it holds the channel, and saying nothing to "Bingo" or a pasted link is
  # the right answer, not a failure (legacy-pie, 2026-11-16..18: every
  # "Something went wrong before Butter could reply" sat under a message
  # nobody had addressed to Butter).
  @addressed_reasons [:mention, :directed, :multi_mention, :reply]
  # Metered agent usage refusals (task 01a22e24 stage 3): the relay
  # (`PlatformWeb.AgentLlmRelayController`) reports these through
  # `notify_refused/4`. `ai_usage_suspended` and credits switched off both
  # read as `agent_usage_off`.
  @usage_causes ~w(monthly_cap_reached out_of_credits price_not_configured
                   gateway_provider_unavailable agent_paused agent_usage_off)a
  @causes ~w(needs_login stopped crashed unknown answer_cut_off)a ++ @usage_causes
  @default_dedupe_s 300
  @default_auth_recheck_s 300

  @type cause ::
          :needs_login
          | :stopped
          | :crashed
          | :unknown
          | :answer_cut_off
          | :monthly_cap_reached
          | :out_of_credits
          | :price_not_configured
          | :gateway_provider_unavailable
          | :agent_paused
          | :agent_usage_off

  @doc "The causes a notice can carry."
  @spec causes() :: [cause()]
  def causes, do: @causes

  @doc "The metered usage causes (`notify_refused/4`)."
  @spec usage_causes() :: [cause()]
  def usage_causes, do: @usage_causes

  @doc """
  Post the reply-failure notice for `agent` and the unanswered `message`,
  given the `reason` the dispatch failed with.

  Returns `{:ok, notice}`, `:deduped` when a notice for this agent was already
  posted for this message or inside the window, `:skipped` in a system-event
  space (`kind: "system"`, e.g. the Historian's dispatch space), where no
  person is waiting for the reply, or `{:error, reason}`. Never
  raises: a failure to post a notice must not turn into a failure to handle
  the dispatch.
  """
  @spec notify(%{agent: Agent.t(), message: Message.t()}, term()) ::
          {:ok, Message.t()} | :deduped | :skipped | {:error, term()}
  def notify(%{agent: %Agent{} = agent, message: %Message{} = message} = context, reason) do
    result =
      if system_event_space?(message.space_id) do
        :skipped
      else
        cause = cause_for(agent, reason)

        case claim(agent, message, cause, context, reason) do
          :ok -> post(agent, message, cause, reason, context[:unfinished?] == true)
          :duplicate -> :deduped
        end
      end

    # Told, not claimed, and marked before `stop_typing/2` clears busy: the
    # moduledoc's Dedupe section has the reason for both. A duplicate of a
    # told message settles its watch too: a redelivery arms a new one.
    if match?({:ok, _notice}, result), do: Dedupe.mark_told(agent.id, message.id)
    if Dedupe.told?(agent.id, message.id), do: Watchdog.settle(agent.id, message.id)

    # Whatever happened to the notice, this agent is not replying to this
    # message, so its typing indicator goes.
    stop_typing(context_participant(context), message)
    result
  rescue
    error ->
      Logger.warning(
        "[ReplyFailure] could not post notice for agent=#{agent.id}: #{Exception.message(error)}"
      )

      {:error, error}
  end

  def notify(_context, _reason), do: {:error, :invalid_context}

  # Per message, or per agent window: the moduledoc's Dedupe section has the
  # rule and its reasons.
  defp claim(%Agent{id: agent_id}, %Message{id: message_id} = message, cause, context, reason) do
    if voice_turn?(message) or
         (addressed_reason?(context[:reason]) and per_message?(reason, cause, message)),
       do: Dedupe.claim_per_message(agent_id, message_id),
       else: Dedupe.claim(agent_id, message_id, dedupe_window_ms())
  end

  defp per_message?({:failed_call, _, _}, _cause, message), do: from_person?(message)
  defp per_message?(_reason, cause, message), do: per_message_cause?(cause, message)

  defp per_message_cause?(:needs_login, _message), do: true
  defp per_message_cause?(cause, message) when cause in @usage_causes, do: from_person?(message)
  defp per_message_cause?(_cause, _message), do: false

  # The participant ROW, never the message's author snapshot, which callers
  # can set.
  defp from_person?(%Message{participant_id: participant_id}) when is_binary(participant_id),
    do: match?(%Participant{participant_type: "user"}, Chat.get_participant(participant_id))

  defp from_person?(_message), do: false

  @doc """
  True for a Voice turn: a message spoken on the device (`input:
  on_device`), which includes the front door's hops, or any front-door hop.
  """
  @spec voice_turn?(Message.t() | map()) :: boolean()
  def voice_turn?(%{metadata: %{"input" => "on_device"}}), do: true
  def voice_turn?(%{metadata: %{"front_door" => %{}}}), do: true
  def voice_turn?(_), do: false

  @doc """
  Post the one-line notice that `context`'s agent does not take chat
  messages (`accepts_chat: false`), for the message that addressed it.

  Returns `{:ok, notice}`, `:deduped` when this agent's notice for this
  message already exists, `:skipped` in a system-event space, or
  `{:error, reason}`. Never raises. Clears the agent's typing indicator
  either way.
  """
  @spec chat_declined(%{agent: Agent.t(), message: Message.t()}) ::
          {:ok, Message.t()} | :deduped | :skipped | {:error, term()}
  def chat_declined(%{agent: %Agent{} = agent, message: %Message{} = message} = context) do
    result =
      cond do
        system_event_space?(message.space_id) -> :skipped
        Dedupe.claim_message(agent.id, message.id) == :duplicate -> :deduped
        chat_declined_posted?(agent, message) -> :deduped
        true -> post_chat_declined(agent, message)
      end

    stop_typing(context_participant(context), message)
    result
  rescue
    error ->
      Logger.warning(
        "[ReplyFailure] could not post chat_declined notice for agent=#{agent.id}: #{Exception.message(error)}"
      )

      {:error, error}
  end

  def chat_declined(_context), do: {:error, :invalid_context}

  @doc "The text of the declined-chat notice."
  @spec chat_declined_line(String.t()) :: String.t()
  def chat_declined_line(name), do: "#{name} doesn't take chat messages."

  @doc "The whole text of the notice for an answer that was cut off."
  @spec answer_cut_off_line(String.t()) :: String.t()
  def answer_cut_off_line(name),
    do: "#{name} ran out of room before finishing an answer. Try asking for one part at a time."

  @doc "True for a declined-chat notice (see `chat_declined/1`)."
  @spec chat_declined?(Message.t() | map()) :: boolean()
  def chat_declined?(%{metadata: %{"cause" => @chat_declined_cause}} = message),
    do: notice?(message)

  def chat_declined?(_), do: false

  # The durable half of the dedupe: the notice row itself, keyed by the
  # agent and the message it answers. Survives a restart and a second node,
  # which the ETS claim does not.
  defp chat_declined_posted?(%Agent{id: agent_id}, %Message{id: message_id, space_id: space_id}) do
    Repo.exists?(
      from(m in Message,
        where:
          m.space_id == ^space_id and m.content_type == "system" and is_nil(m.deleted_at) and
            fragment("?->>'kind'", m.metadata) == ^@kind and
            fragment("?->>'cause'", m.metadata) == ^@chat_declined_cause and
            fragment("?->>'agent_id'", m.metadata) == ^agent_id and
            fragment("?->>'message_id'", m.metadata) == ^message_id
      )
    )
  end

  defp post_chat_declined(%Agent{} = agent, %Message{} = message) do
    post_system_line(message, chat_declined_line(agent.name), %{
      "kind" => @kind,
      "agent_id" => agent.id,
      "message_id" => message.id,
      "cause" => @chat_declined_cause
    })
  end

  @doc "The routing reasons that mean a person addressed the agent."
  @spec addressed_reasons() :: [atom()]
  def addressed_reasons, do: @addressed_reasons

  @doc "Whether `reason` means a person addressed the agent (`addressed_reasons/0`)."
  @spec addressed_reason?(term()) :: boolean()
  def addressed_reason?(reason), do: reason in @addressed_reasons

  @doc """
  Remember that `context`'s message was delivered to the agent's runtime, so
  a failure observed afterwards can still be reported for it. Two records:
  the agent's last delivery, for what the agent host observes
  (`notify_pending/1`, `Dedupe.pending_ttl_ms/0`), and one per message, with
  `context.reason`, for refused model calls (`notify_refused/4`,
  `Dedupe.waiting_ttl_ms/0`).

  The no-reply watchdog is armed only when `context.reason` says a person
  addressed the agent (`addressed_reason?/1`); an ambient delivery is
  remembered for the host-observed path but never watched.
  """
  @spec remember_delivery(map()) :: :ok
  def remember_delivery(%{agent: %Agent{id: agent_id}, message: %Message{} = message} = context) do
    delivery = %{message_id: message.id, agent_participant_id: context_participant(context)}

    :ok = Dedupe.put_pending(agent_id, delivery)
    :ok = Dedupe.put_waiting(agent_id, Map.put(delivery, :reason, context[:reason]))

    _ = Watchdog.arm(context)
    :ok
  end

  def remember_delivery(_context), do: :ok

  @doc """
  Post the notice for the message last delivered to `agent_id`'s runtime,
  when the agent host has just observed the agent unable to reply
  (`needs_login` or `crashed`).

  Nothing is posted when no delivery is pending (none in the last
  `Dedupe.pending_ttl_ms/0`, or it was already consumed), or when the agent
  has posted in that space since the message, or for an agent that is not
  observed in one of those states. Returns what `notify/2` returns, or `:none`.
  """
  @spec notify_pending(binary()) ::
          {:ok, Message.t()} | :deduped | :skipped | :none | {:error, term()}
  def notify_pending(agent_id) when is_binary(agent_id) do
    # `agent_id` arrives in the agent host's `agent.state` payload.
    with %{state: state} when state in [:needs_login, :crashed] <- AgentHost.status(agent_id),
         %{message_id: message_id} = pending <- Dedupe.take_pending(agent_id),
         {:ok, agent, message} <- unanswered(agent_id, message_id) do
      notify(
        %{agent: agent, message: message, agent_participant_id: pending[:agent_participant_id]},
        :observed
      )
    else
      _ -> :none
    end
  rescue
    error ->
      Logger.warning(
        "[ReplyFailure] notify_pending failed for agent=#{agent_id}: #{Exception.message(error)}"
      )

      {:error, error}
  end

  def notify_pending(_agent_id), do: :none

  @doc """
  Note that a model call of `agent_id` carried `message_ids`, so what the
  agent posts from now on can answer them. Cheap: one ETS lookup per id. Ids
  that are not waiting are ignored. Never raises: it runs on every model call,
  and a call must not fail because its bookkeeping did (the table is gone
  while its owner restarts, and absent on a web-role node).
  """
  @spec note_carried(binary(), [binary()]) :: :ok
  def note_carried(agent_id, message_ids) when is_binary(agent_id) and is_list(message_ids) do
    Dedupe.mark_seen(agent_id, message_ids)
  rescue
    error ->
      Logger.warning(
        "[ReplyFailure] note_carried failed for agent=#{agent_id}: #{Exception.message(error)}"
      )

      :ok
  end

  @doc """
  Note what a main model call of `agent_id` says of its turn: `body` is its
  decoded request, `message_ids` the messages it carries. See "A first post is not
  always the answer" in the moduledoc. Never raises, and does nothing when none of
  them waits.
  """
  @spec note_turn(binary(), [binary()], term()) :: :ok
  def note_turn(agent_id, message_ids, body) do
    waiting =
      for %{message_id: id, reason: reason} <- Dedupe.waiting(agent_id, message_ids),
          addressed_reason?(reason),
          do: id

    turn = UnfinishedTurn.read(body, waiting)
    Dedupe.note_turn(agent_id, waiting, turn.owed, turn.after_last_post)
  rescue
    error ->
      # The kind of error only: its text may quote the conversation.
      Logger.warning(
        "[ReplyFailure] note_turn failed for agent=#{agent_id}: #{inspect(error.__struct__)}"
      )

      :ok
  end

  @typedoc "What one call's request said of its messages' turn (`note_turn/3`), by id."
  @type said :: %{
          binary() => %{owed_since: DateTime.t() | nil, after_last_post?: boolean()}
        }

  @doc """
  What the newest call said of those of `message_ids` that wait, for a caller that
  judges its own call once the answer is over: by then a newer call may have spoken.
  """
  @spec said(binary(), [binary()]) :: said()
  def said(agent_id, message_ids) do
    for %{message_id: id} = record <- Dedupe.waiting(agent_id, message_ids),
        into: %{},
        do: {id, Map.take(record, [:owed_since, :after_last_post?])}
  rescue
    # The table is gone while its owner restarts.
    ArgumentError -> %{}
  end

  @doc """
  Whether one of `message_ids` had a post as the last thing the agent did before
  its newest call, or the call that `said` so. A turn that ends there is only logged.
  """
  @spec after_last_post?(binary(), [binary()], said()) :: boolean()
  def after_last_post?(agent_id, message_ids, said \\ %{}) do
    agent_id
    |> Dedupe.waiting(message_ids)
    |> Enum.any?(&as_said(&1, said).after_last_post?)
  rescue
    # The table is gone while its owner restarts.
    ArgumentError -> false
  end

  @doc """
  Post the notice for each waiting message that a refused model call of
  `agent_id` belongs to, newest first. `cause` is one of `usage_causes/0`.

  `scope` is `{:carried, message_ids}` for the messages the call carried (none
  when the list is empty: the call was the agent's own work), or `:all` when
  no call of this agent can succeed, so the refusal is true for every waiting
  message. The records in scope are consumed, so the harness's retries post
  nothing more; answered ones get no line (see the moduledoc). Who gets a line
  inside the dedupe window is `notify/2`'s rule. No message is re-sent.

  `details` is what `metadata["usage"]` stores, so the line each viewer reads
  is rendered for THEIR role later (`PlatformWeb.AgentUsageCopy.refusal/4`);
  never a secret. It may be a zero-arity function, called at most once and
  only when an unanswered message is left to tell.

  Returns `notify/2`'s results. Never raises, and one message that fails does
  not stop the others.
  """
  @spec notify_refused(
          binary(),
          cause(),
          map() | (-> map()),
          {:carried, [binary()]} | :all
        ) :: [{:ok, Message.t()} | :deduped | :skipped | {:error, term()}]
  def notify_refused(agent_id, cause, details, scope)
      when is_binary(agent_id) and cause in @usage_causes and
             (is_map(details) or is_function(details, 0)) do
    waiting = take_unanswered(agent_id, scope, cause)

    if waiting == [] do
      []
    else
      details = refusal_details(agent_id, details)
      Enum.map(waiting, &notify(&1, {:usage, cause, details}))
    end
  rescue
    error ->
      Logger.warning(
        "[ReplyFailure] notify_refused failed for agent=#{agent_id}: #{Exception.message(error)}"
      )

      []
  end

  def notify_refused(_agent_id, _cause, _details, _scope), do: []

  @doc """
  Post the notice for each of `message_ids` that still waits for `agent_id`,
  whose model call failed for good (`Platform.Chat.ReplyFailure.FailedCalls`).
  Consumes the records, as `notify_refused/4` does. `details` holds our own code
  and the provider's name, never the provider's text. Never raises.
  """
  @spec notify_failed_call(binary(), cause(), map(), [binary()], said()) ::
          [{:ok, Message.t()} | :deduped | :skipped | {:error, term()}]
  def notify_failed_call(agent_id, cause, details, message_ids, said \\ %{})
      when is_binary(agent_id) and cause in @causes and is_map(details) and is_list(message_ids) do
    for context <- take_unanswered(agent_id, {:carried, message_ids}, cause, said),
        do: notify(context, {:failed_call, cause, details})
  rescue
    error ->
      Logger.warning(
        "[ReplyFailure] notify_failed_call failed for agent=#{agent_id}: #{Exception.message(error)}"
      )

      []
  end

  @doc """
  Those of `message_ids` that wait for `agent_id` and that it has not answered,
  by the rule for model calls (see the moduledoc). Consumes nothing, never raises.
  """
  @spec still_waiting_ids(binary(), [binary()], said()) :: [binary()]
  def still_waiting_ids(agent_id, message_ids, said \\ %{}) when is_binary(agent_id) do
    for record <- Dedupe.waiting(agent_id, message_ids),
        still_waiting(agent_id, as_said(record, said)) != :none,
        do: record.message_id
  rescue
    # The table is gone while its owner restarts.
    ArgumentError -> []
  end

  # The contexts for `notify/2`. The records are consumed, answered or not.
  # With `:all` the refused request was not read: an answer that an earlier one
  # showed as only begun is still owed, but no turn is known to end after a post.
  defp take_unanswered(agent_id, scope, cause, said \\ %{}) do
    for record <- Dedupe.take_waiting(agent_id, scope),
        record = as_said(record, said),
        record = if(scope == :all, do: %{record | after_last_post?: false}, else: record),
        {agent, message, unfinished?} <- [last_look(agent_id, record, cause)] do
      %{
        agent: agent,
        message: message,
        agent_participant_id: record.agent_participant_id,
        reason: record.reason,
        unfinished?: unfinished?
      }
    end
  end

  # The record as one call's request described it, not the newest one's.
  defp as_said(%{message_id: id} = record, said), do: Map.merge(record, said[id] || %{})

  # The one place that sees how often a turn ends right after a post. It may have
  # been the whole answer or only a first word, so nobody is told.
  defp last_look(agent_id, record, cause) do
    case still_waiting(agent_id, record) do
      :none when record.after_last_post? ->
        Logger.info(
          "[ReplyFailure] turn ended with a refusal after the last message " <>
            "agent=#{agent_id} cause=#{cause}"
        )

        :none

      waiting ->
        waiting
    end
  end

  # `{agent, message, unfinished?}`, or :none. A message whose answer the agent only
  # began (`note_turn/3`) waits until the agent posts again.
  # One message whose lookup fails must not lose the others their line.
  defp still_waiting(agent_id, %{message_id: message_id, seen_at: seen_at} = record) do
    with {:ok, agent, message} <- unanswered(agent_id, message_id, seen_at),
         false <- reacted?(agent_id, message) do
      {agent, message, false}
    else
      _answered -> still_owed(agent_id, record)
    end
  rescue
    error ->
      Logger.warning(
        "[ReplyFailure] could not read waiting message=#{message_id} for agent=#{agent_id}: #{Exception.message(error)}"
      )

      :none
  end

  defp still_owed(_agent_id, %{owed_since: nil}), do: :none

  defp still_owed(agent_id, %{message_id: message_id, owed_since: since}) do
    with {:ok, agent, message} <- unanswered(agent_id, message_id, since),
         do: {agent, message, true}
  end

  # `Chat.list_reactions/1` leaves removed reactions out.
  defp reacted?(agent_id, %Message{} = message) do
    case Chat.list_reactions(message.id) do
      [] ->
        false

      reactions ->
        case Chat.get_agent_participant(message.space_id, agent_id) do
          %Participant{id: id} -> Enum.any?(reactions, &(&1.participant_id == id))
          _ -> false
        end
    end
  end

  # The details only refine the line, so people are told without them too.
  defp refusal_details(_agent_id, details) when is_map(details), do: details

  defp refusal_details(agent_id, details) do
    details.()
  rescue
    error ->
      Logger.warning(
        "[ReplyFailure] could not read refusal details for agent=#{agent_id}: #{Exception.message(error)}"
      )

      %{}
  end

  @doc """
  The no-reply watchdog's verdict for one delivered message
  (`Platform.Chat.ReplyFailure.Watchdog`): the agent neither replied nor
  showed turn activity inside the window.

  If the agent has still not answered and the agent host already observes it
  `needs_login`, the `needs_login` notice is posted, whatever the heartbeat
  or the busy cap say (task 01a27560 stage 2). Otherwise the agent host is
  asked whether the agent's sign-in works (`Platform.AgentHost.check_auth/2`):
  always at the first verdict, and on a busy re-check only when it was last
  asked for this agent more than `auth_recheck_ms/0` ago, so N waiting
  messages cost one host check per interval. A rejected sign-in is
  `needs_login` (and the host reports the agent `needs_login`, which tags its
  row). Otherwise the cause is what the host observes, else `unknown`.
  Exactly one notice per message and per agent window (per message for an
  addressed `needs_login`), through `notify/2`, which also clears "<Name> is
  thinking…".

  BUSY IS NOT A FAILURE: when no auth failure is observed and the agent's
  runtime still has a heartbeat (`runtime_alive?/1`), no notice is posted.
  The agent is in the middle of something else and Claude Code delivers the
  message when that turn ends, so the space is told "<Agent> is busy"
  (`{:busy, busy}`, see `busy_info/2`) and the watchdog keeps watching. A
  watch with `final: true` (the busy cap) posts the notice regardless.

  A message that already has its failure line (`Dedupe.told?/3`) is over: busy
  is cleared for the agent and the host is not asked anything.

  Returns what `notify/2` returns, `{:busy, busy}`, or `:none` when the
  message was answered, has its failure line, or is gone.
  """
  @spec no_response(map()) ::
          {:ok, Message.t()}
          | {:busy, map()}
          | :deduped
          | :skipped
          | :none
          | {:error, term()}
  def no_response(%{agent_id: agent_id, message_id: message_id} = watch) do
    waiting =
      if Dedupe.told?(agent_id, message_id),
        do: :told,
        else: unanswered(agent_id, message_id)

    case waiting do
      :told ->
        clear_busy(watch[:agent_participant_id], watch[:space_id])
        :none

      {:ok, agent, message} ->
        context = %{
          agent: agent,
          message: message,
          agent_participant_id: watch[:agent_participant_id],
          reason: watch[:reason]
        }

        reason =
          cond do
            # The host already observes the sign-in failed: busy is over.
            refuse_dispatch_cause(agent) == :needs_login -> :needs_login
            auth_rejected?(agent, watch) -> :auth_rejected
            true -> :no_response
          end

        if reason == :no_response and watch[:final] != true and runtime_alive?(agent) do
          busy(agent, message, watch)
        else
          Logger.warning(
            "[ReplyFailure] no reply from native agent=#{agent_id} to message=#{message_id}: #{reason}"
          )

          notify(context, reason)
        end

      _ ->
        if match?(%{}, watch[:busy]),
          do: clear_busy(watch[:agent_participant_id], watch[:space_id])

        :none
    end
  rescue
    error ->
      Logger.warning(
        "[ReplyFailure] no_response failed for agent=#{inspect(agent_id)}: #{Exception.message(error)}"
      )

      {:error, error}
  end

  def no_response(_watch), do: :none

  # The first verdict always asks the host, and starts this agent's recheck
  # interval. A busy re-check asks only once the interval has passed, and
  # only one of the agent's waiting messages wins that claim.
  defp auth_rejected?(%Agent{id: agent_id} = agent, watch) do
    ask? =
      if match?(%{}, watch[:busy]) do
        Dedupe.claim_auth_check(agent_id, auth_recheck_ms()) == :ok
      else
        Dedupe.note_auth_check(agent_id, auth_recheck_ms())
      end

    ask? and match?({:ok, :rejected}, AgentHost.check_auth(agent))
  end

  @doc """
  How often, at most, busy re-checks ask the agent host whether an agent's
  sign-in still works, in ms (`NATIVE_REPLY_AUTH_RECHECK_S`, default 300 s;
  read per call from `config :platform, :native_reply_auth_recheck_ms`).
  """
  @spec auth_recheck_ms() :: non_neg_integer()
  def auth_recheck_ms do
    case Application.get_env(
           :platform,
           :native_reply_auth_recheck_ms,
           @default_auth_recheck_s * 1000
         ) do
      ms when is_integer(ms) and ms >= 0 -> ms
      _ -> @default_auth_recheck_s * 1000
    end
  end

  @doc """
  True when `agent`'s runtime is connected and has a heartbeat
  (`Platform.Federation.RuntimePresence.heartbeat?/1`). False for an agent
  with no runtime.
  """
  @spec runtime_alive?(Agent.t() | nil) :: boolean()
  def runtime_alive?(%Agent{} = agent) do
    case Federation.get_runtime_for_agent(agent) do
      %AgentRuntime{runtime_id: runtime_id} when is_binary(runtime_id) ->
        RuntimePresence.heartbeat?(runtime_id)

      _ ->
        false
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  def runtime_alive?(_agent), do: false

  @doc """
  The busy state for `agent`, which has had `message` (delivered at
  `delivered_at`) waiting on it: `%{state: "busy", activity, since,
  agent_name}`. `activity` is what the agent was last seen doing
  (`Watchdog.current_activity/1`) as a phrase, or nil; `since` is when that
  run of work started, else when the message was delivered.
  """
  @spec busy_info(Agent.t(), DateTime.t() | nil) :: map()
  def busy_info(%Agent{} = agent, delivered_at \\ nil) do
    activity = Watchdog.current_activity(agent.id)

    since =
      case activity do
        %{since: %DateTime{} = since} -> since
        _ -> delivered_at || DateTime.utc_now()
      end

    %{state: "busy", activity: activity_phrase(activity), since: since, agent_name: agent.name}
  end

  @doc "The phrase for an activity record, or nil. See `busy_info/2`."
  @spec activity_phrase(map() | nil) :: String.t() | nil
  def activity_phrase(%{task_id: task_id} = activity) when is_binary(task_id) do
    case task_title(task_id) do
      title when is_binary(title) -> "working on “#{title}”"
      _ -> activity_phrase(%{activity | task_id: nil})
    end
  end

  def activity_phrase(%{tool: tool}) when is_binary(tool), do: "using #{tool}"

  def activity_phrase(%{space_id: space_id}) when is_binary(space_id) do
    case Chat.get_space(space_id) do
      # A channel's name is not private to its members' agents the way a DM's
      # participants are; a DM is named generically.
      %Space{kind: "channel", name: name} when is_binary(name) -> "replying in ##{name}"
      %Space{} -> "replying in another conversation"
      _ -> nil
    end
  end

  def activity_phrase(_activity), do: nil

  defp task_title(task_id) do
    if Platform.UUID.valid?(task_id) do
      case Repo.get(Platform.Tasks.Task, task_id) do
        %{title: title} when is_binary(title) and title != "" -> title
        _ -> nil
      end
    end
  rescue
    _ -> nil
  end

  defp busy(%Agent{} = agent, %Message{} = message, watch) do
    busy = busy_info(agent, watch[:delivered_at])
    participant_id = watch[:agent_participant_id]

    if is_binary(participant_id) do
      # Busy replaces "thinking": the agent is not working on THIS message yet.
      _ = ChatPubSub.broadcast_agent_typing(message.space_id, participant_id, false)
      _ = ChatPubSub.broadcast_agent_busy(message.space_id, participant_id, busy)
    end

    # Read again AFTER the broadcast: a line posted while this verdict ran has
    # cleared busy already, and the broadcast above just brought it back.
    if Dedupe.told?(agent.id, message.id) do
      clear_busy(participant_id, message.space_id)
      :none
    else
      Logger.info(
        "[ReplyFailure] native agent=#{agent.id} is busy (runtime connected); message=#{message.id} waits"
      )

      {:busy, busy}
    end
  end

  defp clear_busy(participant_id, space_id)
       when is_binary(participant_id) and is_binary(space_id) do
    _ = ChatPubSub.broadcast_agent_busy(space_id, participant_id, nil)
    :ok
  end

  defp clear_busy(_participant_id, _space_id), do: :ok

  @doc """
  True when `agent_id` has not answered `message_id` (and both exist). For
  the delivery queue, which skips a redelivery the agent no longer needs.
  """
  @spec unanswered?(binary(), binary()) :: boolean()
  def unanswered?(agent_id, message_id), do: match?({:ok, _, _}, unanswered(agent_id, message_id))

  @doc """
  A message held for an offline runtime (`Platform.Federation.DeliveryQueue`)
  that the runtime did not come back for inside the queue's TTL: the notice
  it would have got at dispatch, cause `runtime_offline`. Nothing is posted
  when the agent answered after all, or when its runtime is up again (the
  watchdog owns a delivered message).
  """
  @spec undelivered(map()) ::
          {:ok, Message.t()} | :deduped | :skipped | :none | {:error, term()}
  def undelivered(%{agent_id: agent_id, message_id: message_id} = entry) do
    with {:ok, agent, message} <- unanswered(agent_id, message_id),
         false <- runtime_alive?(agent) do
      notify(
        %{agent: agent, message: message, agent_participant_id: entry[:agent_participant_id]},
        :runtime_offline
      )
    else
      _ -> :none
    end
  end

  def undelivered(_entry), do: :none

  @doc """
  For a native agent the agent host observes as `needs_login`, the cause to
  report INSTEAD of dispatching: its runtime may be connected, but Claude
  Code cannot run a turn, so the message would get no reply and no notice.
  Nil for every other agent and state.
  """
  @spec refuse_dispatch_cause(Agent.t()) :: cause() | nil
  def refuse_dispatch_cause(%Agent{} = agent) do
    case AgentHost.status(agent) do
      %{state: :needs_login} -> :needs_login
      _ -> nil
    end
  end

  def refuse_dispatch_cause(_agent), do: nil

  # The agent and message of a delivery, when the agent has not answered it.
  # `agent_id` may come off the agent host's channel payload, so it is checked
  # before it reaches Agent's strict UUIDv7 PK; `message_id` is always read
  # back from a delivery `remember_delivery/1` recorded off a loaded message.
  #
  # `since` is the time after which a post by the agent counts as the answer:
  # by default when the message was sent; for a refused model call when a call
  # first carried it, or nil when none did and so nothing answers it.
  defp unanswered(agent_id, message_id, since \\ :sent)

  defp unanswered(agent_id, message_id, since)
       when is_binary(agent_id) and is_binary(message_id) do
    with true <- Platform.UUID.valid?(agent_id),
         %Agent{} = agent <- Repo.get(Agent, agent_id),
         %Message{} = message <- Repo.get(Message, message_id),
         false <- answered?(agent, message, since) do
      {:ok, agent, message}
    else
      _ -> :none
    end
  end

  defp unanswered(_agent_id, _message_id, _since), do: :none

  defp answered?(_agent, _message, nil), do: false

  defp answered?(agent, %Message{inserted_at: sent_at} = message, :sent),
    do: answered?(agent, message, sent_at)

  defp answered?(%Agent{id: agent_id}, %Message{space_id: space_id}, at) do
    Repo.exists?(
      from(m in Message,
        where:
          m.space_id == ^space_id and m.author_agent_id == ^agent_id and m.inserted_at > ^at and
            is_nil(m.deleted_at)
      )
    )
  end

  defp context_participant(%{agent_participant: %{id: id}}) when is_binary(id), do: id
  defp context_participant(%{agent_participant_id: id}) when is_binary(id), do: id
  defp context_participant(_context), do: nil

  defp stop_typing(nil, _message), do: :ok

  defp stop_typing(participant_id, %Message{space_id: space_id}) do
    _ = ChatPubSub.broadcast_agent_typing(space_id, participant_id, false)
    # Nor busy, nor queued: the notice is the last word on this message.
    _ = ChatPubSub.broadcast_agent_busy(space_id, participant_id, nil)
    :ok
  end

  @doc """
  The cause a dispatch failure reads as.

  For a native agent, what the install's agent host last observed decides it
  (`Platform.AgentHost.status/1`, stage 2): `needs_login`, `crashed` and
  `stopped` read as themselves. With no observation, a native runtime that is
  offline because it was told to stop is `:stopped`. Everything else is
  `:unknown`.
  """
  @spec cause_for(Agent.t(), term()) :: cause()
  # The agent host just found the agent's API key rejected (stage 7 round 2):
  # that is the cause, whatever state it last reported.
  def cause_for(%Agent{}, :auth_rejected), do: :needs_login

  # The relay saw a metered usage refusal: that is the cause, whatever the
  # host observes (the agent itself is running fine).
  def cause_for(%Agent{}, {:usage, cause, _details}) when cause in @usage_causes, do: cause

  # The same for a failed one, `:unknown` included.
  def cause_for(%Agent{}, {:failed_call, cause, _details}) when cause in @causes, do: cause

  def cause_for(%Agent{} = agent, reason) do
    case observed_cause(agent) do
      nil -> fallback_cause(agent, reason)
      cause -> cause
    end
  end

  def cause_for(_agent, _reason), do: :unknown

  defp observed_cause(agent) do
    case AgentHost.status(agent) do
      %{state: state} when state in [:needs_login, :crashed, :stopped] -> state
      _ -> nil
    end
  end

  defp fallback_cause(agent, :runtime_offline) do
    case Federation.get_runtime_for_agent(agent) do
      %AgentRuntime{managed_by: "install", desired_state: "stopped"} -> :stopped
      _ -> :unknown
    end
  end

  defp fallback_cause(_agent, _reason), do: :unknown

  @doc "Line 1 of the notice, the same for every cause."
  @spec headline(String.t()) :: String.t()
  def headline(name), do: "#{name} couldn't reply to this message."

  @doc "Line 2 of the notice, by cause."
  @spec cause_line(cause(), String.t()) :: String.t()
  def cause_line(:needs_login, name), do: "#{name}'s Claude login has expired."
  def cause_line(:stopped, name), do: "#{name} is stopped."
  def cause_line(:crashed, name), do: "#{name} stopped unexpectedly while replying."
  def cause_line(:answer_cut_off, name), do: answer_cut_off_line(name)

  # Metered usage (task 01a22e24 stage 3). Role-neutral lines, no amounts;
  # stage 4 renders the canvas's role-split copy.
  def cause_line(:monthly_cap_reached, name),
    do: "#{name} can't reply: this install reached its monthly limit. Ask an admin to raise it."

  def cause_line(:out_of_credits, name),
    do: "#{name} can't reply: this install has no agent credits left. Ask an admin."

  def cause_line(:price_not_configured, name),
    do: "#{name} can't reply: its model isn't available right now."

  def cause_line(:gateway_provider_unavailable, name),
    do: "#{name} can't reply right now: the model service is down."

  def cause_line(:agent_paused, name),
    do: "#{name} is paused for spending too fast. Ask an admin to resume it."

  def cause_line(:agent_usage_off, _name),
    do: "Agent usage is off for this install. Ask an admin."

  def cause_line(_unknown, name), do: "Something went wrong before #{name} could reply."

  @doc """
  Both lines for a message whose answer the agent had begun: "I'll read it", and
  then the turn ended with a refusal. A known cause keeps its line 2.
  """
  @spec unfinished_lines(cause(), String.t(), map() | nil) :: String.t()
  def unfinished_lines(cause, name, details \\ nil) do
    second =
      if cause == :unknown,
        do: "Something went wrong before #{name} could finish.",
        else: cause_line(cause, name, details)

    "#{name} couldn't finish replying to this message.\n" <> second
  end

  @doc """
  `cause_line/2` given also the refusal's stored `details` (string keys).
  When the gateway named the provider (`provider_label`, task 01a22e45
  stage 4; canvas 01a22e47), the outage line names it; otherwise the
  generic line. An OpenRouter-served model's label is "OpenRouter".
  """
  @spec cause_line(cause(), String.t(), map() | nil) :: String.t()
  def cause_line(:gateway_provider_unavailable, name, %{"provider_label" => label})
      when is_binary(label) and label != "",
      do: "#{name} can't reply right now: #{label}'s model service is down."

  def cause_line(cause, name, _details), do: cause_line(cause, name)

  @doc "True for a reply-failure notice. `AttentionRouter` never routes one."
  @spec notice?(Message.t() | map()) :: boolean()
  def notice?(%{content_type: "system", metadata: %{"kind" => @kind}}), do: true
  def notice?(_), do: false

  @doc """
  The dedupe window in milliseconds, read per call from
  `config :platform, :reply_failure_notice_dedupe_s`.
  """
  @spec dedupe_window_ms() :: non_neg_integer()
  def dedupe_window_ms do
    case Application.get_env(:platform, :reply_failure_notice_dedupe_s, @default_dedupe_s) do
      seconds when is_integer(seconds) and seconds >= 0 -> seconds * 1000
      _ -> @default_dedupe_s * 1000
    end
  end

  # System-event spaces (`kind: "system"`) carry machine dispatches to one
  # agent, such as the Historian's; nobody there asked a question.
  defp system_event_space?(space_id) do
    match?(%Space{kind: "system"}, Chat.get_space(space_id))
  end

  # Why the notice was posted, beyond its cause, for whoever reads the row's
  # metadata later. Only the watchdog's verdicts carry one.
  defp detail(:no_response), do: "no_response"
  defp detail(:auth_rejected), do: "auth_rejected"
  defp detail({:usage, _cause, _details}), do: "llm_relay"
  defp detail({:failed_call, _cause, _details}), do: "llm_relay"
  defp detail(_reason), do: nil

  defp usage_details({kind, _cause, details})
       when kind in [:usage, :failed_call] and is_map(details) and details != %{},
       do: details

  defp usage_details(_reason), do: nil

  defp post(%Agent{} = agent, %Message{} = message, cause, reason, unfinished?) do
    usage = usage_details(reason)
    # A cut-off answer has one line, which says more than "couldn't finish".
    unfinished? = unfinished? and cause != :answer_cut_off

    lines =
      if unfinished?,
        do: unfinished_lines(cause, agent.name, usage),
        else: notice_text(cause, agent.name, usage)

    post_system_line(
      message,
      lines,
      %{
        "kind" => @kind,
        "agent_id" => agent.id,
        "message_id" => message.id,
        "cause" => Atom.to_string(cause)
      }
      |> maybe_put("detail", detail(reason))
      |> maybe_put("unfinished", if(unfinished?, do: true))
      |> maybe_put("usage", usage)
    )
  end

  defp notice_text(:answer_cut_off, name, _usage), do: answer_cut_off_line(name)

  defp notice_text(cause, name, usage),
    do: headline(name) <> "\n" <> cause_line(cause, name, usage)

  # Every notice is a `system` message from the space's system participant,
  # in the thread of the message it answers.
  defp post_system_line(%Message{} = message, content, metadata) do
    with {:ok, system} <- system_participant(message.space_id) do
      Chat.post_message(%{
        space_id: message.space_id,
        thread_id: message.thread_id,
        participant_id: system.id,
        content_type: "system",
        content: content,
        metadata: metadata
      })
    end
  end

  # `ensure_system_participant/1` is a read then an insert. Two notices posted
  # at once in a space that has no system participant yet (two waiting
  # messages told at the same watchdog check, task 01a27560 stage 2) race on
  # that insert, and the loser's unique-constraint error would drop its
  # notice with the message already claimed, so it would never be posted.
  # The winner's row exists by then: read it again once.
  defp system_participant(space_id) do
    case ExecutionSpace.ensure_system_participant(space_id) do
      {:ok, _participant} = ok -> ok
      {:error, _reason} -> ExecutionSpace.ensure_system_participant(space_id)
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
