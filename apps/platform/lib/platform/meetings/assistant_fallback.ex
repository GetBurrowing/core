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

  `backup/0` is the one hook. Today it is the install's Burrow
  (`Platform.Agents.Burrow.get/0`) answering through
  `Platform.Chat.AgentResponder`. Task 01a2239d owns
  `Platform.Meetings.VoiceFrontDoor`; once that module is on main, `backup/0`
  returns `{:front_door, module}` and the hand-off calls its `answer/1`
  instead. That module is never copied here.

  ## Tiers it sets (`Platform.Meetings.ServiceState`)

    * a backup answered: assistant `:switched` (`:answering_from_backup`)
      and spoken replies `:switched` (`:system_voice`), unless a client
      already reported the system voice unavailable (`:reduced`);
    * no backup at all: assistant `:down` (`:no_backup`).

  The queue row is closed `:completed` (or `:dispatch_failed` with no
  backup) in the same call, so the agent's "thinking" clears in one turn.
  Logs ids and reason codes only, never the words.
  """

  require Logger

  import Ecto.Query, only: [from: 2]

  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.Participant
  alias Platform.Meetings
  alias Platform.Meetings.IntentQueue
  alias Platform.Meetings.Meeting
  alias Platform.Meetings.ServiceState
  alias Platform.Repo

  @slug "meeting-assistant"
  @tag "text_backup"
  @front_door Platform.Meetings.VoiceFrontDoor

  @doc "The metadata value a backup reply carries."
  def tag, do: @tag

  @doc "True for the meeting assistant's agent row."
  @spec assistant?(term()) :: boolean()
  def assistant?(%Agent{slug: @slug}), do: true
  def assistant?(_), do: false

  @doc "True when the assistant's voice runtime cannot take the turn."
  @spec voice_unreachable?(Agent.t()) :: boolean()
  def voice_unreachable?(%Agent{} = agent), do: Meetings.voice_reachable?(agent) != :ok

  @doc """
  The text backup: `{:front_door, module}` once task 01a2239d's
  `VoiceFrontDoor` is on main, else `{:agent, %Agent{}}` for the install's
  Burrow, else `nil`. `config :platform, :meeting_assistant_backup` replaces
  it (`:none`, or `{:agent, agent}`) in tests.
  """
  @spec backup() :: {:front_door, module()} | {:agent, Agent.t()} | nil
  def backup do
    case Application.get_env(:platform, :meeting_assistant_backup) do
      :none -> nil
      {:agent, %Agent{}} = injected -> injected
      _ -> default_backup()
    end
  end

  defp default_backup do
    if Code.ensure_loaded?(@front_door) and function_exported?(@front_door, :answer, 1) do
      {:front_door, @front_door}
    else
      case Platform.Agents.Burrow.get() do
        %Agent{} = agent -> {:agent, agent}
        nil -> nil
      end
    end
  end

  @doc """
  Hand an intent row addressed to the assistant to the text backup. Always
  closes the row. Returns `{:ok, :text_backup}` or `{:error, reason}`.
  """
  @spec hand_off(binary(), map(), Agent.t()) :: {:ok, :text_backup} | {:error, atom()}
  def hand_off(meeting_id, row, %Agent{} = assistant) do
    room = room_for_meeting(meeting_id)

    result =
      with {:ok, space_id} <- meeting_space(meeting_id),
           {:ok, target} <- backup_or_error() do
        deliver(target, space_id, row, assistant)
      end

    case result do
      :ok ->
        if room do
          _ = ServiceState.assistant(room.id, :switched, :answering_from_backup)

          if ServiceState.get(room.id).spoken_replies.tier != :reduced,
            do: ServiceState.spoken_replies(room.id, :switched, :system_voice)
        end

        close(meeting_id, row, :completed, %{target_agent_slug: row_target(row, assistant)})
        {:ok, :text_backup}

      {:error, reason} ->
        if room, do: ServiceState.assistant(room.id, :down, down_reason(reason))

        close(meeting_id, row, :dispatch_failed, %{dispatch_failure_reason: :no_backup})
        Logger.info("[AssistantFallback] no text backup meeting=#{meeting_id} reason=#{reason}")
        {:error, reason}
    end
  end

  defp down_reason(:no_backup), do: :no_backup
  defp down_reason(_), do: :backup_failed

  defp backup_or_error do
    case backup() do
      nil -> {:error, :no_backup}
      target -> {:ok, target}
    end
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

  defp deliver({:front_door, module}, space_id, row, _assistant) do
    case module.answer(%{
           space_id: space_id,
           text: row.chunk_excerpt,
           metadata: %{"meeting_fallback" => @tag}
         }) do
      {:error, _} -> {:error, :backup_failed}
      _ -> :ok
    end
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

      :ok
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
    with {:ok, space_id} <- meeting_space(meeting_id), do: Meetings.get_active_room(space_id)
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
