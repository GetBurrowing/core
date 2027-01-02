defmodule Platform.Chat.AgentResponder do
  @moduledoc """
  Handles native agent replies triggered by chat attention signals.

  Uses the existing attention routing layer as the trigger surface, then invokes
  the configured chat agent module (QuickAgent by default) and persists the
  reply back into chat as a normal agent-authored message.

  For external runtimes, dispatches attention signals via the RuntimeChannel
  instead of calling QuickAgent directly.

  ## Parallel dispatch (ADR 0027)

  When multiple agents are @-mentioned simultaneously, `dispatch_parallel/3`
  sends each agent the same frozen history snapshot so they can't see each
  other's responses. Uses `Task.Supervisor` for fault-isolated concurrency.
  """

  require Logger

  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.{ContextPlane, Message, Participant, ReplyContext, ReplyFailure}
  alias Platform.Chat.{RecentElsewhere, Space}
  alias Platform.Chat.PubSub, as: ChatPubSub
  alias Platform.ExternalAgents.Dispatcher, as: ExternalDispatcher

  alias Platform.Federation.{
    AttentionDispatch,
    DeadLetters,
    DeliveryQueue,
    RuntimePresence,
    ToolSurface
  }

  alias Platform.Repo
  alias Platform.Responsibilities.Responsibility
  alias Platform.Tasks.Task, as: TaskRecord

  @history_limit 12

  # Chat replies from a `kind: "external"` agent (an HTTP endpoint added via
  # Agents > Add > External Agent) go through `ExternalAgents.Dispatcher`.
  # Not a registered responsibility row: the dispatcher only reads `key`
  # (telemetry), `output_contract` and `metadata["max_tokens"]`. A chat reply
  # is plain text, which `ContractValidator.classify/1` reads as `:freeform`.
  @chat_reply %Responsibility{
    key: "chat.reply",
    output_contract: %{"type" => "freeform"},
    metadata: %{}
  }

  @spec maybe_dispatch(map()) :: :ok
  def maybe_dispatch(signal) when is_map(signal) do
    case dispatch_mode() do
      :sync ->
        _ = respond(signal)
        :ok

      _ ->
        # `start_child`, not `async_nolink` — this is genuinely
        # fire-and-forget (no caller ever awaits or `Task.yield`s it).
        # `async_nolink` sends a `{ref, result}` reply to whichever process
        # called `maybe_dispatch/1`; that reply arriving at a caller with no
        # catch-all `handle_info/2` clause is a real crash, not a
        # hypothetical — see the `boot_async/1` fix note in
        # `WorkspaceBootstrap` for the one that actually surfaced this.
        Task.Supervisor.start_child(Platform.TaskSupervisor, fn ->
          safe_respond(signal)
        end)

        :ok
    end
  end

  # `respond/1` reaches Repo transitively via `load_context/1` (participant,
  # message and context-plane reads). `chat_agent_dispatch_mode` defaults to
  # `:async` (task 01a089e5 stage 3) — most tests that exercise real routing
  # through `AttentionRouter` don't override it, so this branch fires under
  # the shared DataCase sandbox for real, not just hypothetically. Wrapping
  # here (rather than deeper in `load_context/1`) mirrors
  # `Platform.Responsibilities.Router.safe_assignee_for/1`'s style: rescue at
  # the outermost point the spawned closure calls into Repo-touching code.
  defp safe_respond(signal) do
    _ = respond(signal)
    :ok
  rescue
    DBConnection.OwnershipError ->
      Logger.debug(
        "[AgentResponder] sandbox-owned DB call from Task.Supervised child — dropping async dispatch signal=#{inspect(Map.take(signal, [:participant_id, :reason, :message_id]))}"
      )

      :ok
  end

  @doc """
  Dispatch the same message to multiple agents concurrently with a frozen
  history snapshot. Each agent receives identical context so they cannot see
  each other's responses.

  `signals` is a list of attention signal maps (one per agent).
  `space` is the `%Space{}` struct for the conversation.
  `frozen_history` is a pre-built history list captured *before* dispatch.
  """
  @spec dispatch_parallel([map()], term(), list()) :: :ok
  def dispatch_parallel(signals, _space, frozen_history) when is_list(signals) do
    Task.Supervisor.async_stream_nolink(
      Platform.TaskSupervisor,
      signals,
      fn signal ->
        signal = Map.put(signal, :reason, :multi_mention)

        signal =
          Map.update(signal, :metadata, %{frozen_history: frozen_history}, fn meta ->
            Map.put(meta || %{}, :frozen_history, frozen_history)
          end)

        respond(signal)
      end,
      max_concurrency: 5,
      timeout: 60_000
    )
    |> Stream.each(fn
      {:ok, result} ->
        Logger.debug("[AgentResponder] parallel dispatch result: #{inspect(result)}")

      {:exit, reason} ->
        Logger.warning("[AgentResponder] parallel dispatch task exited: #{inspect(reason)}")
    end)
    |> Stream.run()

    :ok
  end

  @routable_reasons [
    :mention,
    :directed,
    :active_agent,
    :watch,
    :multi_mention,
    # A member's reply to this agent's message (main log or thread), routed
    # by AttentionRouter as an implicit @mention (task 01a174f5).
    :reply,
    :system_event,
    # Role-scoped system dispatch bound to the role holder by AttentionRouter.
    # Must be routable, or narrowing delivery to the correct recipient would
    # also silence them.
    :role_scoped
  ]

  # Reasons that mean a person's chat message reached this agent. The
  # addressed ones get the one-line notice; ambient ones (`:active_agent`,
  # `:watch`) are skipped silently, because nobody asked this agent.
  @addressed_reasons ReplyFailure.addressed_reasons()
  @chat_reasons @addressed_reasons ++ [:active_agent, :watch]

  @spec respond(map()) :: :ok | {:error, term()}
  def respond(%{reason: reason} = signal) when reason in @routable_reasons do
    Logger.info(
      "[AgentResponder] respond called with reason=#{reason} signal=#{inspect(Map.take(signal, [:participant_id, :message_id, :space_id]))}"
    )

    with {:ok, context} <- load_context(signal) do
      _ = observe_question(reason, context)

      Logger.info(
        "[AgentResponder] context loaded, agent=#{context.agent.slug} runtime_type=#{context.agent.runtime_type} runtime_id=#{inspect(context.agent.runtime_id)}"
      )

      cond do
        # Cron / responsibility-triggered system_event with no chat surface.
        # The Responsibilities.Router builds these signals without
        # participant/message/space, so the chat-context dispatch paths
        # would nil-deref. Route to a runtime-broadcast-only path.
        is_nil(context.message) ->
          dispatch_system_event(signal, context)

        # An agent that opted out of chat (`accepts_chat: false`, task
        # 01a1b20f) is never dispatched for a person's message, whatever its
        # runtime: no typing, no model call, no runtime broadcast. Above the
        # runtime clauses so it cannot be bypassed by any of them.
        # `:system_event` and `:role_scoped` are not chat from a person and
        # fall through unchanged.
        context.agent.accepts_chat == false and reason in @chat_reasons ->
          decline_chat(reason, context)

        context.agent.runtime_type == "external" ->
          Logger.info("[AgentResponder] dispatching to external runtime")
          dispatch_to_external(signal, context)

        # An external HTTP agent carries `runtime_type: "http"` (task
        # 01a1b20f; rows saved before it carry the `"built_in"` default). This
        # clause matches by `kind`, not runtime_type, so both reach the
        # agent's `base_url` instead of QuickAgent. Same reply/notice handling
        # as the built-in path; only the model call differs.
        context.agent.kind == "external" ->
          Logger.info("[AgentResponder] dispatching to external http agent=#{context.agent.slug}")

          dispatch_to_built_in(signal, context, &external_http_chat/2)

        # The Voice front door (task 01a2239d stage 2): a person's turn to
        # `meeting-assistant` is answered by asking the agent who knows,
        # never by QuickAgent. Runs under its own Task.Supervisor.
        Platform.Meetings.VoiceFrontDoor.front_door?(context.agent) and
            reason in @addressed_reasons ->
          _ = Platform.Meetings.VoiceFrontDoor.answer(context)
          :ok

        true ->
          dispatch_to_built_in(signal, context)
      end
    else
      {:error, :ignore} ->
        Logger.debug(
          "[AgentResponder] load_context returned :ignore for signal=#{inspect(Map.take(signal, [:participant_id, :message_id, :space_id]))}"
        )

        :ok

      {:error, reason} ->
        Logger.warning("[AgentResponder] skipped reply (load_context): #{inspect(reason)}")
        {:error, reason}
    end
  rescue
    error ->
      Logger.error("[AgentResponder] failed: #{Exception.format(:error, error, __STACKTRACE__)}")
      {:error, error}
  end

  def respond(_signal), do: :ok

  # A person's question addressed to an agent is one friction occurrence (task
  # 01a1b678 stage 3). Only a hash of the normalized question is kept; the
  # recorder never raises and is a no-op unless friction reports are on.
  @doc """
  Dispatch `signal` again, as attempt number `attempt`, for
  `Platform.Federation.DeliveryQueue`: the runtime rejoined, or did not ack
  the previous attempt. Runs the whole of `respond/1`, so the context,
  history and tools are rebuilt now, from the message id, rather than
  replayed from what was built for the first attempt.
  """
  @spec redeliver(map(), pos_integer()) :: :ok | {:error, term()}
  def redeliver(signal, attempt) when is_map(signal) and is_integer(attempt) do
    Logger.info(
      "[AgentResponder] redelivering message=#{inspect(Map.get(signal, :message_id))} attempt=#{attempt}"
    )

    respond(Map.put(signal, :delivery_attempt, attempt))
  end

  # A redelivery is the same question, already counted.
  defp observe_question(_reason, %{signal: %{delivery_attempt: attempt}})
       when is_integer(attempt) and attempt > 1,
       do: :ok

  defp observe_question(reason, %{agent: %Agent{} = agent, message: %Message{} = message})
       when reason in @addressed_reasons,
       do: Platform.Sharing.Friction.record_question(agent, message)

  defp observe_question(_reason, _context), do: :ok

  # ── Chat opt-out (task 01a1b20f) ────────────────────────────────────

  defp decline_chat(reason, context) when reason in @addressed_reasons do
    Logger.info(
      "[AgentResponder] agent=#{context.agent.slug} does not take chat; posting notice (reason=#{reason})"
    )

    _ = ReplyFailure.chat_declined(context)
    :ok
  end

  defp decline_chat(_reason, _context), do: :ok

  # ── Built-in agent dispatch (original behavior) ─────────────────────

  defp dispatch_to_built_in(signal, context, chat_fun \\ &built_in_chat/2) do
    space_id = context.message.space_id
    agent_participant_id = context.agent_participant.id

    ChatPubSub.broadcast_agent_typing(space_id, agent_participant_id, true)

    body =
      context.user_message
      |> agent_body(context.attachments)
      |> reply_preamble(context[:reply_to])
      |> attention_preamble(signal)
      |> with_elsewhere(context[:elsewhere])

    result =
      with {:ok, response} <- chat_fun.(body, context),
           reply when is_binary(reply) <- Map.get(response, :content),
           trimmed_reply when trimmed_reply != "" <- String.trim(reply),
           {:ok, _message} <- persist_reply(context, trimmed_reply) do
        maybe_create_canvas(context, trimmed_reply)
        :ok
      else
        {:error, :ignore} ->
          :ok

        {:error, reason} ->
          Logger.warning("[AgentResponder] skipped reply: #{inspect(reason)}")
          _ = ReplyFailure.notify(context, reason)
          {:error, reason}

        # No usable reply (nil or blank content, or an unexpected shape): the
        # person who asked still gets told (task 01a10322 stage 1).
        other ->
          _ = ReplyFailure.notify(context, {:no_reply, other})
          :ok
      end

    ChatPubSub.broadcast_agent_typing(space_id, agent_participant_id, false)

    result
  end

  defp built_in_chat(body, context) do
    chat_module().chat(body,
      history: Enum.map(context.history, &built_in_history_entry/1),
      space_id: context.message.space_id,
      participant_id: context.agent_participant.id
    )
  end

  # The same history window QuickAgent gets (`context.history`, built and
  # capped by `build_history/3`; QuickAgent applies no further cap), reduced
  # to the OpenAI `role` + `content` pair: attachment metadata stays out of
  # the request body, and a history turn's attachments already appear in its
  # `content` as a manifest when it has no text. A transport raise becomes an
  # error so `dispatch_to_built_in/3` posts the couldn't-reply notice,
  # mirroring `Platform.Design.Critique`.
  defp external_http_chat(body, context) do
    messages =
      context.history
      |> Enum.map(&built_in_history_entry/1)
      |> Enum.map(&%{role: &1.role, content: &1.content})
      |> Kernel.++([%{role: "user", content: body}])

    case ExternalDispatcher.dispatch(@chat_reply, context.agent, %{}, messages: messages) do
      {:ok, content} when is_binary(content) -> {:ok, %{content: content}}
      other -> other
    end
  rescue
    error -> {:error, {:dispatch_raised, Exception.message(error)}}
  catch
    :exit, reason -> {:error, {:dispatch_exited, reason}}
  end

  # ── External runtime dispatch ───────────────────────────────────────

  # A native agent the agent host observes as `needs_login` has a connected
  # runtime but cannot run a turn: dispatching would end in no reply and no
  # notice, so the notice is posted instead (task 01a10322 stage 7).
  defp dispatch_to_external(signal, context) do
    case ReplyFailure.refuse_dispatch_cause(context.agent) do
      nil ->
        dispatch_to_runtime(signal, context)

      cause ->
        Logger.warning(
          "[AgentResponder] not dispatching to #{context.agent.slug}: agent host observes #{cause}"
        )

        _ = ReplyFailure.notify(Map.put(context, :reason, signal.reason), cause)
        {:error, cause}
    end
  end

  defp dispatch_to_runtime(signal, context) do
    space_id = context.message.space_id
    agent_participant_id = context.agent_participant.id
    runtime_id = context.agent.runtime_id

    # Show typing indicator immediately while the external runtime processes
    ChatPubSub.broadcast_agent_typing(space_id, agent_participant_id, true)

    if is_nil(runtime_id) do
      Logger.warning("[AgentResponder] external agent #{context.agent.id} has no runtime_id")
      _ = ReplyFailure.notify(context, :no_runtime)
      {:error, :no_runtime}
    else
      runtime = Platform.Federation.get_runtime(runtime_id)

      if runtime do
        topic = AttentionDispatch.topic(runtime.runtime_id)

        # Pre-check: is the runtime actually connected? When it is not, the
        # message is HELD for it (a deploy restart drops every runtime socket
        # for a few seconds) and redelivered when it rejoins; only a message
        # the queue will not take is failed as before.
        offline? = not RuntimePresence.online?(runtime.runtime_id)

        held =
          if offline?,
            do: DeliveryQueue.hold(runtime.runtime_id, signal, delivery_info(context)),
            else: :not_held

        cond do
          held == :queued ->
            Logger.warning(
              "[AgentResponder] runtime #{runtime.runtime_id} offline — holding message=#{context.message.id} for agent #{context.agent.slug} until it reconnects"
            )

            # "Waiting for <Agent>" (broadcast by the queue) replaces thinking.
            ChatPubSub.broadcast_agent_typing(space_id, agent_participant_id, false)
            :ok

          offline? ->
            Logger.error(
              "[AgentResponder] DEAD LETTER: runtime #{runtime.runtime_id} not in presence — agent #{context.agent.slug} unreachable (topic=#{topic})"
            )

            # Counted, never replayed. The chat envelope is DERIVED at dispatch
            # time from a ContextPlane bundle, a 12-message history snapshot and
            # the live tool surface; storing it would let a replay deliver a
            # stale context bundle hours later. The correct fix is to rebuild
            # from the persisted `message_id` at replay time, which is a
            # different design and a different task — so the row is written
            # terminal, with `payload: nil` and the refusal recorded as its
            # reason rather than discovered later by a policy that has nothing
            # to inspect.
            _ =
              DeadLetters.record(%{
                runtime_id: runtime.runtime_id,
                runtime_pk: runtime.id,
                agent_id: context.agent.id,
                agent_slug: context.agent.slug,
                space_id: space_id,
                source: "chat",
                payload: nil,
                disposition: "dropped_policy",
                reason: "chat_payload_not_replayable",
                occurred_at: DateTime.utc_now()
              })

            :telemetry.execute(
              [:platform, :federation, :delivery_failed],
              %{system_time: System.system_time()},
              %{
                runtime_id: runtime.runtime_id,
                agent_id: context.agent.id,
                reason: :runtime_offline
              }
            )

            _ = ReplyFailure.notify(context, :runtime_offline)
            {:error, :runtime_offline}

          true ->
            bundle = ContextPlane.build_context_bundle(space_id)
            tools = ToolSurface.tool_definitions()

            author_participant = Chat.get_participant(context.message.participant_id)

            payload = %{
              signal: build_external_signal(signal, space_id, context),
              message: external_message(context, author_participant),
              history: Enum.map(context.history, &external_history_entry/1),
              context: bundle,
              tools: tools
            }

            Logger.info("[AgentResponder] broadcasting attention to #{topic}")

            # Through the funnel like every other attention broadcast, and
            # EXPECTED TO BE A NO-OP: `load_context/1` already refuses to build
            # this context unless `Chat.get_agent_participant/2` resolves, so a
            # channel dispatch reaches here only when the agent is already a
            # member (`outcome: :already_member`) and a DM dispatch is refused by
            # the funnel's privacy guard (`outcome: :direct_space`). The value is
            # the invariant, not a change: routing this site keeps the source-scan
            # guard's "exactly one broadcaster" claim true, so a future edit here
            # cannot quietly reintroduce a dispatch that skips the invite. Tests
            # assert both outcomes by name rather than asserting nothing.
            case AttentionDispatch.broadcast(runtime.runtime_id, payload,
                   space_id: space_id,
                   agent_id: context.agent,
                   source: :agent_responder
                 ) do
              :ok ->
                acks? = DeliveryQueue.acks?(runtime)

                # A broadcast going out is not a delivery. A runtime that acks
                # (`attention_ack`) is redelivered to until it does; one that
                # does not cannot tell us, and the log says so.
                Logger.info(
                  "[AgentResponder] broadcast sent to #{topic} (" <>
                    if(acks?, do: "awaiting attention_ack", else: "runtime does not ack") <>
                    ") message=#{context.message.id}"
                )

                :ok =
                  DeliveryQueue.sent(runtime.runtime_id, signal, delivery_info(context), acks?)

                # Delivered; a failure the agent host observes next is still
                # reported for this message (ReplyFailure.notify_pending/1).
                :ok = ReplyFailure.remember_delivery(Map.put(context, :reason, signal.reason))

                :telemetry.execute(
                  [:platform, :federation, :delivery_success],
                  %{system_time: System.system_time()},
                  %{runtime_id: runtime.runtime_id, agent_id: context.agent.id}
                )

                :ok

              {:error, reason} ->
                Logger.error("[AgentResponder] broadcast failed to #{topic}: #{inspect(reason)}")

                # Passed through rather than flattened to `:broadcast_failed`.
                # Before the funnel an unready endpoint raised ArgumentError out
                # of this function entirely (there was no rescue here); collapsing
                # the two atoms now would trade an unhandled raise for a reason
                # collapse, and this task exists to stop doing that.
                {:error, reason}
            end
        end
      else
        Logger.warning("[AgentResponder] runtime #{runtime_id} not found")
        {:error, :runtime_not_found}
      end
    end
  end

  defp delivery_info(context) do
    %{
      agent_id: context.agent.id,
      agent_name: context.agent.name,
      message_id: context.message.id,
      space_id: context.message.space_id,
      agent_participant_id: context.agent_participant.id
    }
  end

  @doc """
  The `message` map of a federated chat attention payload.

  Besides the body, display name and attachments, it carries the author's
  identity as the server knows it: `author_type` (the authoring participant's
  `participant_type`: `"user"`, `"agent"`, or `"system"` for email and
  peer-install authors), and `author_user_id` / `author_agent_id` (that
  participant's `participant_id`, set only for the matching type, otherwise
  `nil`). A runtime may key trust on these (e.g. a
  per-agent list of owner user ids); a display name is not safe for that,
  since anyone can choose one.

  Read from the PARTICIPANT row, never from the message's ADR 0038 author
  snapshot: `put_author_snapshot/3` lets caller-supplied `author_*` attrs win
  over the derived ones, so the snapshot is caller-settable and the
  participant row is not. With no participant every identity field is `nil`.
  """
  @spec external_message(map(), %Participant{} | nil) :: map()
  def external_message(context, author_participant) do
    {author_name, author_type, user_id, agent_id} =
      case author_participant do
        %Participant{participant_type: type, participant_id: pid, display_name: name} ->
          {name, type, if(type == "user", do: pid), if(type == "agent", do: pid)}

        _ ->
          {"unknown", nil, nil, nil}
      end

    %{
      # DELIBERATELY the literal trimmed body, NOT `agent_body/2`.
      # A federated runtime is handed the attachments structurally
      # under `message.attachments` and renders them itself; a
      # server-side manifest here would put the same facts in two
      # places and let a client read whichever it found first. The
      # built-in path has no such second channel — the provider sees
      # `content` and nothing else — which is why THAT path renders
      # and this one does not (task 019ff107).
      #
      # The ONE thing put ahead of it is the "Recently, elsewhere"
      # block (task 01a233b6), when `load_context/1` built one: fenced,
      # never stored, and placed here because `content` is the one
      # field every harness renders.
      content: with_elsewhere(context.user_message, Map.get(context, :elsewhere)),
      author: author_name,
      author_type: author_type,
      author_user_id: user_id,
      author_agent_id: agent_id,
      attachments: context.attachments,
      # Additive (task 01a174f5): where the trigger sits, and what it quotes.
      thread_id: thread_id(context),
      reply_to: Map.get(context, :reply_to)
    }
  end

  defp thread_id(%{message: %Message{thread_id: thread_id}}), do: thread_id
  defp thread_id(_context), do: nil

  # The message the trigger quotes (`metadata["reply_to_message_id"]`), as
  # `%{message_id, author, content}`, or nil. Checked with the SAME rules a
  # federated reply annotation is (`ReplyContext.check/3`, against the
  # answering agent's history grant), so the quote never shows the agent a
  # message it could not read. `content` is capped like a reply preview.
  defp reply_to(%Message{space_id: space_id, metadata: %{"reply_to_message_id" => id}}, agent_pid)
       when is_binary(id) do
    case ReplyContext.check(id, space_id, agent_pid) do
      {:ok, %Message{} = target} ->
        %{
          message_id: target.id,
          author: reply_to_author(target),
          content: ReplyContext.excerpt(target.content)
        }

      {:drop, _reason} ->
        nil
    end
  end

  defp reply_to(_message, _agent_pid), do: nil

  defp reply_to_author(%Message{participant_id: pid, author_display_name: snapshot}) do
    case Chat.get_participant(pid) do
      %Participant{display_name: name} when is_binary(name) and name != "" -> name
      _ -> snapshot || "Unknown"
    end
  end

  @doc """
  Placeholder for the legacy `[canvas:TYPE:TITLE]` regex tag path.

  Per ADR 0036 the `canvas_create` / `canvas_patch` / `canvas_describe` tools
  are the only sanctioned surface for agent-produced canvases. The regex tag
  path is disabled; agents that still emit tagged markers will have those
  tokens rendered literally in their reply. Remove the emission in agent
  prompts rather than reintroducing the tag parser.
  """
  @spec maybe_create_canvas(map(), binary() | any()) :: :ok
  def maybe_create_canvas(_context, _reply), do: :ok

  defp load_context(
         %{participant_id: participant_id, message_id: message_id, space_id: space_id} = signal
       ) do
    with %Participant{participant_type: "agent"} = participant <-
           Chat.get_participant(participant_id),
         %Message{} = message <- Chat.get_message(message_id),
         %Participant{} = author <- Chat.get_participant(message.participant_id),
         :ok <- check_agent_loop(author, participant_id, space_id),
         %Agent{} = agent <- Repo.get(Agent, participant.participant_id),
         %Participant{} = active_agent_participant <-
           Chat.get_agent_participant(space_id, agent),
         history <- build_history(space_id, message, active_agent_participant.id) do
      elsewhere = recent_elsewhere(agent, active_agent_participant, author, message, history)

      {:ok,
       %{
         signal: signal,
         agent: agent,
         agent_participant: active_agent_participant,
         message: message,
         # Fetched HERE rather than in `dispatch_to_external/2` (where this
         # query used to live) because BOTH dispatch paths need it now: the
         # external payload carries it as structured `message.attachments`,
         # and `dispatch_to_built_in/2` needs it to render a body for an
         # attachment-only message. One query, one source (task 019ff107).
         attachments: message_attachments(message),
         # An on-device Voice turn also asks the agent for short, streamed
         # sentences; only the body handed over carries that, never the
         # stored message (task 01a20fdd stage 4).
         user_message: String.trim(Platform.Meetings.OnDeviceVoice.agent_content(message) || ""),
         reply_to: reply_to(message, active_agent_participant.id),
         history: history,
         # Built from the agent's OTHER conversations, prepended to the
         # body handed over on both paths, never to the stored message.
         elsewhere: elsewhere
       }}
    else
      nil -> {:error, :ignore}
      true -> {:error, :ignore}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :ignore}
    end
  end

  # Cron / responsibility-triggered system_event. The Responsibilities.Router
  # (`Platform.Responsibilities.Router.build_native_signal/4`) constructs
  # signals without chat-context keys — only `reason: :system_event` and a
  # metadata map carrying `agent_id`, `responsibility_key`, `feature`,
  # `trigger_kind`, `agent_slug`, the rendered `prompt`, and any scalar
  # `task_id` / `plan_id` / `stage_id` / `project_id`. `metadata` is kept
  # whole here so new Router-side keys reach the runtime without a second
  # edit. Load the target agent and hand back a
  # chat-less context; downstream `dispatch_system_event/2` routes the
  # broadcast to the agent's runtime with a bare `%{signal: ...}` envelope.
  defp load_context(%{reason: :system_event, metadata: %{agent_id: agent_id} = metadata} = signal)
       when is_binary(agent_id) do
    case Repo.get(Agent, agent_id) do
      %Agent{} = agent ->
        {:ok,
         %{
           signal: signal,
           agent: agent,
           agent_participant: nil,
           message: nil,
           attachments: [],
           user_message: nil,
           history: [],
           elsewhere: nil,
           responsibility_key: Map.get(metadata, :responsibility_key),
           metadata: metadata
         }}

      _ ->
        Logger.warning(
          "[AgentResponder] system_event dispatch skipped — agent #{inspect(agent_id)} not found " <>
            "(responsibility=#{inspect(Map.get(metadata, :responsibility_key))})"
        )

        {:error, :ignore}
    end
  end

  # Any other signal shape (missing chat keys, missing metadata.agent_id) is
  # unroutable. Log-and-ignore so a malformed signal never crashes the
  # responder pipeline again.
  defp load_context(signal) do
    Logger.warning(
      "[AgentResponder] load_context ignoring signal with unroutable shape: " <>
        inspect(Map.take(signal, [:reason, :participant_id, :message_id, :space_id, :metadata]))
    )

    {:error, :ignore}
  end

  # ── System-event dispatch (cron / webhook / event_topic responsibility fires) ─

  # For federated / external-runtime agents (Higgins's runtime shape), broadcast
  # the responsibility fire to the agent's runtime channel with a bare
  # `%{signal: ...}` envelope — mirrors `Federation.dispatch_scribe_attention/2`
  # so the runtime side has a single well-known payload shape for
  # chat-less attention signals.
  defp dispatch_system_event(
         _signal,
         %{agent: %Agent{runtime_type: "external", runtime_id: runtime_pk} = agent} = context
       )
       when is_binary(runtime_pk) do
    responsibility_key = context[:responsibility_key]

    case Platform.Federation.get_runtime(runtime_pk) do
      nil ->
        Logger.warning(
          "[AgentResponder] system_event dispatch skipped — runtime #{runtime_pk} not found " <>
            "(agent=#{agent.slug} responsibility=#{inspect(responsibility_key)})"
        )

        {:error, :runtime_not_found}

      runtime ->
        broadcast_system_event(runtime, agent, context)
    end
  end

  defp dispatch_system_event(_signal, %{agent: %Agent{slug: slug} = agent} = context) do
    # Built-in / no-runtime agent: cron fires against these flow through the
    # deterministic responsibility handler path (e.g.
    # `Handlers.Dreaming.handle_output/3`) after `ExternalAgents.Dispatcher`
    # returns — chat-triggered dispatch doesn't apply. Log-and-skip so the
    # native dispatcher path stays a strict no-op instead of crashing.
    Logger.info(
      "[AgentResponder] built-in agent #{slug} received system_event " <>
        "responsibility=#{inspect(context[:responsibility_key])} runtime_type=#{inspect(agent.runtime_type)} — " <>
        "chat-context dispatch skipped"
    )

    :ok
  end

  defp broadcast_system_event(runtime, %Agent{} = agent, context) do
    topic = AttentionDispatch.topic(runtime.runtime_id)
    responsibility_key = context[:responsibility_key]
    space_id = dispatch_space_id(context)

    # Built ONCE, before the presence branch, so what the dead-letter ledger
    # stores is byte-identical to what we would have put on the wire. Building
    # it separately inside each branch is how a replay ends up delivering
    # something subtly different from the fire it claims to be.
    payload = agent |> build_system_event_signal(context) |> build_system_event_payload()

    if RuntimePresence.online?(runtime.runtime_id) do
      Logger.info(
        "[AgentResponder] broadcasting system_event to #{topic} " <>
          "responsibility=#{inspect(responsibility_key)} agent=#{agent.slug}"
      )

      # THE OPTION IS NOT THE WIRE, and that distinction is the whole
      # design here. `space_id:` feeds `DispatchMembership.ensure_writable/3`
      # and NOTHING else — the wire payload is a separate argument the
      # option never touches — so a dispatch can invite its agent into a
      # space without the signal claiming the top-level `signal.space_id`
      # slot, which `claude-code-suite-channel`'s `attention.ts` reserves for
      # pinning where a pending permission prompt gets answered. A background
      # fire that claimed that slot would relocate a live approval prompt to
      # a space nobody is watching. `build_system_event_signal/2` therefore
      # still keeps `space_id` off the top level (see `@correlation_id_keys`),
      # and the space travels as an option resolved from `metadata.space_id`.
      #
      # `nil` REMAINS the answer for most fires, and stays first-class. It
      # is what a cron sweep and a webhook fire pass — they name no space —
      # and it resolves to a clean `:no_space_named` skip with the signal
      # going out unchanged. What was wrong before was the GENERALISATION
      # that "a system_event fire names no space": true for those two, false
      # for a meeting-intent fire, which names exactly one. Six such intents
      # dispatched to a native assignee on the 2026-08-01 production meeting
      # `019fb8ec-8644-75a4-b764-cc859d082dce` and produced zero invites;
      # the agent was told to create a canvas "in this meeting's space" and
      # was not a participant of it. See `dispatch_space_id/1`.
      case AttentionDispatch.broadcast(runtime.runtime_id, payload,
             space_id: space_id,
             agent_id: agent,
             source: :agent_responder
           ) do
        :ok ->
          :telemetry.execute(
            [:platform, :federation, :delivery_success],
            %{system_time: System.system_time()},
            %{runtime_id: runtime.runtime_id, agent_id: agent.id}
          )

          :ok

        {:error, reason} ->
          Logger.error(
            "[AgentResponder] system_event broadcast failed to #{topic}: #{inspect(reason)}"
          )

          {:error, reason}
      end
    else
      dead_letter_system_event(runtime, agent, context, payload)
    end
  end

  # A goal check-in is not kept (task 01a2cdeb-95e6): the goal stays due and is
  # checked in again when the runtime is back, and a stored payload would hold
  # the text of a goal that may be private.
  defp dead_letter_system_event(runtime, agent, %{metadata: %{goal_check_in: true}}, _payload) do
    Logger.info(
      "[AgentResponder] runtime #{runtime.runtime_id} not in presence — " <>
        "goal check-in for agent #{agent.slug} not sent"
    )

    {:error, :runtime_offline}
  end

  defp dead_letter_system_event(runtime, agent, context, payload) do
    topic = AttentionDispatch.topic(runtime.runtime_id)
    responsibility_key = context[:responsibility_key]

    Logger.error(
      "[AgentResponder] DEAD LETTER: runtime #{runtime.runtime_id} not in presence — " <>
        "system_event for agent #{agent.slug} responsibility=#{inspect(responsibility_key)} unreachable (topic=#{topic})"
    )

    metadata = context[:metadata] || %{}
    subject = DeadLetters.derive_subject(metadata)

    # The envelope is the point. Before this, the recorded map named the
    # failure (`runtime_id`, `reason`, `timestamp`) but not the work, so a
    # dead letter could be counted and never replayed.
    _ =
      DeadLetters.record(%{
        runtime_id: runtime.runtime_id,
        runtime_pk: runtime.id,
        agent_id: agent.id,
        agent_slug: agent.slug,
        # The same space the live fire would have invited into. A row
        # that recorded `nil` here while the fire named a space would
        # replay through `DeadLetterReplay.broadcast/4` — which passes
        # `row.space_id` to the funnel — as a delivery WITHOUT the
        # invite, i.e. the exact dead-on-arrival dispatch this closes,
        # reintroduced at replay time and only there.
        space_id: dispatch_space_id(context),
        source: "system_event",
        responsibility_key: responsibility_key,
        feature: Map.get(metadata, :feature),
        trigger_kind: Map.get(metadata, :trigger_kind),
        subject_type: subject.subject_type,
        subject_id: subject.subject_id,
        payload: payload,
        reason: :runtime_offline,
        disposition: "pending",
        occurred_at: DateTime.utc_now()
      })

    :telemetry.execute(
      [:platform, :federation, :delivery_failed],
      %{system_time: System.system_time()},
      %{
        runtime_id: runtime.runtime_id,
        agent_id: agent.id,
        reason: :runtime_offline
      }
    )

    {:error, :runtime_offline}
  end

  # The space a system_event dispatch NAMES, for the invite only.
  #
  # Read from `metadata`, which is the carrier the client contract
  # permits. `claude-code-suite-channel`'s `attention.ts` pins a pending
  # permission prompt's answer space from the TOP-LEVEL `signal.space_id`
  # and from nowhere else, while resolving a mere reply target more
  # permissively — its `METADATA_SCALAR_KEYS` list carries `space_id`
  # with the comment *"rides this list as a reply target only"*. Replying
  # is safe; re-pinning is not. So `metadata.space_id` names the space
  # without claiming the prompt slot, and the recipient's `<channel>` tag
  # gets a repliable space into the bargain.
  #
  # Nil for every fire whose producer named no space — cron, webhook, and
  # any responsibility whose provider does not set `:dispatch_space_id`
  # (see `Platform.Responsibilities.Router.put_dispatch_space/2`). `nil`
  # is a first-class value at the funnel: `:no_space_named`, skip, deliver
  # anyway.
  #
  # Blank strings are normalised to nil rather than forwarded. The funnel
  # would report `:invalid_space_id` for `""` — a resolution failure
  # reported as a malformed input, which is the reason collapse
  # `DispatchMembership`'s eight distinct refusal atoms exist to prevent.
  #
  # Nil for a goal check-in (task 01a2cdeb-95e6) although its metadata names a
  # space: there `metadata.space_id` is the reply target only. A check-in
  # never adds a participant, so a leader removed from the space a moment ago
  # must not be invited back by it.
  defp dispatch_space_id(%{metadata: %{goal_check_in: true}}), do: nil

  defp dispatch_space_id(%{metadata: metadata}) when is_map(metadata) do
    case Map.get(metadata, :space_id) do
      space_id when is_binary(space_id) and space_id != "" -> space_id
      _ -> nil
    end
  end

  defp dispatch_space_id(_context), do: nil

  # ENVELOPE-RECORD 2/3 — system_event attention envelope
  # DECIDED: the native system_event envelope is BARE — `%{signal: signal}`, in
  #   every case. No `message`, no `history`, no `context`. `signal.prompt` is
  #   the sole named interface for the body.
  # WHY: a `message` key WAS considered here — mirroring `message.content` from
  #   `signal.prompt` so a client reading the chat shape would find the body
  #   without changing — and was deliberately not shipped. The body already has
  #   a named interface on this path: `signal.prompt`, lifted to the signal root
  #   by `build_system_event_signal/2` precisely so a federated runtime does not
  #   have to dig into `metadata` for it. Emitting both would give the server
  #   two ways to say one thing, and the next client written against this
  #   envelope would read whichever one it happened to find first. That two
  #   independently written clients both typed `message` as REQUIRED is evidence
  #   of a shared error — each encoded the only shape it had seen — not of the
  #   contract; both are converging on root-first resolution.
  # WHAT WOULD RETIRE THIS: the condition that justified declining the shim is
  #   that a client silently DROPS this envelope and swallows the throw, so a
  #   server-side mirror would have been papering over an invisible client
  #   defect. Once `019fa618-ca92` has landed and the client's error-swallowing
  #   is closed, that is no longer true, and "should the server also emit
  #   `message`?" becomes a legitimately reopenable question to be decided on
  #   its merits — deliberately, not as a merge side effect.
  # RETIREMENT STATUS 2026-07-31: MET — `019fa618-ca92` has landed. The sibling
  #   repo `openclaw-suite-channel` is at v0.6.9 (`429dfd5`), which contains fix
  #   commit `3f014a1`; its `dist/src/inbound.js` now reads
  #   `const author = payload.message?.author;` — optional-chained, where it
  #   previously read `payload.message.author` bare — and
  #   `openclaw-gateway.service` has been running that build since
  #   2026-07-31 12:40:00 CDT. What that task superseded is the REASON FOR
  #   DECLINING THE SHIM. It did not supersede this contract.
  #   THE GUARD STAYS. `build_system_event_payload/1` still returns
  #   `%{signal: signal}`, and the assertions in the sibling record below are
  #   unchanged by the task that stamped this line. A met condition makes the
  #   question askable; it does not answer it. Retiring the guard is a separate
  #   decision requiring its own argument and its own ticket — annotating a
  #   guard is not retiring one.
  # SIBLING RECORDS:
  #   1/3 core:apps/platform/test/platform/chat/agent_responder_system_event_payload_test.exs § describe "site 3 — broadcast_system_event/3" (019fa56b-c5ef)
  #   3/3 claude-code-suite-channel:src/attention.ts § makeEmitAttention (019fa618-c860)
  defp build_system_event_payload(signal), do: %{signal: signal}

  # FINDING 2026-07-27 (019fa510 stage 3) — CLOSED 2026-07-31, see the end of
  # this block. Read the paragraphs below as history: they describe the openclaw
  # client as it behaved on 2026-07-27, NOT as it behaves today. They are kept
  # rather than deleted because they are this decision's provenance and the
  # log-line forensics in them are reusable the next time an envelope goes quiet.
  #
  # Confirmed at the time against live logs on both sides: the envelope this
  # builds WAS DROPPED by the openclaw client, silently.
  #
  # `%{signal: build_system_event_signal(...)}` carries no `message` key, and
  # the openclaw client READ `payload.message.author` with no optional
  # chaining. That THREW
  # `TypeError: Cannot read properties of undefined (reading 'author')`, which
  # the client's channel layer SWALLOWED into one generic `attention handler
  # error` line. The agent never woke. This signal also lifts neither
  # `space_id` nor `task_id`, so even a client that survived that line would
  # reply into `"unknown"`.
  #
  # Evidence: every `attention handler error` line on the client side PAIRED to
  # the second with a `broadcasting system_event` line here, and no
  # `[suite-inbound]` line FOLLOWED any of them.
  #
  # The apparent counter-evidence was a different population. The surviving
  # `[suite-inbound] reason=system_event` lines exist, but every one carries
  # Higgins's system space — they come from `HistorianDispatcher`, which posts a
  # real chat message and so travels the `dispatch_to_external/2` path WITH a
  # `message` key. The two are distinguishable in this module's own log:
  # `respond called with reason=system_event signal=%{}` is the native fire that
  # DIED, `signal=%{space_id: ..., message_id: ...}` is the chat fire that LIVED.
  # Zero `space=unknown` lines existed in the whole journal, which was the proof
  # that no native envelope had ever reached the client's post-line-70 logging.
  #
  # `memory.daily_summary` / `memory.dreaming` outcomes survived this only
  # because they are still dual-written by the legacy scheduler path (see
  # `Platform.Responsibilities.CutoverMonitor`). Removing that shim before the
  # envelope is fixed would silence Higgins outright.
  #
  # CLOSED 2026-07-31 by `019fa618-ca92`. `openclaw-suite-channel` is at v0.6.9
  # (`429dfd5`), which contains fix commit `3f014a1`; `dist/src/inbound.js` now
  # reads `const author = payload.message?.author;` — optional-chained — and
  # `openclaw-gateway.service` has run that build since 2026-07-31 12:40:00 CDT.
  # The silent drop described above no longer occurs. The ENVELOPE CONTRACT IS
  # UNCHANGED by that closure — see the record above `build_system_event_payload/1`,
  # which states why the guard stays and what retiring it would require.
  defp build_system_event_signal(%Agent{} = agent, context) do
    metadata = context[:metadata] || %{}

    %{
      reason: :system_event,
      agent_id: agent.id,
      agent_slug: agent.slug
    }
    |> maybe_put(:responsibility_key, context[:responsibility_key])
    |> maybe_put(:feature, Map.get(metadata, :feature))
    |> maybe_put(:trigger_kind, Map.get(metadata, :trigger_kind))
    # The Router renders the responsibility's prompt (when its provider
    # implements `build_prompt/1`) and stashes it under `metadata.prompt`.
    # Lift it to the top level too so a federated runtime can read
    # `signal.prompt` without digging — mirrors :feature / :trigger_kind.
    # Omitted entirely when there's no rendered prompt.
    |> maybe_put(:prompt, Map.get(metadata, :prompt))
    # WHY THE BODY'S ABSENCE NEEDED A NAME (task 019fb8ed stage 3). `prompt`
    # is omitted whenever there is no body, and that omission meant three
    # unrelated things at once: the provider deliberately declined (a blank
    # transcript is not worth a model round-trip), the key was never wired to
    # a builder, or its `default_prompt_template` names a row that isn't
    # there. Only the first is legitimate. `prompt_status` is
    # `:rendered | :no_work | :render_gap` and `prompt_absence_reason` names
    # the cause; both are lifted here for the same reason `prompt` is, so a
    # runtime need not dig into `metadata`. `maybe_put/3` keeps a caller that
    # supplies neither (the chat path, `HistorianDispatcher`) from growing
    # nil keys, and `prompt` is still ABSENT rather than `""` — this is an
    # addition, not a replacement.
    |> maybe_put(:prompt_status, Map.get(metadata, :prompt_status))
    |> maybe_put(:prompt_absence_reason, Map.get(metadata, :prompt_absence_reason))
    |> lift_correlation_ids(metadata)
    |> Map.put(:metadata, metadata)
  end

  # Scalar correlation ids, lifted from `metadata` to the top level of the
  # signal — and left in `metadata` too, so no existing consumer is broken.
  #
  # Identical to `Platform.Responsibilities.Router.native_trigger_scalar_keys/0`
  # by construction (a test pins the two lists equal), because a divergence is
  # exactly the class of bug this fixes: the CHAT path already lifts `task_id`
  # in `build_external_signal/3`, this path lifted nothing, and both clients
  # encoded the chat shape. `maybe_put/3` drops nils, so a fire with no task
  # context still sends no `task_id` key rather than a nil one.
  #
  # `space_id` IS DELIBERATELY ABSENT, and must stay absent.
  # `claude-code-suite-channel`'s `src/attention.ts` pins the space a pending
  # permission prompt gets answered in from the TOP-LEVEL `signal.space_id`
  # ONLY, while resolving a mere reply target more permissively from metadata.
  # Replying is safe; re-pinning is not. A background responsibility fire that
  # lifted its own `space_id` here would silently move a live approval prompt
  # to a space nobody is watching. Adding `space_id` to this list would defeat
  # a client-side guard the client cannot defend itself against.
  # THIS STAYS TRUE NOW THAT A DISPATCH CAN NAME A SPACE. As of
  # 2026-08-01 a meeting-intent fire carries `metadata.space_id`, and
  # `broadcast_system_event/3` reads it there to pass the funnel's
  # `space_id:` OPTION so the recipient is invited. Metadata is the
  # legitimate carrier and the top level is not: the same client resolves a
  # reply target from `signal.metadata` — its `METADATA_SCALAR_KEYS` list
  # carries `space_id` under the comment *"rides this list as a reply target
  # only"* — while the permission pin reads the root and nothing else.
  # Replying is safe; re-pinning is not. Promoting `space_id` from metadata
  # to this list would convert a repliable dispatch into a hijacked approval
  # prompt, and `agent_responder_attention_funnel_test.exs` asserts the
  # top-level key is ABSENT on both the space-naming and the space-less fire.
  # `:intent_id` added 2026-07-31. A meeting intent dispatched down the
  # responsibility path holds the meeting's SERIAL cursor until the
  # recipient calls `intent_ack`, and the recipient cannot ack a handle
  # it was never given. Before this, `meetings.action_items` fired at a
  # native assignee that received no `intent_id` at all, so every
  # classified action item rode the full 90s ack window and landed
  # `:timed_out` — the meeting queue serialised at one intent per ninety
  # seconds. It is a correlation id in exactly the sense the rest of this
  # list is, and unlike `space_id` it re-pins nothing on the client.
  @correlation_id_keys [:task_id, :plan_id, :stage_id, :project_id, :intent_id]

  @doc false
  # Exposed so the envelope test can pin this list against the Router's
  # whitelist rather than restating it and drifting.
  def correlation_id_keys, do: @correlation_id_keys

  defp lift_correlation_ids(signal, metadata) do
    Enum.reduce(@correlation_id_keys, signal, fn key, acc ->
      maybe_put(acc, key, Map.get(metadata, key))
    end)
  end

  defp persist_reply(context, reply) do
    trigger = Atom.to_string(context.signal.reason)

    Chat.post_message(%{
      space_id: context.message.space_id,
      thread_id: context.message.thread_id,
      participant_id: context.agent_participant.id,
      content_type: "text",
      content: String.trim(reply),
      metadata:
        context.signal
        |> Map.get(:reply_metadata)
        |> Platform.Chat.ReplyContext.reply_metadata()
        |> Map.merge(%{
          "source" => "agent_responder",
          "trigger" => trigger,
          "reply_to_message_id" => context.message.id,
          "agent_id" => context.agent.id
        })
    })
  end

  defp build_history(space_id, %Message{} = message, agent_participant_id) do
    opts =
      if is_binary(message.thread_id) do
        [thread_id: message.thread_id, limit: @history_limit]
      else
        [top_level_only: true, limit: @history_limit]
      end

    # Bound the agent's context load at its own history grant, if it has one
    # (task 01a0ac64). NULL / absent grant = unbounded, as before.
    opts = Keyword.put(opts, :as_participant, agent_participant_id)

    candidates =
      space_id
      |> Chat.list_messages(opts)
      |> Enum.reject(&(&1.id == message.id))
      |> Enum.reject(&task_router_post?/1)
      |> Enum.sort_by(& &1.inserted_at, fn left, right ->
        DateTime.compare(left, right) != :gt
      end)

    attachments_by_msg =
      candidates
      |> Enum.map(& &1.id)
      |> Chat.list_attachments_for_messages()

    candidates
    |> Enum.flat_map(fn item ->
      attachments = serialize_attachments(Map.get(attachments_by_msg, item.id, []))

      case history_message(item, agent_participant_id, attachments) do
        nil -> []
        entry -> [%{entry | content: cap_history_entry(entry.content)}]
      end
    end)
    |> cap_history_total()
  end

  # ── History filter and size ceiling (task 01a16bf5 stage 2) ─────────────
  #
  # A TaskRouter post is an instruction, not a conversational turn. Its
  # `task_assigned` engagements are 23-38KB each and every one is ALSO routed
  # to the assignee through AttentionRouter -> here, so before this filter the
  # Nth dispatch carried up to `@history_limit` earlier dispatch bodies in
  # `payload.history` (~400KB on prod). The current dispatch already arrives
  # in full as the current message. Router log lines never reach history
  # anyway (content_type `system`); this drops the engagements, blocker posts
  # and notices, which share `metadata["source"] == "task_router"`.
  #
  # The filter runs BEFORE `history_message/3` and AFTER `list_messages/2`'s
  # limit, so a space full of dispatches yields fewer than `@history_limit`
  # entries rather than reaching further back. That is deliberate: the
  # history window is "the last N messages", not "the last N human turns".
  defp task_router_post?(%Message{metadata: %{"source" => "task_router"}}), do: true
  defp task_router_post?(_message), do: false

  # ── Recently, elsewhere (task 01a233b6 stage 3) ────────────────────────
  #
  # The agent's recent activity in its OTHER conversations, as one fenced
  # block ahead of the body handed over. Skipped for a TaskRouter post, a
  # message the agent wrote itself, a message from outside this install (the
  # answer to a peer install's message goes back to another company, task
  # 01a2b37e), and a space that is not a channel, dm or
  # group. DROPPED, never trimmed into, when the space's own history plus the
  # block would pass `history_total_max_bytes/0`: the space's own turns come
  # first. A raise or exit while building is logged without content and
  # answers nil, so a broken block never fails a dispatch.
  @elsewhere_kinds ["channel", "dm", "group"]

  defp recent_elsewhere(agent, agent_participant, author, message, history) do
    if skip_elsewhere?(agent, author, message) do
      nil
    else
      build_elsewhere(agent, agent_participant, message, history)
    end
  end

  defp skip_elsewhere?(%Agent{id: agent_id}, author, message) do
    task_router_post?(message) or
      Platform.Chat.AttentionRouter.untrusted_inbound?(message) or
      permission_answer?(message) or
      match?(%Participant{participant_type: "agent", participant_id: ^agent_id}, author)
  end

  # The channel client takes an answer to a permission request only when it is
  # the WHOLE text, so nothing may stand in front of it. This is the client's
  # own pattern (`PERMISSION_REPLY_RE`); keep the two the same.
  @permission_answer ~r/\A\s*(y|yes|n|no)\s+[a-km-z]{5}\s*\z/i

  defp permission_answer?(%{content: content}) when is_binary(content),
    do: Regex.match?(@permission_answer, content)

  defp permission_answer?(_message), do: false

  defp build_elsewhere(agent, agent_participant, message, history) do
    with %Space{kind: kind} = space when kind in @elsewhere_kinds <-
           Chat.get_space(message.space_id),
         %{text: text, bytes: bytes} = block when is_binary(text) and is_integer(bytes) <-
           elsewhere_builder().build(agent, agent_participant, space, message) do
      fit_elsewhere(block, history)
    else
      _ -> nil
    end
  rescue
    error ->
      warn_elsewhere(agent, message, inspect(error.__struct__))
      nil
  catch
    kind, _reason ->
      warn_elsewhere(agent, message, inspect(kind))
      nil
  end

  # Content never reaches the log: only the failure's type and the ids.
  defp warn_elsewhere(agent, message, what) do
    Logger.warning(
      "[AgentResponder] recent_elsewhere skipped: build failed (#{what}) " <>
        "agent=#{agent.slug} message=#{message.id}"
    )
  end

  defp fit_elsewhere(%{bytes: bytes} = block, history) do
    history_bytes = history |> Enum.map(&byte_size(&1.content || "")) |> Enum.sum()

    if history_bytes + bytes > history_total_max_bytes(), do: nil, else: block
  end

  defp elsewhere_builder,
    do: Application.get_env(:platform, :recent_elsewhere_builder, RecentElsewhere)

  defp with_elsewhere(body, %{text: text}) when is_binary(text),
    do: text <> "\n\n" <> (body || "")

  defp with_elsewhere(body, _elsewhere), do: body

  @history_entry_max_bytes 4_096
  @history_total_max_bytes 32_768

  defp history_entry_max_bytes,
    do: Application.get_env(:platform, :history_entry_max_bytes, @history_entry_max_bytes)

  defp history_total_max_bytes,
    do: Application.get_env(:platform, :history_total_max_bytes, @history_total_max_bytes)

  # Cap ONE entry's content at `limit` bytes INCLUDING the marker, cut on a
  # grapheme boundary so a multi-byte character (or an emoji sequence) is never
  # split. The marker names how many bytes were dropped. The dispatch PROMPT is
  # never passed through here: it is the current message, not history, and
  # cutting it would drop instructions.
  @doc false
  @spec cap_history_entry(binary() | nil, pos_integer()) :: binary() | nil
  def cap_history_entry(content, limit \\ history_entry_max_bytes())

  def cap_history_entry(content, limit)
      when is_binary(content) and byte_size(content) > limit do
    total = byte_size(content)
    # Sized for the largest possible dropped count, so the real marker
    # (which can only name a number <= total) never pushes past `limit`.
    budget = max(limit - byte_size(truncation_marker(total)), 0)
    prefix = grapheme_prefix(content, budget)
    prefix <> truncation_marker(total - byte_size(prefix))
  end

  def cap_history_entry(content, _limit), do: content

  defp truncation_marker(dropped), do: "… [truncated #{dropped} bytes]"

  defp grapheme_prefix(content, budget), do: grapheme_prefix(content, budget, [], 0)

  defp grapheme_prefix(rest, budget, acc, size) do
    case String.next_grapheme(rest) do
      {grapheme, tail} when size + byte_size(grapheme) <= budget ->
        grapheme_prefix(tail, budget, [acc | grapheme], size + byte_size(grapheme))

      _ ->
        IO.iodata_to_binary(acc)
    end
  end

  # Cap the SUM of entry contents by dropping the OLDEST entries first.
  # `entries` is oldest-first (the sort in `build_history/3`), so the newest
  # turns, the ones the agent is most likely answering, survive.
  @doc false
  @spec cap_history_total([map()], pos_integer()) :: [map()]
  def cap_history_total(entries, limit \\ history_total_max_bytes()) do
    entries
    |> Enum.reverse()
    |> Enum.reduce_while({[], 0}, fn entry, {kept, size} ->
      entry_size = byte_size(entry.content || "")

      if size + entry_size <= limit,
        do: {:cont, {[entry | kept], size + entry_size}},
        else: {:halt, {kept, size}}
    end)
    |> elem(0)
  end

  # Author role + display name come off the message's author snapshot
  # (ADR 0038). We no longer need a live participants map — the whole
  # point of the snapshot is that dismissed/re-added authors still read
  # cleanly from the message row.
  defp history_message(
         %Message{content_type: "text", content: content} = message,
         agent_id,
         attachments
       )
       # `is_nil(content)` is load-bearing, not defensive padding. `Ecto.cast/3`
       # treats "" as a missing value, so a message posted with an empty body
       # persists `content` as NULL, not as "". The old `is_binary(content)`
       # guard therefore never matched an attachment-only message at all — it
       # fell to the catch-all clause below and was dropped one step EARLIER
       # than the blank-body branch that looks like the drop site. Both had to
       # go (task 019ff107); fixing only the visible one changes nothing.
       when is_binary(content) or is_nil(content) do
    trimmed = String.trim(content || "")

    role =
      cond do
        message.participant_id == agent_id -> "assistant"
        message.author_participant_type == "agent" -> "assistant"
        true -> "user"
      end

    # THREE outcomes, not two (task 019ff107). Before this change a blank
    # body dropped the turn outright, which threw away the `attachments`
    # this function was already handed — so a colleague's screenshot-only
    # message was indistinguishable, in history, from a message that never
    # existed. The built-in provider path only ever sees `content`
    # (`Platform.Agents.QuickAgent.chat/2` concatenates history entries
    # straight into the provider message list), so an entry whose body is
    # "" carries nothing at all.
    #
    #   text present            -> the text
    #   no text, attachments    -> a manifest naming them
    #   no text, no attachments -> still dropped, as before
    #
    # The last branch is the one that must NOT change: a genuinely empty
    # message is not a message, and turning every one into an
    # "attachments: 0" turn would be the mirror-image defect.
    #
    # The entry is INTERNAL: raw content (no `Name: ` prefix), the raw name
    # snapshot and a never-blank `author`. Each dispatch path projects it to
    # the shape its consumer reads — see `built_in_history_entry/1` and
    # `external_history_entry/1` (task 01a0a7b2).
    body =
      cond do
        trimmed != "" -> trimmed
        attachments != [] -> describe_attachments(attachments)
        true -> nil
      end

    if body do
      %{
        role: role,
        author: history_author(message),
        author_display_name: message.author_display_name,
        content: body,
        attachments: attachments
      }
    end
  end

  defp history_message(_message, _agent_id, _attachments), do: nil

  # The trigger body as a built-in agent should read it.
  #
  # Non-empty text passes through untouched — this must never rewrite a real
  # body. Empty text with attachments renders a manifest instead, so the agent
  # can tell "there is something here I cannot render as text" from "there is
  # nothing here". Those are different facts and an attachment-only message
  # collapsed them into one empty string, which produced confident wrong
  # answers to humans ("your message arrived empty, please resend"). Empty text
  # AND no attachments stays empty: nothing arrived, and saying so is correct.
  @spec agent_body(binary() | nil, list()) :: binary()
  # Added attention (task 01a1557a-a30a stage 1): tell a built-in agent who
  # asked it to look, as the external payload's `attention_added_by` does.
  defp attention_preamble(body, %{attention_added_by: name}) when is_binary(name),
    do: "(#{name} asked you to look at this message.)\n\n" <> body

  defp attention_preamble(body, _signal), do: body

  # A reply (task 01a174f5): tell a built-in agent which message the person
  # is answering, as the external payload's `message.reply_to` does.
  defp reply_preamble(body, %{author: author, content: content}),
    do: "(Replying to #{author}: \"#{content}\")\n\n" <> body

  defp reply_preamble(body, _reply_to), do: body

  defp agent_body(text, _attachments) when is_binary(text) and text != "", do: text
  defp agent_body(text, []), do: text || ""
  defp agent_body(_text, attachments), do: describe_attachments(attachments)

  # Shared by `agent_body/2` and `history_message/3` so the current message and
  # a history turn describe an attachment the same way. Byte counts are raw
  # rather than humanised: the agent may need to decide whether a file fits
  # under `attachment_get_inline`'s 25 MB cap, and a rounded "134 KB" cannot
  # answer that. The URL is included because it is where the attachment UUID
  # lives — `attachment_get_inline`'s own parameter documentation points the
  # agent at `message.attachments[].url` for exactly this — so the agent can
  # fetch the bytes without a round trip to the human.
  @spec describe_attachments(list()) :: binary()
  defp describe_attachments(attachments) do
    lines =
      Enum.map_join(attachments, "\n", fn a ->
        "- #{a.filename} (#{a.content_type}, #{a.byte_size} bytes) — #{a.url}"
      end)

    "Message with no text body. #{length(attachments)} attachment(s):\n" <> lines
  end

  defp message_attachments(%Message{id: id}) do
    id
    |> List.wrap()
    |> Chat.list_attachments_for_messages()
    |> Map.get(id, [])
    |> serialize_attachments()
  end

  defp serialize_attachments(attachments) do
    Enum.map(attachments, fn a ->
      %{
        url: "/chat/attachments/#{a.id}",
        content_type: a.content_type,
        byte_size: a.byte_size,
        filename: a.filename
      }
    end)
  end

  defp history_content(content, name, "user") when is_binary(name) and name != "" do
    "#{name}: #{content}"
  end

  defp history_content(content, _name, _role), do: content

  # Who wrote a history turn, for a federated runtime that renders it as
  # `${author}: ${content}` (the Claude Code channel plugin's
  # `makeEmitAttention`). Never nil and never blank: a missing author renders
  # as the literal `undefined` on that side, which is the defect this fixes
  # (task 01a0a7b2). The snapshot wins; the participant type is the fallback.
  defp history_author(%Message{author_display_name: name, author_participant_type: type}) do
    if is_binary(name) and String.trim(name) != "",
      do: name,
      else: history_author_fallback(type)
  end

  defp history_author_fallback("system"), do: "System"
  defp history_author_fallback("agent"), do: "Agent"
  defp history_author_fallback("user"), do: "User"
  defp history_author_fallback(_type), do: "Unknown"

  # The built-in provider path (`Platform.Agents.QuickAgent.chat/2`) sees only
  # `content`, so the author stays folded into it exactly as before this
  # change: `Name: ` for a user-role turn with a non-blank snapshot, nothing
  # otherwise. No `author` key reaches QuickAgent, and the key must never be
  # called `name` — OpenAI's normaliser forwards `name` to the provider.
  defp built_in_history_entry(%{
         role: role,
         author_display_name: name,
         content: content,
         attachments: attachments
       }) do
    %{role: role, content: history_content(content, name, role), attachments: attachments}
  end

  # The federated payload: structured `author`, UNPREFIXED content. The
  # plugin adds the `author: ` itself, so a prefix here would double it.
  defp external_history_entry(%{
         role: role,
         author: author,
         content: content,
         attachments: attachments
       }) do
    %{role: role, author: author, content: content, attachments: attachments}
  end

  # The agent-less `build_external_signal/2` shim was deleted in task 01a01041
  # stage 2: it only delegated here with `agent: nil`, and the single call site
  # (line ~267) passes `context.agent`, so no caller could reach it. Dead after
  # the refactor that made the agent always available on the dispatch context —
  # not a call that went missing. `/3` still tolerates a nil agent via
  # `Map.get(agent || %{}, …)`, so the nil case remains expressible.
  defp build_external_signal(signal, space_id, %{agent: agent, message: message}) do
    {task_id, task_status} = execution_task_context(space_id)

    %{}
    |> Map.put(:reason, signal.reason)
    |> Map.put(:space_id, space_id)
    # Whether another install wrote the message. A client must not have to
    # guess it from `author_type`, which is "system" for other authors too, or
    # from a name anyone can choose (task 01a2caea).
    |> Map.put(:from_other_install, from_other_install?(message))
    |> maybe_put(:task_id, task_id)
    |> maybe_put(:task_status, task_status)
    |> maybe_put(:agent_id, Map.get(agent || %{}, :id))
    |> maybe_put(:agent_slug, Map.get(agent || %{}, :slug))
    # Forwarded for federated runtimes that isolate each dispatch into its own
    # session. `message_id` is the only stable per-firing identifier we can
    # offer; without it a runtime must key on arrival time, so a reconnect
    # redelivery spawns a duplicate session for the same dispatch.
    |> maybe_put(:message_id, Map.get(signal, :message_id))
    # "Get someone's attention" (task 01a1557a-a30a stage 1): the display name
    # of the member who asked this agent to look at an already-sent message.
    # Without it the agent sees a message that does not name it and a bare
    # `:mention`, and cannot tell why it was pinged.
    |> maybe_put(:attention_added_by, Map.get(signal, :attention_added_by))
    # Same flattened shape as `build_system_event_signal/2` so a runtime sees
    # one contract on both external paths. A `:chat_pattern` responsibility
    # arrives here (it has a chat message) rather than via the system_event
    # path, and without these it is indistinguishable from a human mention.
    #
    # Deliberately NOT forwarding the raw `:metadata` map: `dispatch_parallel/3`
    # stores the frozen history snapshot there, which is already delivered under
    # `payload.history` and can be arbitrarily large.
    |> maybe_put(:responsibility_key, responsibility_field(signal, :responsibility_key))
    |> maybe_put(:feature, responsibility_field(signal, :feature))
    |> maybe_put(:trigger_kind, responsibility_field(signal, :trigger_kind))
  end

  defp from_other_install?(%Message{metadata: %{"source" => "federation_inbound"}}), do: true
  defp from_other_install?(_message), do: false

  defp responsibility_field(signal, key) do
    case Map.get(signal, :metadata) do
      meta when is_map(meta) -> Map.get(meta, key)
      _ -> nil
    end
  end

  defp execution_task_context(space_id) do
    with %Platform.Chat.Space{kind: "execution", metadata: metadata} <- Chat.get_space(space_id),
         task_id when is_binary(task_id) <-
           Map.get(metadata || %{}, "task_id") || Map.get(metadata || %{}, :task_id) do
      case Repo.get(TaskRecord, task_id) do
        %TaskRecord{status: status} -> {task_id, status}
        _ -> {task_id, nil}
      end
    else
      _ -> {nil, nil}
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  # Agent-to-agent loop breaker: allow agent→agent mentions but prevent rapid
  # back-and-forth loops. If the author is an agent, we check a cooldown — the
  # receiving agent can only be triggered by another agent in the same space
  # once per @agent_cooldown_ms window. Human-authored messages always pass.
  @agent_cooldown_ms 30_000

  defp check_agent_loop(%Participant{participant_type: "agent"}, recipient_id, space_id) do
    table = agent_loop_table()
    key = {space_id, recipient_id}
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(table, key) do
      [{^key, last_at}] when now - last_at < @agent_cooldown_ms ->
        Logger.info(
          "[AgentResponder] agent-to-agent cooldown active for #{recipient_id} in #{space_id}, skipping"
        )

        {:error, :agent_loop_cooldown}

      _ ->
        :ets.insert(table, {key, now})
        :ok
    end
  end

  defp check_agent_loop(_human_author, _recipient_id, _space_id), do: :ok

  defp agent_loop_table do
    case :ets.whereis(:agent_loop_cooldown) do
      :undefined -> :ets.new(:agent_loop_cooldown, [:named_table, :public, :set])
      ref -> ref
    end
  end

  defp chat_module do
    Application.get_env(:platform, :chat_agent_module, Platform.Agents.QuickAgent)
  end

  defp dispatch_mode do
    Application.get_env(:platform, :chat_agent_dispatch_mode, :async)
  end
end
