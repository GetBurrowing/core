defmodule Platform.Meetings.AssistantFallbackTest do
  @moduledoc """
  The meeting assistant's fallbacks (task 01a223a2 stage 3):

    * `IntentDispatcher` hand-off: with the assistant's voice runtime
      offline, the same words go to the text backup in the meeting chat,
      the backup's reply is tagged `meeting_fallback: "text_backup"`, the
      row closes in the same turn (thinking clears), and the tiers read
      switched; with no backup at all the assistant is down;
    * `meeting_say` with the voice runtime offline posts the words to chat;
    * intent off: an utterance addressed to the assistant by name is
      enqueued to it with no model call;
    * `meeting_activity_push`'s `service` argument moves the tiers.
  """

  use Platform.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Agents.AgentRuntime
  alias Platform.Chat
  alias Platform.Federation
  alias Platform.Federation.RuntimePresence
  alias Platform.Meetings
  alias Platform.Meetings.AssistantFallback
  alias Platform.Meetings.IntentClassifier
  alias Platform.Meetings.IntentDispatcher
  alias Platform.Meetings.AgentActivity
  alias Platform.Meetings.IntentQueue
  alias Platform.Meetings.Meeting
  alias Platform.Meetings.ServiceState
  alias Platform.Repo
  alias PlatformWeb.Components.Meetings.ServiceNotice

  defmodule Responder do
    @moduledoc false
    def maybe_dispatch(signal) do
      send(Application.get_env(:platform, :assistant_fallback_test_pid), {:dispatched, signal})
      :ok
    end
  end

  defmodule ErrProvider do
    @moduledoc false
    def chat(_credentials, _messages, _opts), do: {:error, :boom}
  end

  # Reports every classifier call to the test and answers off_topic.
  defmodule SpyProvider do
    @moduledoc false
    def chat(_credentials, _messages, opts) do
      send(
        Application.get_env(:platform, :assistant_fallback_test_pid),
        {:classifier_called, opts}
      )

      {:ok,
       %{
         content:
           ~s({"intent":"off_topic","target_role":"null","confidence":0.2,"dedupe_key":"off_topic:x","evidence_quote":""}),
         model: "spy",
         usage: %{}
       }}
    end
  end

  # A built-in backup whose model errors inside the dispatch: the failure
  # notice lands before the reply watcher has subscribed.
  defmodule FailingResponder do
    @moduledoc false
    def maybe_dispatch(signal) do
      message = Platform.Repo.get!(Platform.Chat.Message, signal.message_id)
      agent = Platform.Agents.Burrow.get()
      _ = Platform.Chat.ReplyFailure.notify(%{agent: agent, message: message}, :model_error)
      send(Application.get_env(:platform, :assistant_fallback_test_pid), {:dispatched, signal})
      :ok
    end
  end

  defmodule StubChat do
    @moduledoc false
    def chat(_message, _opts),
      do: {:ok, %{content: "stub backup reply", model: "stub", usage: %{}}}
  end

  @app_keys [
    :meeting_assistant_backup,
    :meeting_assistant_responder,
    :assistant_fallback_test_pid,
    :meeting_assistant_backup_timeout_ms
  ]

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Repo, {:shared, self()})
    saved = Map.new(@app_keys, &{&1, Application.fetch_env(:platform, &1)})
    Application.put_env(:platform, :meeting_assistant_responder, Responder)
    Application.put_env(:platform, :assistant_fallback_test_pid, self())

    on_exit(fn ->
      Enum.each(saved, fn
        {key, {:ok, value}} -> Application.put_env(:platform, key, value)
        {key, :error} -> Application.delete_env(:platform, key)
      end)
    end)

    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "af-#{n}@example.com",
        name: "Ada #{n}",
        oidc_sub: "oidc-af-#{n}"
      })

    {:ok, project} =
      Platform.Tasks.create_project(%{
        name: "Fallback #{n}",
        org_id: Platform.TenancyFixtures.acme_org_id()
      })

    {:ok, space} = Chat.create_space(%{name: "AF #{n}", slug: "af-#{n}", kind: "meeting"})

    {:ok, human} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: user.id,
        display_name: user.name,
        joined_at: DateTime.utc_now()
      })

    meeting =
      %Meeting{}
      |> Meeting.changeset(%{
        project_id: project.id,
        chat_space_id: space.id,
        slug: "af-#{n}",
        name: "Fallback meeting",
        livekit_room_name: "meeting-#{Ecto.UUID.generate()}"
      })
      |> Repo.insert!()

    {:ok, room} = Meetings.ensure_room(space.id)
    {:ok, room} = Meetings.activate_room(room)
    {:ok, _pid} = IntentQueue.ensure_started(meeting.id)

    on_exit(fn ->
      IntentQueue.stop(meeting.id)
      ServiceState.reset(room.id)
    end)

    %{user: user, space: space, human: human, meeting: meeting, room: room}
  end

  defp agent!(slug, name) do
    %Agent{}
    |> Agent.changeset(%{slug: slug, name: name, status: "active"})
    |> Repo.insert!()
  end

  # A voice runtime with no LiveKit dispatch target and no socket:
  # `voice_reachable?/1` answers :voice_runtime_offline.
  defp offline_assistant!(user) do
    # Reuse the row migration 20261128210000 seeds on every install.
    agent =
      Repo.one(from(a in Agent, where: a.slug == "meeting-assistant" and is_nil(a.workspace_id))) ||
        agent!("meeting-assistant", "Burrow")

    {:ok, _runtime, _token} =
      Federation.register_voice_runtime(user.id, agent, %{
        metadata: %{"client_info" => %{"features" => ["meeting_voice"]}}
      })

    Repo.reload(agent)
  end

  # An external agent whose runtime is online, so `OnDeviceVoice.answerable?/1`
  # is :ok (mirrors voice_front_door_test.exs).
  defp online_agent!(owner, name \\ "Burrow") do
    n = System.unique_integer([:positive])

    runtime =
      Repo.insert!(%AgentRuntime{
        owner_user_id: owner.id,
        status: "active",
        runtime_id: "rt-af-#{n}",
        display_name: "af-rt"
      })

    RuntimePresence.track(runtime.runtime_id)
    on_exit(fn -> RuntimePresence.untrack(runtime.runtime_id) end)

    agent =
      %Agent{}
      |> Agent.changeset(%{
        slug: "af-agent-#{n}",
        name: name,
        status: "active",
        runtime_type: "external",
        runtime_id: runtime.id
      })
      |> Repo.insert!()

    Repo.update!(Ecto.Changeset.change(runtime, agent_id: agent.id))
    Repo.reload(agent)
  end

  # Makes `agent` the install's Burrow: what `Platform.Agents.Burrow.get/0`
  # resolves (slug burrow, an install-managed runtime).
  defp install_burrow!(agent) do
    AgentRuntime
    |> Repo.get!(agent.runtime_id)
    |> Ecto.Changeset.change(managed_by: "install", harness: "codex")
    |> Repo.update!()

    agent |> Ecto.Changeset.change(slug: "burrow") |> Repo.update!()
  end

  defp await_assistant(room, tier, tries \\ 40) do
    state = ServiceState.get(room.id)

    cond do
      state.assistant.tier == tier -> state
      tries == 0 -> state
      true -> Process.sleep(50) && await_assistant(room, tier, tries - 1)
    end
  end

  defp offline_line?(state) do
    state
    |> ServiceNotice.notices()
    |> Enum.any?(&(&1.text == "Meeting Assistant is offline. Ask it in chat instead."))
  end

  defp spoken!(room, user, text) do
    {:ok, t} =
      Meetings.ensure_transcript(%{room_id: room.livekit_room_name, space_id: room.space_id})

    {:ok, _} =
      Meetings.append_segment(t.id, %{
        "participant_identity" => "user:" <> user.id,
        "speaker_name" => user.name,
        "text" => text,
        "start_time" => 0
      })

    :ok
  end

  defp row!(meeting, room, assistant, text) do
    {:ok, row} =
      IntentQueue.enqueue(meeting.id, %{
        room_id: room.livekit_room_name,
        dedupe_key: "af-#{System.unique_integer([:positive])}",
        classified_intent: "ask_assistant",
        target_agent_id: assistant.id,
        target_agent_slug: assistant.slug,
        chunk_excerpt: text,
        confidence: 1.0,
        transcript_chunk_id: "chunk-#{System.unique_integer([:positive])}",
        source: "vocative"
      })

    row
  end

  defp start_classifier!(opts) do
    name = :"af_classifier_#{System.unique_integer([:positive])}"
    {:ok, pid} = start_supervised({IntentClassifier, Keyword.put(opts, :name, name)})
    _ = :sys.get_state(pid)
    pid
  end

  defp chunk(meeting, room, text) do
    %{
      room_id: room.livekit_room_name,
      meeting_id: meeting.id,
      transcript_id: "t-#{System.unique_integer([:positive])}",
      segment: %{
        "id" => "s-#{System.unique_integer([:positive])}",
        "text" => text,
        "speaker_name" => "Ada"
      }
    }
  end

  defp drain!(meeting) do
    name = :"af_dispatcher_#{System.unique_integer([:positive])}"
    {:ok, pid} = start_supervised({IntentDispatcher, name: name, tick_interval_ms: 60_000})
    _ = :sys.get_state(pid)
    IntentDispatcher.drain(meeting.id, name)
  end

  describe "IntentDispatcher hand-off" do
    test "voice runtime offline: the words go to the text backup in the meeting chat",
         %{user: user, space: space, human: human, meeting: meeting, room: room} do
      assistant = offline_assistant!(user)
      backup = agent!("burrow-backup-#{System.unique_integer([:positive])}", "Backup")
      Application.put_env(:platform, :meeting_assistant_backup, {:agent, backup})

      text = "Burrow, what did we decide about the launch?"
      spoken!(room, user, text)
      row = row!(meeting, room, assistant, text)
      drain!(meeting)

      assert_receive {:dispatched, %{reason: :mention} = signal}, 2_000
      assert signal.space_id == space.id

      asked = Repo.get!(Chat.Message, signal.message_id)
      assert asked.participant_id == human.id
      assert asked.content == text
      assert asked.metadata["meeting_fallback_request"] == "text_backup"

      # Thinking clears in the same turn: the row is closed.
      assert {:ok, %{status: :completed}} = IntentQueue.get(meeting.id, row.id)

      state = ServiceState.get(room.id)
      assert state.assistant.tier == :switched
      assert state.assistant.reason == :answering_from_backup
      assert state.spoken_replies.tier == :switched

      # The tag rides the reply, never the author: the dispatch carries it
      # for a built-in reply, and the request carries it for a runtime reply
      # that names the request.
      assert signal.reply_metadata == %{"meeting_fallback" => "text_backup"}

      {additions, []} =
        Chat.ReplyContext.normalize(
          %{"in_reply_to_message_id" => asked.id},
          space.id,
          signal.participant_id
        )

      assert additions["meeting_fallback"] == "text_backup"

      {:ok, reply} =
        Chat.post_message(%{
          space_id: space.id,
          participant_id: signal.participant_id,
          content: "We ship Tuesday.",
          metadata: additions
        })

      assert reply.metadata["meeting_fallback"] == "text_backup"

      # The backup's next, unrelated post is NOT tagged.
      {:ok, unrelated} =
        Chat.post_message(%{
          space_id: space.id,
          participant_id: signal.participant_id,
          content: "Anything else?"
        })

      refute Map.has_key?(unrelated.metadata || %{}, "meeting_fallback")

      {plain, []} =
        Chat.ReplyContext.normalize(
          %{"in_reply_to_message_id" => unrelated.id},
          space.id,
          human.id
        )

      refute Map.has_key?(plain, "meeting_fallback")
    end

    test "a built-in backup's reply is tagged through the dispatch option, and only it",
         %{user: user, space: space, meeting: meeting, room: room} do
      assistant = offline_assistant!(user)
      backup = agent!("burrow-builtin-#{System.unique_integer([:positive])}", "Backup")
      Application.put_env(:platform, :meeting_assistant_backup, {:agent, backup})
      Application.put_env(:platform, :meeting_assistant_responder, Platform.Chat.AgentResponder)

      saved =
        Map.new(
          [:chat_agent_module, :chat_agent_dispatch_mode],
          &{&1, Application.fetch_env(:platform, &1)}
        )

      Application.put_env(:platform, :chat_agent_module, __MODULE__.StubChat)
      Application.put_env(:platform, :chat_agent_dispatch_mode, :sync)

      on_exit(fn ->
        Enum.each(saved, fn
          {key, {:ok, value}} -> Application.put_env(:platform, key, value)
          {key, :error} -> Application.delete_env(:platform, key)
        end)
      end)

      text = "Burrow, summarise please."
      spoken!(room, user, text)
      _row = row!(meeting, room, assistant, text)
      drain!(meeting)

      backup_participant = Chat.get_agent_participant(space.id, backup)

      replies =
        space.id
        |> Chat.list_messages(top_level_only: true, limit: 20)
        |> Enum.filter(&(&1.participant_id == backup_participant.id))

      assert [reply] = replies
      assert reply.content == "stub backup reply"
      assert reply.metadata["meeting_fallback"] == "text_backup"

      {:ok, unrelated} =
        Chat.post_message(%{
          space_id: space.id,
          participant_id: backup_participant.id,
          content: "Unrelated."
        })

      refute Map.has_key?(unrelated.metadata || %{}, "meeting_fallback")
    end

    test "reply_metadata is a closed key list" do
      assert Chat.ReplyContext.reply_metadata(%{
               "meeting_fallback" => "text_backup",
               "agent_id" => "x"
             }) ==
               %{"meeting_fallback" => "text_backup"}

      assert Chat.ReplyContext.reply_metadata(%{"meeting_fallback" => 1}) == %{}
      assert Chat.ReplyContext.reply_metadata(nil) == %{}
    end

    test "no backup at all: the assistant is down and the row fails", %{
      user: user,
      meeting: meeting,
      room: room
    } do
      assistant = offline_assistant!(user)
      Application.put_env(:platform, :meeting_assistant_backup, :none)
      text = "Burrow, are you there?"
      spoken!(room, user, text)
      row = row!(meeting, room, assistant, text)
      drain!(meeting)

      refute_receive {:dispatched, _}, 200
      assert {:ok, %{status: :dispatch_failed}} = IntentQueue.get(meeting.id, row.id)
      state = ServiceState.get(room.id)
      assert state.assistant.tier == :down
      assert state.assistant.reason == :no_backup
    end

    # v3 stage 2: the front door answers into a person's DM, never a
    # meeting chat, and its answer/1 posts nothing for a meeting payload, so
    # it is never the meeting's backup even though it is loaded.
    test "the front door is never the backup, with VoiceFrontDoor loaded" do
      Application.delete_env(:platform, :meeting_assistant_backup)
      assert Code.ensure_loaded?(Platform.Meetings.VoiceFrontDoor)

      refute match?({:front_door, _}, AssistantFallback.backup())
      assert AssistantFallback.backup() == nil
      assert AssistantFallback.backup_status() == {:error, :no_backup}
    end

    test "an answerable Burrow answers in the MEETING chat, tagged",
         %{user: user, space: space, meeting: meeting, room: room} do
      Application.delete_env(:platform, :meeting_assistant_backup)
      assert Code.ensure_loaded?(Platform.Meetings.VoiceFrontDoor)
      burrow = install_burrow!(online_agent!(user))
      assert {:agent, %Agent{id: id}} = AssistantFallback.backup()
      assert id == burrow.id

      assistant = offline_assistant!(user)
      text = "Burrow, what is next on the agenda?"
      spoken!(room, user, text)
      row = row!(meeting, room, assistant, text)
      drain!(meeting)

      assert_receive {:dispatched, %{reason: :mention} = signal}, 2_000
      assert signal.space_id == space.id
      assert signal.space_id == meeting.chat_space_id
      assert signal.participant_id == Chat.get_agent_participant(space.id, burrow).id
      assert signal.reply_metadata == %{"meeting_fallback" => "text_backup"}

      asked = Repo.get!(Chat.Message, signal.message_id)
      assert asked.space_id == space.id
      assert asked.metadata["meeting_fallback_request"] == "text_backup"

      assert {:ok, %{status: :completed}} = IntentQueue.get(meeting.id, row.id)

      assert %{tier: :switched, reason: :answering_from_backup} =
               ServiceState.get(room.id).assistant
    end

    test "an unanswerable Burrow: assistant down :no_backup, thinking cleared",
         %{user: user, meeting: meeting, room: room} do
      Application.delete_env(:platform, :meeting_assistant_backup)
      burrow = install_burrow!(online_agent!(user))
      runtime = Repo.get!(AgentRuntime, burrow.runtime_id)
      RuntimePresence.untrack(runtime.runtime_id)
      assert AssistantFallback.backup() == nil
      assert AssistantFallback.backup_status() == {:error, :backup_not_answerable}

      assistant = offline_assistant!(user)
      {:ok, _} = AgentActivity.push(meeting.id, assistant.id, :thinking)

      text = "Burrow, are you there?"
      spoken!(room, user, text)
      row = row!(meeting, room, assistant, text)
      drain!(meeting)

      refute_receive {:dispatched, _}, 200
      assert {:ok, %{status: :dispatch_failed}} = IntentQueue.get(meeting.id, row.id)

      state = ServiceState.get(room.id)
      assert %{tier: :down, reason: :no_backup} = state.assistant
      assert AgentActivity.pushed(meeting.id, assistant.id) == nil
      assert offline_line?(state)
    end

    # Seen live: an install's Burrow connected, heartbeating and answerable,
    # whose model login had expired, so no reply ever came. answerable?/1
    # cannot see that; the reply timeout is the guard.
    test "an answerable backup that never posts: :backup_failed, thinking cleared",
         %{user: user, space: space, meeting: meeting, room: room} do
      Application.delete_env(:platform, :meeting_assistant_backup)
      Application.put_env(:platform, :meeting_assistant_backup_timeout_ms, 150)
      burrow = install_burrow!(online_agent!(user))
      assistant = offline_assistant!(user)
      :ok = Chat.PubSub.subscribe(space.id)

      text = "Burrow, can you hear me?"
      spoken!(room, user, text)
      _row = row!(meeting, room, assistant, text)
      drain!(meeting)

      assert_receive {:dispatched, signal}, 2_000
      {:ok, _} = AgentActivity.push(meeting.id, burrow.id, :thinking)
      {:ok, _} = AgentActivity.push(meeting.id, assistant.id, :thinking)
      assert ServiceState.get(room.id).assistant.tier == :switched

      backup_participant_id = signal.participant_id

      assert_receive {:agent_typing, %{participant_id: ^backup_participant_id, typing: false}},
                     2_000

      state = await_assistant(room, :down)
      assert state.assistant.reason == :backup_failed
      assert AgentActivity.pushed(meeting.id, burrow.id) == nil
      assert AgentActivity.pushed(meeting.id, assistant.id) == nil
      assert offline_line?(state)
    end

    test "a tagged reply that lands first cancels the timeout",
         %{user: user, space: space, meeting: meeting, room: room} do
      Application.delete_env(:platform, :meeting_assistant_backup)
      Application.put_env(:platform, :meeting_assistant_backup_timeout_ms, 300)
      _burrow = install_burrow!(online_agent!(user))
      assistant = offline_assistant!(user)

      text = "Burrow, quick one."
      spoken!(room, user, text)
      _row = row!(meeting, room, assistant, text)
      drain!(meeting)

      assert_receive {:dispatched, signal}, 2_000

      {:ok, _reply} =
        Chat.post_message(%{
          space_id: space.id,
          participant_id: signal.participant_id,
          content: "Here you go.",
          metadata: %{"meeting_fallback" => "text_backup"}
        })

      Process.sleep(600)

      assert %{tier: :switched, reason: :answering_from_backup} =
               ServiceState.get(room.id).assistant
    end

    test "a room that is recording still moves the assistant's tier",
         %{user: user, meeting: meeting, room: room} do
      {:ok, _} = room |> Meetings.Room.changeset(%{status: "recording"}) |> Repo.update()
      assert Meetings.get_active_room(room.space_id).id == room.id

      assistant = offline_assistant!(user)
      Application.put_env(:platform, :meeting_assistant_backup, :none)
      text = "Burrow, still there?"
      spoken!(room, user, text)
      _row = row!(meeting, room, assistant, text)
      drain!(meeting)

      assert %{tier: :down, reason: :no_backup} = ServiceState.get(room.id).assistant
    end
  end

  test "say_in_chat posts the assistant's words tagged for the system voice",
       %{user: user, space: space, room: room} do
    assistant = offline_assistant!(user)

    assert {:ok, message_id} =
             AssistantFallback.say_in_chat(
               assistant,
               room.livekit_room_name,
               "Here is the summary."
             )

    message = Repo.get!(Chat.Message, message_id)
    assert message.space_id == space.id
    assert message.metadata["meeting_fallback"] == "text_backup"
    assert ServiceState.get(room.id).spoken_replies.tier == :switched
  end

  test "meeting_activity_push's service argument moves the tiers", %{
    user: user,
    meeting: meeting,
    room: room
  } do
    agent = agent!("voice-svc-#{System.unique_integer([:positive])}", "Voice")

    {:ok, runtime, _token} =
      Federation.register_voice_runtime(user.id, agent, %{
        metadata: %{"client_info" => %{"features" => ["meeting_voice"]}}
      })

    {:ok, _} =
      Meetings.upsert_live_participant(room, %{identity: "agent:#{agent.id}", name: agent.name})

    ctx = %{agent_id: agent.id, runtime_id: runtime.runtime_id}

    assert {:ok, %{service: %{kind: "tts", tier: "switched"}}} =
             Platform.Federation.ToolSurface.execute(
               "meeting_activity_push",
               %{
                 "meeting_id" => meeting.id,
                 "service" => %{"kind" => "tts", "tier" => "switched"}
               },
               ctx
             )

    assert ServiceState.get(room.id).spoken_replies.tier == :switched

    assert {:ok, _} =
             Platform.Federation.ToolSurface.execute(
               "meeting_activity_push",
               %{"meeting_id" => meeting.id, "service" => %{"kind" => "stt", "tier" => "down"}},
               ctx
             )

    assert ServiceState.get(room.id).assistant.tier == :down

    assert {:error, %{recoverable: false}} =
             Platform.Federation.ToolSurface.execute(
               "meeting_activity_push",
               %{
                 "meeting_id" => meeting.id,
                 "service" => %{"kind" => "tts", "tier" => "reduced"}
               },
               ctx
             )
  end

  describe "intent off: addressed by name" do
    test "an utterance whose vocative is the assistant's name is enqueued to it",
         %{user: user, meeting: meeting, room: room} do
      assistant = offline_assistant!(user)

      payload = %{
        room_id: room.livekit_room_name,
        meeting_id: meeting.id,
        segment: %{
          "id" => "s-1",
          "text" => "Burrow, can you summarise the last ten minutes?",
          "speaker_name" => "Ada"
        }
      }

      assert :enqueued =
               IntentClassifier.route_assistant_vocative(
                 payload,
                 room.livekit_room_name,
                 meeting.id
               )

      assert :duplicate =
               IntentClassifier.route_assistant_vocative(
                 payload,
                 room.livekit_room_name,
                 meeting.id
               )

      assert [row] = IntentQueue.list(meeting.id)
      assert row.target_agent_id == assistant.id
      assert row.source == "vocative"
    end

    # The seeded front door is named Burrow and so is the install's own
    # agent: "Burrow, ..." must still reach the meeting-assistant row.
    test "two agents named Burrow: the vocative goes to the meeting assistant",
         %{user: user, meeting: meeting, room: room} do
      assistant = offline_assistant!(user)
      burrow = install_burrow!(online_agent!(user, "Burrow"))
      assert assistant.name == "Burrow"
      assert burrow.name == "Burrow"

      payload = %{
        room_id: room.livekit_room_name,
        meeting_id: meeting.id,
        segment: %{"id" => "s-two", "text" => "Burrow, what did we agree?"}
      }

      assert :enqueued =
               IntentClassifier.route_assistant_vocative(
                 payload,
                 room.livekit_room_name,
                 meeting.id
               )

      assert [row] = IntentQueue.list(meeting.id)
      assert row.target_agent_id == assistant.id
      assert row.target_agent_slug == "meeting-assistant"
    end

    # v3 stage 5 (review F2b): a classifier that errors, or has no assignee,
    # must not leave a named ask silent. The name match runs the ladder.
    test "the classifier errors: an utterance naming the assistant still reaches it",
         %{user: user, meeting: meeting, room: room} do
      assistant = offline_assistant!(user)

      classifier_agent =
        %Agent{}
        |> Agent.changeset(%{
          slug: "af-intent-#{System.unique_integer([:positive])}",
          name: "Intent",
          status: "active",
          kind: "external",
          endpoint_kind: "openai_compat",
          base_url: "http://intent.af.test:11434",
          model: "intent-model"
        })
        |> Repo.insert!()

      {:ok, _} = Platform.Roles.set_override("meetings.intent_classify", classifier_agent.id)

      pid = start_classifier!(provider_module: ErrProvider)
      send(pid, {:transcript_chunk, chunk(meeting, room, "Burrow, what is on the agenda?")})
      _ = :sys.get_state(pid)

      assert [row] = IntentQueue.list(meeting.id)
      assert row.target_agent_id == assistant.id
      assert row.source == "vocative"
    end

    test "no classifier assignee: an utterance naming the assistant still reaches it",
         %{user: user, meeting: meeting, room: room} do
      assistant = offline_assistant!(user)
      assert Platform.Roles.assignee_for("meetings.intent_classify") == nil

      pid = start_classifier!(provider_module: ErrProvider)
      send(pid, {:transcript_chunk, chunk(meeting, room, "Burrow, are you listening?")})
      _ = :sys.get_state(pid)

      assert [row] = IntentQueue.list(meeting.id)
      assert row.target_agent_id == assistant.id
      assert row.source == "vocative"
    end

    test "an utterance addressed to nobody, or to someone else, is not",
         %{user: user, meeting: meeting, room: room} do
      offline_assistant!(user)

      for text <- ["Let's ship it on Tuesday.", "Sam, can you write that up?"] do
        payload = %{
          room_id: room.livekit_room_name,
          meeting_id: meeting.id,
          segment: %{"text" => text}
        }

        assert :skipped =
                 IntentClassifier.route_assistant_vocative(
                   payload,
                   room.livekit_room_name,
                   meeting.id
                 )
      end

      assert IntentQueue.list(meeting.id) == []
    end
  end

  # v3 stage 5 round 2 (review case 2).
  describe "named asks and backup errors" do
    defp classifier_assigned! do
      classifier_agent =
        %Agent{}
        |> Agent.changeset(%{
          slug: "af-intent-#{System.unique_integer([:positive])}",
          name: "Intent",
          status: "active",
          kind: "external",
          endpoint_kind: "openai_compat",
          base_url: "http://intent.af.test:11434",
          model: "intent-model"
        })
        |> Repo.insert!()

      {:ok, _} = Platform.Roles.set_override("meetings.intent_classify", classifier_agent.id)
      classifier_agent
    end

    test "a short named ask routes by name before the content gate, with no model call",
         %{user: user, meeting: meeting, room: room} do
      assistant = offline_assistant!(user)
      classifier_assigned!()

      pid = start_classifier!(provider_module: SpyProvider, debounce_ms: 0)
      send(pid, {:transcript_chunk, chunk(meeting, room, "Burrow, are you still there?")})
      _ = :sys.get_state(pid)

      assert [row] = IntentQueue.list(meeting.id)
      assert row.target_agent_id == assistant.id
      assert row.source == "vocative"
      refute_received {:classifier_called, _opts}
    end

    test "every other chunk's classifier call is bounded at 8 s",
         %{user: user, meeting: meeting, room: room} do
      offline_assistant!(user)
      classifier_assigned!()

      pid = start_classifier!(provider_module: SpyProvider, debounce_ms: 0)

      text = "We should decide whether to ship the release on Tuesday after the review."
      send(pid, {:transcript_chunk, chunk(meeting, room, text)})
      _ = :sys.get_state(pid)

      assert_received {:classifier_called, opts}
      assert opts[:receive_timeout] == 8_000
    end

    test "a backup that errors is down at once, not after the reply timeout",
         %{user: user, meeting: meeting, room: room} do
      Application.delete_env(:platform, :meeting_assistant_backup)
      Application.put_env(:platform, :meeting_assistant_backup_timeout_ms, 30_000)
      burrow = install_burrow!(online_agent!(user))
      assistant = offline_assistant!(user)

      text = "Burrow, should we ship?"
      spoken!(room, user, text)
      _row = row!(meeting, room, assistant, text)
      drain!(meeting)

      assert_receive {:dispatched, signal}, 2_000
      {:ok, _} = AgentActivity.push(meeting.id, burrow.id, :thinking)
      assert ServiceState.get(room.id).assistant.tier == :switched

      message = Repo.get!(Chat.Message, signal.message_id)
      {:ok, _notice} = Chat.ReplyFailure.notify(%{agent: burrow, message: message}, :model_error)

      state = await_assistant(room, :down)
      assert %{tier: :down, reason: :backup_failed} = state.assistant
      assert AgentActivity.pushed(meeting.id, burrow.id) == nil
    end

    test "a backup error notice posted before the watcher starts counts too",
         %{user: user, meeting: meeting, room: room} do
      Application.delete_env(:platform, :meeting_assistant_backup)
      Application.put_env(:platform, :meeting_assistant_backup_timeout_ms, 30_000)
      Application.put_env(:platform, :meeting_assistant_responder, FailingResponder)
      _burrow = install_burrow!(online_agent!(user))
      assistant = offline_assistant!(user)

      text = "Burrow, what next?"
      spoken!(room, user, text)
      _row = row!(meeting, room, assistant, text)
      drain!(meeting)

      assert_receive {:dispatched, _signal}, 2_000
      state = await_assistant(room, :down)
      assert %{tier: :down, reason: :backup_failed} = state.assistant
    end
  end
end
