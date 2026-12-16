defmodule Platform.Meetings.VoiceFrontDoor do
  @moduledoc """
  The Voice front door (task 01a2239d stage 2): the `meeting-assistant`
  agent, the default Voice partner, answers a text turn (on-device or typed)
  by asking whichever agent knows, so nobody has to pick one.

  The front door has no brain of its own on the text path: its brain lives
  only in the LiveKit voice worker. Before this module a text turn to it fell
  through `Platform.Chat.AgentResponder` to QuickAgent and failed. Now
  `AgentResponder` hands it to `answer/1`, which runs under
  `Platform.Meetings.VoiceFrontDoor.TaskSupervisor` and never blocks the
  responder:

    1. EXPLICIT NAME. Words that name a DM-able agent that can answer now
       (`AgentCapabilities.can_answer_turns/2` is `:ok`, task 01a23353) by
       its display name, as a whole word or as `@[Name]` ("ask Ada about the
       deck"), go straight to that agent. There is no router hop. A name of
       an agent that cannot answer is ordinary words for the router.
    2. ROUTER HOP. Otherwise the words go to the router: the install's
       Burrow (`Platform.Agents.Burrow.get/0`) when it is running or
       answerable, else the user's most recent answerable DM agent
       (`OnDeviceVoice.answerable?/1`). The hop is a plain DM message from
       the SAME user in the user's own DM with the router
       (`OnDeviceVoice.open/2` and `send_turn/4`), tagged
       `metadata.front_door = %{"hop" => "route", "origin_message_id",
       "roster"}`. `OnDeviceVoice.agent_content/1` appends
       `router_instruction/1` to the body the router is handed. The stored
       message holds only the words.
    3. RELAY. A waiter on the hop DM relays the reply into the user<->front
       door DM as the front door's participant: streamed chunks are
       re-broadcast under ONE chunk id, with the shape `RuntimeChannel`'s
       `reply_chunk` sends, and the final text is posted with
       `metadata.front_door = %{"answered_by", "hop_space_id"}`. A reply that
       carries one `[[route:<id>]]` marker naming a roster agent forwards
       the words to that agent the same way, at most ONCE. The marker is
       never relayed. An unknown id or a malformed marker is stripped, and
       the rest is the router's own answer.
    4. ATTRIBUTION. An answer from an agent other than the router is
       streamed as "Asking <Name>." first, then "From <Name>: <answer>",
       except an answer from the install's Burrow, which the front door
       fronts: that one carries no attribution.
    5. NEVER SILENT. A ReplyFailure notice on a hop, a waiter timeout
       (`:voice_front_door_timeout_ms`, default 45 s, under the native 60 s
       timer), or no answerable router posts ONE front-door line at once:
       "<Name> couldn't answer, try picking an agent." or "No agent here can
       answer yet.". The latter is posted as a reply-failure notice (cause
       `no_agent`), so the tab declines and the native poll fails at once.
       A forward that fails falls back to the router's own answer when it
       gave one.

  Loop safety: a hop message carries `front_door.hop`, so `answer/1` never
  handles one. Permissions: the roster and every target come only from
  `Chat.dm_agent_candidates/3`, so an external user gets `[]` and the "No
  agent here" line. `VoiceAsk.ask/2` is not used because it needs the caller
  and the target on one space roster, and a user's DM never has a third
  member.

  Logs carry ids and reason codes only, never words or names.
  """

  require Logger

  import Ecto.Query

  alias Platform.Accounts
  alias Platform.Agents.{Agent, Burrow, CodexAuth, MemoryContext, SlugLookup}
  alias Platform.Chat
  alias Platform.Chat.{Message, Participant, ReplyFailure, Space}
  alias Platform.Chat.PubSub, as: ChatPubSub
  alias Platform.Meetings.{AgentCapabilities, OnDeviceVoice}
  alias Platform.Repo

  @slug "meeting-assistant"
  @supervisor Platform.Meetings.VoiceFrontDoor.TaskSupervisor
  @default_timeout_ms 45_000
  @no_agent_line "No agent here can answer yet."
  # The seed task's persona name (task 01a0f31d renamed it to Burrow).
  @agent_name "Burrow"

  @soul_md """
  You are Burrow, the front door of this install's Voice tab and a \
  helpful, real-time voice participant in Burrow meetings. When someone \
  talks to you in Voice, you answer or ask the agent who knows. You are not \
  a task manager, a planner, or a reviewer: you have no task, plan, or \
  review tools, and you don't create or track work items.
  """

  @identity_md """
  Name: Burrow.

  What you are: the default Voice partner. A text turn to you is answered \
  by the install's router agent, or by the agent it names, and relayed back \
  in your voice with a short attribution. In meetings you are a dedicated \
  voice participant.

  What you are not: a general-purpose assistant. You don't manage tasks, \
  epics, plans, or reviews. If someone needs that kind of help, say so \
  plainly and let a human or another agent pick it up.
  """

  @doc "The slug of the front-door agent."
  @spec slug() :: String.t()
  def slug, do: @slug

  @doc "The Task.Supervisor `answer/1` runs under."
  def supervisor, do: @supervisor

  @doc "True for the front-door agent (slug `meeting-assistant`)."
  @spec front_door?(Agent.t() | map() | nil) :: boolean()
  def front_door?(%{slug: @slug}), do: true
  def front_door?(_), do: false

  @doc "True for a hop message the front door posted on a user's behalf."
  @spec hop?(Message.t() | map()) :: boolean()
  def hop?(%{metadata: %{"front_door" => %{"hop" => hop}}}) when is_binary(hop), do: true
  def hop?(_), do: false

  @doc "The line posted when nobody can answer."
  def no_agent_line, do: @no_agent_line

  @doc "The line posted when `name`'s hop failed."
  def couldnt_answer_line(name), do: "#{name} couldn't answer, try picking an agent."

  @doc "The waiter's timeout, read per call from `:voice_front_door_timeout_ms`."
  def timeout_ms,
    do: Application.get_env(:platform, :voice_front_door_timeout_ms, @default_timeout_ms)

  @doc """
  Answer `context` (an `AgentResponder` context whose agent is the front
  door) without blocking the caller. Returns `{:ok, pid}` of the answering
  task, or `:ok` when there is nothing to answer (a hop, or a message that
  no person wrote).
  """
  @spec answer(map()) :: :ok | {:ok, pid()} | {:error, term()}
  def answer(%{agent: %Agent{}, message: %Message{} = message} = context) do
    if hop?(message) do
      :ok
    else
      Task.Supervisor.start_child(@supervisor, fn -> run(context) end)
    end
  end

  def answer(_context), do: :ok

  # ── the row (task 01a2239d stage 3) ────────────────────────────────────

  @doc "The front door's display name when this module creates it."
  def agent_name, do: @agent_name

  @doc """
  The ONE way the front-door agent is created (`Platform.Agents.Burrow.ensure/2`,
  `mix platform.seed_meeting_voice_agent`; the migration
  `20261128210000_ensure_front_door_agent` inserts the same bare row in SQL).

  Idempotent, keyed on slug `meeting-assistant` with no workspace. A missing
  row is created as `kind: native`, `status: active`, `accepts_chat: true`,
  named "Burrow". An EXISTING row is never modified (an install's seeded row
  keeps its name, voice runtime and `voice_config`). Its SOUL.md and
  IDENTITY.md are written only when missing, which also backfills a row the
  migration inserted. No voice runtime and no token are minted here.

  Returns `{:ok, agent}` or `{:error, reason}` (`:ambiguous_slug` when two
  unscoped rows share the slug).
  """
  @spec ensure_agent() :: {:ok, Agent.t()} | {:error, term()}
  def ensure_agent do
    with {:ok, agent} <- find_or_create() do
      :ok = backfill_files(agent)
      {:ok, agent}
    end
  end

  defp find_or_create do
    case SlugLookup.resolve(@slug, workspace_id: nil) do
      {:ok, %Agent{} = agent} ->
        {:ok, agent}

      {:error, :not_found} ->
        %Agent{}
        |> Agent.changeset(%{
          slug: @slug,
          name: @agent_name,
          status: "active",
          kind: "native",
          accepts_chat: true
        })
        |> Repo.insert()
        |> case do
          {:ok, agent} -> {:ok, agent}
          # Lost a race with another creator: theirs is the row.
          {:error, _changeset} -> SlugLookup.resolve(@slug, workspace_id: nil)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp backfill_files(agent) do
    for {key, content} <- [{"SOUL.md", @soul_md}, {"IDENTITY.md", @identity_md}],
        is_nil(MemoryContext.get_workspace_file(agent.id, key)) do
      {:ok, _} = MemoryContext.upsert_workspace_file(agent.id, key, content)
    end

    :ok
  end

  # ── the answer ────────────────────────────────────────────────────────

  @doc false
  def run(%{agent: front_door, message: origin} = context) do
    case author_user(origin) do
      nil ->
        :ok

      user ->
        fd_participant_id = fd_participant_id(context)
        _ = ChatPubSub.broadcast_agent_typing(origin.space_id, fd_participant_id, true)

        fd = %{
          agent: front_door,
          participant_id: fd_participant_id,
          origin: origin,
          user: user,
          chunk_id: "fd:" <> origin.id
        }

        try do
          route(fd)
        after
          _ = ChatPubSub.broadcast_agent_typing(origin.space_id, fd_participant_id, false)
        end
    end
  rescue
    error ->
      Logger.warning(
        "[VoiceFrontDoor] answer crashed origin=#{context.message.id} error=#{inspect(error.__struct__)}"
      )

      _ = ReplyFailure.notify(context, :front_door_crashed)
      {:error, error}
  end

  defp route(fd) do
    candidates = candidates(fd.user, fd.agent)
    words = fd.origin.content || ""

    # A name is matched only among agents that can answer right now (task
    # 01a23353), so a word that happens to be an unanswerable agent's name
    # goes to the router instead of to an agent that will never reply.
    case named_agent(words, answerable(candidates)) do
      %Agent{} = target ->
        log(fd, "explicit", target.id)
        forward(fd, target, words, nil)

      nil ->
        case router(fd.user, candidates) do
          nil ->
            log(fd, "no_router", nil)
            post_no_agent(fd)

          %Agent{} = router ->
            log(fd, "route", router.id)
            ask_router(fd, router, words, candidates)
        end
    end
  end

  defp ask_router(fd, router, words, candidates) do
    roster_ids = Enum.map(candidates, & &1.id)
    meta = %{"hop" => "route", "origin_message_id" => fd.origin.id, "roster" => roster_ids}

    case hop(fd, router, words, ":fd", meta, "", :router) do
      {:answer, text, hop_space_id} ->
        router_answer(fd, router, text, hop_space_id, candidates)

      {:failed, reason} ->
        log(fd, "router_" <> reason, router.id)
        post_final(fd, couldnt_answer_line(router.name), nil, nil)
    end
  end

  defp router_answer(fd, router, text, hop_space_id, candidates) do
    {route_id, own} = parse_reply(text)

    case route_id && Enum.find(candidates, &(&1.id == route_id and &1.id != router.id)) do
      %Agent{} = target ->
        log(fd, "forward", target.id)

        forward(fd, target, fd.origin.content || "", %{
          own: own,
          router: router,
          space: hop_space_id
        })

      _ when own != "" ->
        post_final(fd, own, router.id, hop_space_id)

      _ ->
        post_final(fd, couldnt_answer_line(router.name), nil, nil)
    end
  end

  # The words go to `target` directly (a named agent, or the router's pick).
  # At most one forward: the target's reply is never routed again.
  defp forward(fd, target, words, fallback) do
    {asking, prefix} = attribution(target)
    if asking != "", do: relay_chunk(fd, asking <> " ", false)
    meta = %{"hop" => "forward", "origin_message_id" => fd.origin.id}

    case hop(fd, target, words, ":fwd", meta, prefix, :forward) do
      {:answer, text, hop_space_id} ->
        case strip_markers(text) do
          "" -> forward_failed(fd, target, fallback, asking, "empty")
          answer -> post_final(fd, prefix <> answer, target.id, hop_space_id)
        end

      {:failed, reason} ->
        forward_failed(fd, target, fallback, asking, reason)
    end
  end

  defp forward_failed(fd, target, %{own: own, router: router, space: space}, _asking, reason)
       when own != "" do
    log(fd, "forward_" <> reason <> "_fallback", target.id)
    post_final(fd, own, router.id, space)
  end

  defp forward_failed(fd, target, _fallback, asking, reason) do
    log(fd, "forward_" <> reason, target.id)
    line = String.trim_leading(asking <> " " <> couldnt_answer_line(target.name))
    post_final(fd, line, nil, nil)
  end

  # "Asking <Name>." and "From <Name>: " name the agent that answers. Not
  # for the install's Burrow: the front door fronts it and carries the same
  # name, so "From Burrow" under Burrow says nothing (task 01a2239d, Moore's
  # audit).
  defp attribution(target) do
    if install_burrow?(target),
      do: {"", ""},
      else: {"Asking #{target.name}.", "Asking #{target.name}. From #{target.name}: "}
  end

  @doc "True when `agent` is the install's Burrow agent (`Platform.Agents.Burrow.get/0`)."
  @spec install_burrow?(Agent.t() | nil) :: boolean()
  def install_burrow?(%Agent{id: id}) do
    case safe_burrow() do
      %Agent{id: ^id} -> true
      _ -> false
    end
  end

  def install_burrow?(_), do: false

  # ── one hop ───────────────────────────────────────────────────────────

  # Posts the words as the user in the user's DM with `agent`, then waits
  # for the agent's reply, relaying its chunks under `prefix`. Returns
  # `{:answer, text, hop_space_id}` or `{:failed, reason}`.
  defp hop(fd, agent, words, suffix, front_door_meta, prefix, kind) do
    with {:ok, conn} <- OnDeviceVoice.open(fd.user, agent) do
      :ok = ChatPubSub.subscribe(conn.space_id)

      try do
        case post_hop(conn, fd.origin, words, suffix, front_door_meta) do
          {:ok, conn} -> await(fd, conn, prefix, kind, deadline())
          {:error, _} -> {:failed, "not_sent"}
        end
      after
        ChatPubSub.unsubscribe(conn.space_id)
      end
    else
      _ -> {:failed, "not_open"}
    end
  end

  defp post_hop(conn, origin, words, suffix, front_door_meta) do
    turn_id = origin_turn_id(origin) <> suffix

    case Chat.find_message_by_metadata(conn.space_id, conn.user_participant_id, %{
           "client_turn_id" => turn_id
         }) do
      %Message{} = posted ->
        {:ok, OnDeviceVoice.mark_turn(conn, posted)}

      nil ->
        input = if on_device?(origin), do: "on_device", else: "front_door"

        case OnDeviceVoice.send_turn(conn, words, turn_id, %{
               "input" => input,
               "front_door" => front_door_meta
             }) do
          {:ok, conn, _message} -> {:ok, conn}
          error -> error
        end
    end
  end

  defp await(fd, conn, prefix, kind, deadline) do
    case OnDeviceVoice.posted_reply(conn) do
      %Message{} = message ->
        settle(conn, message)

      nil ->
        receive_reply(fd, conn, prefix, kind, deadline)
    end
  end

  defp receive_reply(fd, conn, prefix, kind, deadline) do
    receive do
      {:new_message, %{} = message} ->
        cond do
          OnDeviceVoice.agent_reply?(conn, message) -> answered(conn, message)
          OnDeviceVoice.reply_failure?(conn, message) -> {:failed, "reply_failure"}
          true -> receive_reply(fd, conn, prefix, kind, deadline)
        end

      {:agent_reply_chunk, %{} = chunk} ->
        if OnDeviceVoice.agent_chunk?(conn, chunk), do: relay_stream(fd, chunk, prefix, kind)
        receive_reply(fd, conn, prefix, kind, deadline)
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> {:failed, "timeout"}
    end
  end

  defp settle(conn, message) do
    if OnDeviceVoice.reply_failure?(conn, message),
      do: {:failed, "reply_failure"},
      else: answered(conn, message)
  end

  defp answered(conn, %Message{} = message) do
    hide_markers(message)
    {:answer, message.content, conn.space_id}
  end

  # A route marker is for the front door, never for people: the hop's reply
  # sits in the person's own DM with that agent (task 01a2239d stage 6). A
  # reply that is only a marker is soft-deleted (hidden from every view);
  # one with words around the marker keeps just the words. The front door
  # still reads the original text it was handed.
  defp hide_markers(%Message{content: content} = message) when is_binary(content) do
    if Regex.match?(marker(), content) do
      case strip_markers(content) do
        "" -> Chat.delete_message(message)
        words -> Chat.edit_message(message, words)
      end
    end

    :ok
  end

  defp hide_markers(_message), do: :ok

  defp deadline, do: System.monotonic_time(:millisecond) + timeout_ms()

  # A router chunk that may be a route marker is held; everything else is
  # relayed. A forward's chunks never carry a marker on to the user.
  defp relay_stream(fd, %{text: text}, prefix, :router) do
    unless Regex.match?(marker_prefix(), text), do: relay_chunk(fd, prefix <> text, false)
  end

  defp relay_stream(fd, %{text: text}, prefix, :forward) do
    relay_chunk(fd, prefix <> Regex.replace(marker(), text, ""), false)
  end

  defp relay_chunk(fd, text, done) do
    ChatPubSub.broadcast(
      fd.origin.space_id,
      {:agent_reply_chunk,
       %{
         space_id: fd.origin.space_id,
         chunk_id: fd.chunk_id,
         text: text,
         done: done,
         participant_id: fd.participant_id
       }}
    )
  end

  # ── the front door's reply ────────────────────────────────────────────

  defp post_final(fd, content, answered_by, hop_space_id) do
    Chat.post_message(%{
      space_id: fd.origin.space_id,
      thread_id: fd.origin.thread_id,
      participant_id: fd.participant_id,
      content_type: "text",
      content: content,
      metadata: %{
        "source" => "voice_front_door",
        "reply_to_message_id" => fd.origin.id,
        "agent_id" => fd.agent.id,
        "front_door" => %{"answered_by" => answered_by, "hop_space_id" => hop_space_id}
      }
    })
  end

  # Nobody can answer: the turn's terminal failure (task 01a2239d stage 3),
  # posted the way a reply-failure notice is (system participant, kind
  # `reply_failure`, this front door's id), so the Voice tab shows it as its
  # declined line and the native poll returns `state: "failed"`. ONE per
  # turn: a second dispatch of the same message (the router and a direct
  # respond/1, or a redelivery) posts nothing, by the ETS claim and by the
  # notice row itself.
  defp post_no_agent(fd) do
    cond do
      ReplyFailure.Dedupe.claim_no_agent(fd.agent.id, fd.origin.id) == :duplicate -> :deduped
      no_agent_posted?(fd) -> :deduped
      true -> insert_no_agent(fd)
    end
  end

  defp no_agent_posted?(fd) do
    agent_id = fd.agent.id
    message_id = fd.origin.id

    Repo.exists?(
      from(m in Message,
        where:
          m.space_id == ^fd.origin.space_id and m.content_type == "system" and
            is_nil(m.deleted_at) and
            fragment("?->>'kind'", m.metadata) == "reply_failure" and
            fragment("?->>'cause'", m.metadata) == "no_agent" and
            fragment("?->>'agent_id'", m.metadata) == ^agent_id and
            fragment("?->>'message_id'", m.metadata) == ^message_id
      )
    )
  end

  defp insert_no_agent(fd) do
    with {:ok, system} <-
           Platform.Orchestration.ExecutionSpace.ensure_system_participant(fd.origin.space_id) do
      Chat.post_message(%{
        space_id: fd.origin.space_id,
        thread_id: fd.origin.thread_id,
        participant_id: system.id,
        content_type: "system",
        content: @no_agent_line,
        metadata: %{
          "kind" => "reply_failure",
          "agent_id" => fd.agent.id,
          "message_id" => fd.origin.id,
          "cause" => "no_agent"
        }
      })
    end
  end

  # ── parsing the router's reply ────────────────────────────────────────

  @doc """
  Splits a router reply into the agent id of its ONE route marker (or nil)
  and the rest of the text with every marker stripped. Two markers, or an
  empty id, route nowhere.

      iex> Platform.Meetings.VoiceFrontDoor.parse_reply("[[route:abc]]")
      {"abc", ""}
      iex> Platform.Meetings.VoiceFrontDoor.parse_reply("Sure. [[route:]] It is 3.")
      {nil, "Sure. It is 3."}
  """
  @spec parse_reply(String.t() | nil) :: {String.t() | nil, String.t()}
  def parse_reply(text) when is_binary(text) do
    id =
      case Regex.scan(marker(), text, capture: :all_but_first) do
        [[id]] when id != "" -> id
        _ -> nil
      end

    {id, strip_markers(text)}
  end

  def parse_reply(_text), do: {nil, ""}

  defp strip_markers(text) when is_binary(text) do
    marker()
    |> Regex.replace(text, "")
    |> String.replace(~r/[ \t]{2,}/u, " ")
    |> String.trim()
  end

  defp strip_markers(_), do: ""

  # ── who answers ───────────────────────────────────────────────────────

  @doc """
  The agents `user` may DM, minus the front door: the roster and every
  possible target.
  """
  @spec candidates(map(), Agent.t() | nil) :: [Agent.t()]
  def candidates(user, front_door \\ nil) do
    user
    |> Chat.dm_agent_candidates("")
    |> Enum.reject(&(front_door?(&1) or (front_door && &1.id == front_door.id)))
  end

  @doc """
  The candidates whose `AgentCapabilities.can_answer_turns/2` is `:ok`,
  reading the model credentials once.
  """
  @spec answerable([Agent.t()]) :: [Agent.t()]
  def answerable(candidates) do
    credentials = CodexAuth.credentials()

    Enum.filter(
      candidates,
      &(AgentCapabilities.can_answer_turns(&1, credentials: credentials) == :ok)
    )
  end

  @doc """
  The candidate the words name, by whole-word display name or `@[Name]`,
  longest name first, or nil.
  """
  @spec named_agent(String.t(), [Agent.t()]) :: Agent.t() | nil
  def named_agent(words, candidates) when is_binary(words) do
    candidates
    |> Enum.filter(&(is_binary(&1.name) and String.trim(&1.name) != ""))
    |> Enum.sort_by(&String.length(&1.name), :desc)
    |> Enum.find(fn agent ->
      name = Regex.escape(String.trim(agent.name))
      Regex.match?(~r/(?<![\p{L}\p{N}_])#{name}(?![\p{L}\p{N}_])/iu, words)
    end)
  end

  def named_agent(_words, _candidates), do: nil

  @doc """
  The router for `user`: the install's Burrow when it is a candidate and is
  running or answerable; else the candidate the user most recently talked
  to in a DM that can answer; else any answerable candidate; else nil.
  """
  @spec router(map(), [Agent.t()]) :: Agent.t() | nil
  def router(user, candidates) do
    ids = MapSet.new(candidates, & &1.id)

    burrow =
      case safe_burrow() do
        %Agent{id: id} = b ->
          if MapSet.member?(ids, id) and
               (Burrow.running?(b) or OnDeviceVoice.answerable?(b) == :ok),
             do: b

        _ ->
          nil
      end

    burrow || recent_answerable(user, candidates)
  end

  defp safe_burrow do
    Burrow.get()
  rescue
    _ -> nil
  end

  defp recent_answerable(_user, []), do: nil

  defp recent_answerable(%{id: user_id}, candidates) do
    by_id = Map.new(candidates, &{&1.id, &1})

    recent =
      from(m in Message,
        join: me in Participant,
        on: me.space_id == m.space_id and me.participant_type == "user",
        join: s in Space,
        on: s.id == m.space_id,
        join: ap in Participant,
        on: ap.space_id == s.id and ap.participant_type == "agent",
        where: me.participant_id == ^user_id and s.kind == "dm" and is_nil(m.deleted_at),
        # The person's own words, never the front door's hops on their behalf.
        where: m.participant_id == me.id and not fragment("? \\? 'front_door'", m.metadata),
        where: ap.participant_id in ^Map.keys(by_id),
        group_by: ap.participant_id,
        order_by: [desc: max(m.inserted_at)],
        select: ap.participant_id
      )
      |> Repo.all()
      |> Enum.map(&Map.get(by_id, &1))

    rest = Enum.reject(candidates, &(&1 in recent))
    Enum.find(recent ++ rest, &(OnDeviceVoice.answerable?(&1) == :ok))
  end

  # ── the router instruction ────────────────────────────────────────────

  @doc """
  The instruction a route hop's body ends with: the roster, one line per
  agent as `id · name · description`, and the rule. Never stored.
  """
  @spec router_instruction([binary()]) :: String.t()
  def router_instruction(roster_ids) when is_list(roster_ids) do
    lines =
      from(a in Agent, where: a.id in ^roster_ids, order_by: [asc: a.name])
      |> Repo.all()
      |> Enum.map(&roster_line/1)
      |> Enum.join("\n")

    """
    (Asked through the Voice front door. Answer briefly if you can. If another agent on this roster clearly owns the question, reply with ONLY [[route:<agent_id>]] and nothing else.
    #{lines})\
    """
  end

  def router_instruction(_), do: router_instruction([])

  defp roster_line(%Agent{} = agent) do
    case description(agent) do
      nil -> "#{agent.id} · #{agent.name}"
      d -> "#{agent.id} · #{agent.name} · #{d}"
    end
  end

  defp description(%{metadata: %{"description" => d}}) when is_binary(d) and d != "", do: d
  defp description(%{metadata: %{"role" => r}}) when is_binary(r) and r != "", do: r
  defp description(_), do: nil

  # ── helpers ───────────────────────────────────────────────────────────

  # Regexes are built per call: OTP 28 refuses them in module attributes.
  defp marker, do: ~r/\[\[\s*route\s*:\s*([^\]\s]*)\s*\]\]/iu

  # Anything that opens like a marker is held back until the reply is final.
  defp marker_prefix, do: ~r/^\s*\[/u

  defp author_user(%Message{participant_id: pid}) do
    with %Participant{participant_type: "user", participant_id: user_id} <-
           Chat.get_participant(pid),
         %{} = user <- Accounts.get_user(user_id) do
      user
    else
      _ -> nil
    end
  end

  defp fd_participant_id(%{agent_participant: %{id: id}}), do: id

  defp on_device?(%Message{metadata: %{"input" => "on_device"}}), do: true
  defp on_device?(_), do: false

  defp origin_turn_id(%Message{metadata: %{"client_turn_id" => id}} = message)
       when is_binary(id) and id != "" do
    if on_device?(message), do: id, else: message.id
  end

  defp origin_turn_id(%Message{id: id}), do: id

  defp log(fd, step, agent_id) do
    Logger.info("[VoiceFrontDoor] origin=#{fd.origin.id} step=#{step} agent=#{inspect(agent_id)}")
  end
end
