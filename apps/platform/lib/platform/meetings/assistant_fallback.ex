defmodule Platform.Meetings.AssistantFallback do
  @moduledoc """
  The meeting assistant's text backup (task 01a223a2 stage 3).

  When an intent addressed to the `meeting-assistant` row reaches
  `Platform.Meetings.IntentDispatcher` and that row's voice runtime is not
  reachable (`Meetings.voice_reachable?/1`), or `Meetings.say/4` answers
  `{:error, :voice_runtime_offline}`, the same words go to a text backup
  instead, and its reply lands in the meeting's chat space within the same
  turn, tagged `metadata.meeting_fallback = "text_backup"` (stage 4 speaks
  tagged replies with the system voice).

  ## The backup

  `backup/0` is the one hook: the install's Burrow
  (`Platform.Agents.Burrow.get/0`) when `OnDeviceVoice.answerable?/1` on it
  is `:ok`, answering in the MEETING chat through
  `Platform.Chat.AgentResponder`; otherwise nil. `backup_status/0` says why
  there is none (`:no_backup` or `:backup_not_answerable`).

  The Voice front door (`Platform.Meetings.VoiceFrontDoor`, task 01a2239d)
  is never the backup (v3 stage 2): it answers into the person's own DM,
  never a meeting chat, and its `answer/1` posts nothing for a meeting
  payload, so routing here through it would report success over a reply
  that never comes.

  ## A reply that never comes

  `answerable?/1` cannot see a backup whose model login has expired: it is
  connected and heartbeating, and never replies. So every hand-off starts
  one watcher under `Platform.TaskSupervisor`: if no message tagged
  `meeting_fallback: "text_backup"` from the backup lands in the meeting
  chat within `timeout_ms/0` (`:meeting_assistant_backup_timeout_ms`,
  default 20 s), the assistant moves to `:down` (`:backup_failed`) and the
  backup's and the assistant's "thinking" are cleared. A reply that lands
  first ends the watcher.

  ## Tiers it sets (`Platform.Meetings.ServiceState`)

    * a backup answered: assistant `:switched` (`:answering_from_backup`)
      and spoken replies `:switched` (`:system_voice`), unless a client
      already reported the system voice unavailable (`:reduced`);
    * no backup at all, or one that cannot answer: assistant `:down`
      (`:no_backup`), "thinking" cleared;
    * a backup that was asked and never replied: assistant `:down`
      (`:backup_failed`).

  The queue row is closed `:completed` (or `:dispatch_failed` with no
  backup) in the same call, so the agent's "thinking" clears in one turn.
  Logs ids and reason codes only, never the words.
  """

  require Logger

  import Ecto.Query, only: [from: 2]

  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.Message
  alias Platform.Chat.Participant
  alias Platform.Chat.PubSub, as: ChatPubSub
  alias Platform.Meetings
  alias Platform.Meetings.AgentActivity
  alias Platform.Meetings.IntentQueue
  alias Platform.Meetings.Meeting
  alias Platform.Meetings.OnDeviceVoice
  alias Platform.Meetings.ServiceState
  alias Platform.Repo

  @slug "meeting-assistant"
  @tag "text_backup"
  @default_timeout_ms 20_000
  # `Platform.Chat.ReplyFailure`'s notice kind (its `@kind`).
  @failure_kind "reply_failure"

  @doc "The metadata value a backup reply carries."
  def tag, do: @tag

  @doc "True for the meeting assistant's agent row."
  @spec assistant?(term()) :: boolean()
  def assistant?(%Agent{slug: @slug}), do: true
  def assistant?(_), do: false

  @doc "True when the assistant's voice runtime cannot take the turn."
  @spec voice_unreachable?(Agent.t()) :: boolean()
  def voice_unreachable?(%Agent{} = agent), do: Meetings.voice_reachable?(agent) != :ok

  @doc "The reply watcher's timeout, read per call from `:meeting_assistant_backup_timeout_ms`."
  @spec timeout_ms() :: pos_integer()
  def timeout_ms,
    do: Application.get_env(:platform, :meeting_assistant_backup_timeout_ms, @default_timeout_ms)

  @doc """
  The text backup: `{:agent, %Agent{}}` for the install's Burrow when it can
  answer, else `nil`. `config :platform, :meeting_assistant_backup` replaces
  it (`:none`, or `{:agent, agent}`) in tests.
  """
  @spec backup() :: {:agent, Agent.t()} | nil
  def backup do
    case backup_status() do
      {:ok, target} -> target
      {:error, _reason} -> nil
    end
  end

  @doc """
  `backup/0` with the reason there is none: `{:ok, {:agent, agent}}`,
  `{:error, :no_backup}` (no Burrow row) or `{:error, :backup_not_answerable}`
  (a Burrow that `OnDeviceVoice.answerable?/1` refuses).
  """
  @spec backup_status() ::
          {:ok, {:agent, Agent.t()}} | {:error, :no_backup | :backup_not_answerable}
  def backup_status do
    case Application.get_env(:platform, :meeting_assistant_backup) do
      :none -> {:error, :no_backup}
      {:agent, %Agent{}} = injected -> {:ok, injected}
      _ -> default_backup()
    end
  end

  defp default_backup do
    case Platform.Agents.Burrow.get() do
      %Agent{} = agent ->
        if OnDeviceVoice.answerable?(agent) == :ok,
          do: {:ok, {:agent, agent}},
          else: {:error, :backup_not_answerable}

      nil ->
        {:error, :no_backup}
    end
  end

  @doc """
  Hand an intent row addressed to the assistant to the text backup. Always
  closes the row. Returns `{:ok, :text_backup}` or `{:error, reason}`.
  """
  @spec hand_off(binary(), map(), Agent.t()) :: {:ok, :text_backup} | {:error, atom()}
  def hand_off(meeting_id, row, %Agent{} = assistant) do
    room = room_for_meeting(meeting_id)
    asked_at = DateTime.utc_now()

    result =
      with {:ok, space_id} <- meeting_space(meeting_id),
           {:ok, {:agent, backup} = target} <- backup_or_error(),
           {:ok, backup_participant_id} <- deliver(target, space_id, row, assistant) do
        {:ok, space_id, backup, backup_participant_id}
      end

    case result do
      {:ok, space_id, backup, backup_participant_id} ->
        if room do
          _ = ServiceState.assistant(room.id, :switched, :answering_from_backup)

          if ServiceState.get(room.id).spoken_replies.tier != :reduced,
            do: ServiceState.spoken_replies(room.id, :switched, :system_voice)

          watch_reply(%{
            room_id: room.id,
            meeting_id: meeting_id,
            space_id: space_id,
            participant_id: backup_participant_id,
            backup_agent_id: backup.id,
            agent_ids: [backup.id, assistant.id],
            asked_at: asked_at
          })
        end

        close(meeting_id, row, :completed, %{target_agent_slug: row_target(row, assistant)})
        {:ok, :text_backup}

      {:error, reason} ->
        if room, do: ServiceState.assistant(room.id, :down, down_reason(reason))
        clear_thinking(meeting_id, [assistant.id])

        close(meeting_id, row, :dispatch_failed, %{dispatch_failure_reason: :no_backup})
        Logger.info("[AssistantFallback] no text backup meeting=#{meeting_id} reason=#{reason}")
        {:error, reason}
    end
  end

  defp down_reason(reason) when reason in [:no_backup, :backup_not_answerable], do: :no_backup
  defp down_reason(_), do: :backup_failed

  defp backup_or_error, do: backup_status()

  # ── The reply watcher ─────────────────────────────────────────────────

  defp watch_reply(ctx) do
    _ = Task.Supervisor.start_child(Platform.TaskSupervisor, fn -> await_reply(ctx) end)
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  # Subscribe first, then check the chat: a reply (or a failure notice)
  # posted before the subscription, as a synchronous built-in dispatch does,
  # is found by the read, and one posted after it by the broadcast.
  #
  # A backup that ERRORS (its model call failed: `ReplyFailure` posts its
  # notice in the meeting chat) is down at once (v3 stage 5 round 2); only a
  # backup that says nothing waits out the timeout.
  defp await_reply(ctx) do
    :ok = ChatPubSub.subscribe(ctx.space_id)

    case answered(ctx) do
      :replied ->
        :ok

      :failed ->
        backup_failed(ctx)

      nil ->
        deadline = System.monotonic_time(:millisecond) + timeout_ms()
        receive_reply(ctx, deadline)
    end

    :ok
  end

  defp receive_reply(ctx, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)
    participant_id = ctx.participant_id

    receive do
      {:new_message,
       %Message{participant_id: ^participant_id, metadata: %{"meeting_fallback" => @tag}}} ->
        :ok

      {:new_message, %Message{} = message} ->
        if failure_notice?(message, ctx),
          do: backup_failed(ctx),
          else: receive_reply(ctx, deadline)

      _other ->
        receive_reply(ctx, deadline)
    after
      remaining -> backup_failed(ctx)
    end
  end

  # `ReplyFailure`'s notice for this backup agent: a system line whose
  # metadata names the agent.
  defp failure_notice?(%Message{metadata: %{"kind" => @failure_kind} = meta}, ctx),
    do: meta["agent_id"] == ctx.backup_agent_id

  defp failure_notice?(_message, _ctx), do: false

  # `:replied`, `:failed` (a failure notice for this backup), or nil.
  defp answered(ctx) do
    since = ctx.asked_at |> DateTime.add(-1, :second)

    recent =
      from(m in Message,
        where: m.space_id == ^ctx.space_id,
        where: m.inserted_at >= ^since and is_nil(m.deleted_at)
      )

    cond do
      Repo.exists?(
        from(m in recent,
          where: m.participant_id == ^ctx.participant_id,
          where: fragment("?->>'meeting_fallback'", m.metadata) == ^@tag
        )
      ) ->
        :replied

      Repo.exists?(
        from(m in recent,
          where: fragment("?->>'kind'", m.metadata) == ^@failure_kind,
          where: fragment("?->>'agent_id'", m.metadata) == ^ctx.backup_agent_id
        )
      ) ->
        :failed

      true ->
        nil
    end
  rescue
    # A watcher outliving a test's sandbox owner reads as "no reply yet"; the
    # timeout path touches no database.
    DBConnection.OwnershipError -> nil
    _ -> nil
  end

  # Only a room still answering from the backup is moved: a later turn, a
  # recovered voice runtime or a reset room is left as it is. Touches no
  # database (ETS and PubSub only).
  defp backup_failed(ctx) do
    case ServiceState.get(ctx.room_id).assistant do
      %{tier: :switched, reason: :answering_from_backup} ->
        _ = ServiceState.assistant(ctx.room_id, :down, :backup_failed)

      _ ->
        :ok
    end

    clear_thinking(ctx.meeting_id, ctx.agent_ids)
    _ = ChatPubSub.broadcast_agent_typing(ctx.space_id, ctx.participant_id, false)

    Logger.info(
      "[AssistantFallback] backup did not answer meeting=#{ctx.meeting_id} reason=backup_failed"
    )

    :ok
  end

  defp clear_thinking(meeting_id, agent_ids) do
    Enum.each(agent_ids, &AgentActivity.clear_pushed(meeting_id, &1))
  end

  defp row_target(_row, %Agent{slug: slug}), do: slug

  defp close(meeting_id, row, status, attrs) do
    _ = IntentQueue.transition(meeting_id, row.id, status, attrs)
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp deliver({:agent, %Agent{} = agent}, space_id, row, _assistant) do
    with {:ok, author} <- speaker_participant(space_id, row),
         {:ok, backup} <- backup_participant(space_id, agent),
         {:ok, message} <-
           Chat.post_message(%{
             space_id: space_id,
             participant_id: author.id,
             content: row.chunk_excerpt,
             content_type: "text",
             metadata: %{
               "meeting_fallback_request" => @tag,
               "source" => "meeting_voice",
               # A runtime reply that names this message
               # (`in_reply_to_message_id`) carries the tag
               # (`Chat.ReplyContext.reply_metadata/1`).
               "reply_metadata" => %{"meeting_fallback" => @tag}
             }
           }) do
      # A built-in agent's reply carries it through the dispatch option.
      responder().maybe_dispatch(%{
        reason: :mention,
        participant_id: backup.id,
        message_id: message.id,
        space_id: space_id,
        reply_metadata: %{"meeting_fallback" => @tag}
      })

      {:ok, backup.id}
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :backup_failed}
    end
  end

  # Test seam: `config :platform, :meeting_assistant_responder, Module`.
  defp responder,
    do: Application.get_env(:platform, :meeting_assistant_responder, Platform.Chat.AgentResponder)

  # The words go into the chat as the person who said them: the transcript
  # segment the intent came from names its speaker's identity.
  defp speaker_participant(space_id, row) do
    with %{"participant_identity" => "user:" <> user_id} <- source_segment(row),
         # The identity is transcript data, so it is checked before it meets a
         # binary_id column.
         true <- Platform.UUID.valid?(user_id),
         %Participant{} = participant <-
           Repo.one(
             from(p in Participant,
               where:
                 p.space_id == ^space_id and p.participant_type == "user" and
                   p.participant_id == ^user_id,
               limit: 1
             )
           ) do
      {:ok, participant}
    else
      _ -> {:error, :no_speaker}
    end
  end

  defp source_segment(%{room_id: room_id, chunk_excerpt: excerpt})
       when is_binary(room_id) and is_binary(excerpt) and excerpt != "" do
    case Meetings.get_transcript_for_room(room_id) do
      %{segments: segments} when is_list(segments) ->
        segments
        |> Enum.reverse()
        |> Enum.find(fn seg ->
          is_binary(seg["text"]) and String.starts_with?(seg["text"], excerpt)
        end)

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  defp source_segment(_row), do: nil

  defp backup_participant(space_id, agent) do
    case Chat.get_agent_participant(space_id, agent) do
      %Participant{} = participant -> {:ok, participant}
      nil -> Chat.add_agent_participant(space_id, agent)
    end
  end

  defp meeting_space(meeting_id) do
    case Platform.UUID.valid?(meeting_id) && Repo.get(Meeting, meeting_id) do
      %Meeting{chat_space_id: space_id} when is_binary(space_id) -> {:ok, space_id}
      _ -> {:error, :no_space}
    end
  end

  defp room_for_meeting(meeting_id) do
    with {:ok, space_id} <- meeting_space(meeting_id), do: Meetings.get_live_room(space_id)
  rescue
    _ -> nil
  end

  @doc """
  `Meetings.say/4` answered `{:error, :voice_runtime_offline}` for the
  assistant: post its words in the room's meeting chat as the assistant,
  tagged `metadata.meeting_fallback = "text_backup"`, and mark spoken
  replies `:switched`. Returns `{:ok, message_id}`.
  """
  @spec say_in_chat(Agent.t(), String.t(), String.t()) :: {:ok, binary()} | {:error, atom()}
  def say_in_chat(%Agent{} = agent, room_name, text) when is_binary(text) do
    with %Meetings.Room{space_id: space_id} = room when is_binary(space_id) <-
           Meetings.get_room_by_name(room_name),
         {:ok, participant} <- backup_participant(space_id, agent),
         {:ok, message} <-
           Chat.post_message(%{
             space_id: space_id,
             participant_id: participant.id,
             content: text,
             content_type: "text",
             metadata: %{"meeting_fallback" => @tag}
           }) do
      if ServiceState.get(room.id).spoken_replies.tier != :reduced,
        do: ServiceState.spoken_replies(room.id, :switched, :system_voice)

      {:ok, message.id}
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :no_room}
    end
  end
end
