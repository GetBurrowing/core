defmodule PlatformWeb.ChatLive.Partials.Composer do
  @moduledoc """
  The bottom half of the conversation pane — the archived banner, the
  message scroller, the streaming/typing indicators and the composer.

  Same split as `ChatLive.Partials`, `ChatLive.Partials.ExternalRail`,
  `ChatLive.Partials.Rail`, `ChatLive.Partials.ChatList` and
  `ChatLive.Partials.Conversation` (ADR 0035): function components, no
  state, each taking a declared set of attrs. Extracted from
  `chat_live.html.heex` in task 01a0312e stage 6 as a PURE MOVE — every
  `id`, `phx-hook`, `phx-submit`, `phx-change`, `phx-click`, `data-*`,
  `name` and `style` sits on the element it sat on before.

  This is a SEPARATE FILE from `Partials.Conversation` only because that
  module was already past 900 lines when this region moved; the split is
  BY SECTION inside the one `Partials` namespace, not a parallel scheme.

  The regions, in template order:

    * `archived_banner/1` — `<div id="archived-banner">`, including the
      deletion-scheduled variant and the admin-only Cancel
    * `message_scroller/1` — `<div id="chat-message-scroller">`, the
      message list and both infinite-scroll sentinels
    * `streaming_replies/1` — the in-flight agent reply bubbles
    * `typing_indicator/1` — the agent-typing dots
    * `composer/1` — `<div class="... compose-input-area safe-area-bottom">`,
      the compose form (with the staged tray and the attachments file
      input inside it) and the no-participant error line

  ## NO COMPONENT HERE MAY ADD A WRAPPER ELEMENT

  `#chat-message-scroller` is the flex child of `#chat-drop-zone`, and the
  `min-h-0` on it is load-bearing (the comment inside `message_scroller/1`
  says why). **Any element interposed between the flex parent and this
  scroller breaks the chain even though every class string is intact** —
  the interposed div gets the default `min-height: auto`, the list stops
  shrinking, and with 80+ messages the composer and bottom-tab nav go off
  the bottom of the screen on iOS Safari / PWA standalone. That failure is
  invisible to a class-string diff and to every unit test in the suite.

  So each component here renders the MOVED element as its template root.
  A Phoenix function component emits exactly what its template emits, so
  `<.message_scroller ... />` produces `#chat-message-scroller` as a direct
  child of `#chat-drop-zone`, exactly as the inline markup did.
  `chat/composer_structure_test.exs` asserts that parent-child relation
  directly rather than trusting the attributes.

  ## THE COMPOSER IS STRUCTURALLY ABSENT ON ARCHIVED SPACES

  The `:if={@active_space && is_nil(@active_space.archived_at)}` gates on
  the two forms travelled WITH the markup. Hiding is affordance only — the
  context layer rejects the writes regardless — but the absence is
  deliberate and asserted, so the gate stays on the forms rather than
  being lifted to the call site.

  ## WHY `masked_space_name/2` IS WRAPPED, NOT QUALIFIED

  Same reason as `Partials.Conversation`: the composer placeholder sits on
  a line already close to the formatter's width, and a longer qualified
  call reflows the interpolation, which puts whitespace inside the
  attribute value. Same call text, same wrapping, no reflow.
  """

  use Phoenix.Component
  use PlatformWeb, :verified_routes

  import PlatformWeb.ChatLive.Partials.Attach, only: [attach_popover: 1, staged_tray: 1]
  import PlatformWeb.ChatLive.Partials.MentionList, only: [mention_list: 1, room_agent_picker: 1]
  import PlatformWeb.ChatLive.RenderHelpers, only: [composer_empty?: 1]
  import PlatformWeb.AvatarComponents, only: [agent_avatar: 1, human_avatar: 1]
  import PlatformWeb.Components.ChatMessage, only: [chat_message: 1]
  import PlatformWeb.Components.EmptyState, only: [empty_state: 1]
  import PlatformWeb.Components.ReplyQuote, only: [reply_quote: 1]

  alias PlatformWeb.Components.ThreadActivityRow

  alias Phoenix.LiveView.JS
  alias Platform.Chat
  alias PlatformWeb.ChatLive
  alias PlatformWeb.ChatLive.AttachHooks
  alias PlatformWeb.ChatLive.Partials.MentionList
  alias PlatformWeb.ChatLive.PresenceHooks

  attr(:active_space, :any, required: true)
  attr(:can_unarchive?, :boolean, required: true)
  attr(:can_cancel_deletion?, :boolean, required: true)

  @doc """
  The archived read-only banner. The `:if` on `@active_space.archived_at`
  travelled into the component with the markup, so the call site states no
  render condition of its own.
  """
  def archived_banner(assigns) do
    ~H"""
    <%!-- Archived read-only banner (task 019e95ea stage 2). Sits as a
         flex-shrink-0 sibling above the message scroller. The Unarchive
         button is gated on @can_unarchive? (computed server-side when
         :active_space is assigned) — affordance only, the context layer
         re-authorizes.

         Stage 4: when a deletion is scheduled the banner shows the purge
         date instead, with a Cancel button for root-org admins only
         (@can_cancel_deletion?). Unarchive is hidden while deletion is
         pending — cancel first, then unarchive. Deletion-flagged channels
         are excluded from the sidebar's Archived section, so this banner
         is reached via direct URL; that's expected. --%>
    <div
      :if={@active_space && @active_space.archived_at}
      id="archived-banner"
      role="status"
      class="flex-shrink-0 flex items-center gap-3 border-b border-edge bg-base-200/60 px-5 py-2.5"
    >
      <%= if @active_space.deletion_scheduled_at do %>
        <span class="hero-trash size-4 flex-shrink-0 text-error"></span>
        <p class="flex-1 text-sm text-base-content">
          This channel is scheduled for permanent deletion on {Calendar.strftime(
            DateTime.add(
              @active_space.deletion_scheduled_at,
              Chat.space_retention_days(),
              :day
            ),
            "%B %-d, %Y"
          )} — it's read-only until then.
        </p>
        <button
          :if={@can_cancel_deletion?}
          type="button"
          phx-click="cancel_space_deletion"
          class="btn btn-outline btn-xs"
        >
          Cancel deletion
        </button>
      <% else %>
        <span class="hero-archive-box size-4 flex-shrink-0 text-subtle"></span>
        <p class="flex-1 text-sm text-base-content">
          This channel was archived on {Calendar.strftime(
            @active_space.archived_at,
            "%B %-d, %Y"
          )} — it's a read-only snapshot.
        </p>
        <button
          :if={@can_unarchive?}
          type="button"
          phx-click="unarchive_space"
          class="btn btn-outline btn-xs"
        >
          Unarchive
        </button>
      <% end %>
    </div>
    """
  end

  attr(:streams, :any, required: true)
  attr(:has_more_older, :boolean, required: true)
  attr(:loading_older, :boolean, required: true)
  attr(:newest_evicted?, :boolean, required: true)
  attr(:loading_newer, :boolean, required: true)
  attr(:anchor_message_id, :any, required: true)
  attr(:active_space, :any, required: true)
  attr(:current_participant, :any, required: true)
  attr(:mask_names?, :boolean, required: true)
  attr(:revealed_section_ids, :any, required: true)
  attr(:sidebar_sections, :list, required: true)
  attr(:agent_participant_ids, :any, required: true)
  attr(:agent_slots_map, :map, default: %{})
  attr(:participants_map, :map, required: true)
  attr(:quick_emojis, :list, required: true)
  attr(:pinned_message_ids, :any, required: true)
  attr(:highlighted_message_id, :any, required: true)
  attr(:canvases_by_id, :map, required: true)
  attr(:attachments_map, :map, required: true)
  attr(:thread_previews, :any, required: true)
  attr(:expanded_threads, :any, required: true)
  attr(:inline_thread_messages, :any, required: true)
  attr(:mention_suggestions, :list, required: true)
  attr(:mention_source, :any, required: true)
  # The typed @query, for the thread reply list's empty row (see composer/1).
  attr(:mention_query, :string, default: nil)
  attr(:editing_message_id, :any, required: true)
  # Task 01a10322 stage 4: who is reading, for the reply-failure row.
  attr(:viewer_user_id, :string, default: nil)

  attr(:refused_summons, :map,
    default: %{},
    doc:
      "msg_id => [agent name] for this viewer's own messages whose agent mention was refused (task 01a0fd62). Author-only; see MessagesHooks."
  )

  attr(:mounted_inline_canvas_ids, :any,
    required: true,
    doc:
      "MapSet of message ids whose inline canvas is mounted, or `:all` (task 01a13884 stage 4). See `PlatformWeb.Components.ChatInlineCanvas`."
  )

  attr(:load_older_failed?, :boolean,
    default: false,
    doc: "True when the last `load_older_messages` raised; the top sentinel offers a retry."
  )

  attr(:thread_activity_overflow, :integer,
    default: 0,
    doc:
      "Active threads beyond the row cap (task 01a174f5 stage 2); see `PlatformWeb.ChatLive.ThreadActivityHooks`."
  )

  attr(:rendered_message_ids, :any,
    required: true,
    doc:
      "MapSet of the message ids currently in the `:messages` stream. Streams are write-only in the template, so this is the only way to ask whether the pane is empty."
  )

  attr(:embedded, :boolean,
    default: false,
    doc: """
    True when this chat is a nested `PlatformWeb.ChatLive.Embedded` inside
    the meetings call rail's Chat pane, rather than the URL-routed `/chat`
    surface. Its only effect here is WHICH zero-message empty state renders
    — see the two `:if`s below. Defaults false so a caller that omits it
    gets the standalone copy, which is the correct answer everywhere except
    inside a call.
    """
  )

  @doc """
  The scrolling message viewport: both infinite-scroll sentinels and
  `#message-list`.

  The root of this template IS `#chat-message-scroller`. Do not wrap it —
  see the module doc.
  """
  attr(:room_agent_picker, :map, default: nil)
  attr(:can_add_room_agents?, :boolean, default: false)

  attr(:embedded_context, :string, default: "meeting")

  def message_scroller(assigns) do
    ~H"""
    <%!-- min-h-0 is the load-bearing class here: without it, flex items
         default to `min-height: auto` which means the message list
         refuses to shrink below its intrinsic content height. With 80+
         messages that intrinsic height blows past the viewport and
         pushes the composer + bottom-tab nav off-screen on iOS Safari /
         PWA standalone. overscroll-contain stops rubber-band gestures
         from reaching the document scroller (defence-in-depth: app.css
         already has `overscroll-behavior: none` on body, but iOS WebKit
         respects the per-scroller setting more reliably than the
         ancestor chain). --%>
    <%!-- Outer scroll wrapper for infinite scroll (task 019e18fc Stage
         3). The sentinels live inside this wrapper as siblings of
         #message-list — that way they're inside the scroll viewport
         and the InfiniteScroll IntersectionObserver fires when the
         user scrolls them into view. #message-list itself becomes a
         non-scrolling flex column inside the wrapper. Overflow +
         overscroll moved from #message-list to here. --%>
    <div
      id="chat-message-scroller"
      data-scroll-container
      class="flex-1 min-h-0 overflow-y-auto overflow-x-hidden overscroll-contain bg-base-100 [overflow-anchor:none]"
    >
      <%!-- Top sentinel: fires `load_older_messages` when visible AND
           :has_more_older is true. --%>
      <%!-- Copy per the design canvas (task 01a13884 stage 4): neutral text,
           no spinner; on a failed load, an inline text button that re-fires
           the load through the hook, so the reading position is held the
           same way as an ordinary scroll-triggered load. --%>
      <div
        :if={@has_more_older}
        id="chat-scroll-sentinel-top"
        phx-hook="InfiniteScroll"
        data-direction="older"
        data-loading={if @loading_older, do: "true"}
        data-failed={if @load_older_failed?, do: "true"}
        class="flex justify-center py-2 text-xs text-neutral"
      >
        <span :if={!@load_older_failed?} data-role="load-older-status">
          Loading earlier messages
        </span>
        <button
          :if={@load_older_failed?}
          type="button"
          data-role="load-older-retry"
          class="rounded px-1 underline underline-offset-2 hover:text-base-content focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-focus-ring"
        >
          Couldn't load earlier messages. Retry
        </button>
      </div>

      <div
        id="message-list"
        class="px-5 py-4 flex flex-col space-y-1"
        phx-update="stream"
        phx-hook="ScrollToBottom"
        data-anchor-message-id={@anchor_message_id}
        data-space-id={@active_space && @active_space.id}
        data-newest-evicted={@newest_evicted? && "true"}
      >
        <.chat_message
          :for={{dom_id, msg} <- @streams.messages}
          :if={is_nil(msg.deleted_at)}
          dom_id={dom_id}
          msg={msg}
          current_participant={@current_participant}
          agent_participant_ids={@agent_participant_ids}
          agent_slots_map={@agent_slots_map}
          participants_map={@participants_map}
          quick_emojis={@quick_emojis}
          pinned_message_ids={@pinned_message_ids}
          highlighted_message_id={@highlighted_message_id}
          canvases_by_id={@canvases_by_id}
          attachments_map={@attachments_map}
          thread_previews={@thread_previews}
          expanded_threads={@expanded_threads}
          inline_thread_messages={@inline_thread_messages}
          mention_suggestions={@mention_suggestions}
          mention_source={@mention_source}
          mention_query={@mention_query}
          editing_message_id={@editing_message_id}
          read_only={@active_space != nil && @active_space.archived_at != nil}
          refused_summons={@refused_summons}
          space_kind={@active_space && @active_space.kind}
          viewer_user_id={@viewer_user_id}
          mounted_inline_canvas_ids={@mounted_inline_canvas_ids}
        />
      </div>

      <%!-- Thread activity (task 01a174f5 stage 2, canvas 01a175ca): "↳ N new
           replies to …" rows for threads with unseen replies, at the bottom
           of the log. Their OWN stream, never items in `:messages` (see
           `ThreadActivityHooks`). The summary sits ABOVE the rows.

           Embedded chat has none. While the newest messages are evicted the
           region is `hidden`, not removed: a stream container dropped by
           `:if` comes back EMPTY, because a stream's items are not kept on
           the server, so the rows would vanish until the next change. --%>
      <div
        :if={not @embedded}
        id="thread-activity-region"
        data-role="thread-activity-region"
        class={[@newest_evicted? && "hidden"]}
      >
        <ThreadActivityRow.summary overflow={@thread_activity_overflow} />
        <div id="thread-activity" phx-update="stream">
          <ThreadActivityRow.row
            :for={{dom_id, row} <- @streams.thread_activity_rows}
            dom_id={dom_id}
            row={row}
          />
        </div>
      </div>

      <%!-- Pending large-file uploads (task 01a120be): rows at the end of the
           timeline, drawn by JS. Not while the newest messages are evicted
           (the end of the list is not on screen then); the hook redraws
           them from the browser's registry when this mounts again. --%>
      <.large_upload_timeline
        :if={
          @active_space != nil and is_nil(@active_space.archived_at) and
            @current_participant != nil and not @newest_evicted?
        }
        active_space={@active_space}
        current_participant={@current_participant}
        participants_map={@participants_map}
      />

      <%!-- Zero-message empty state, per docs/design-system/03-voice.md
           §5.2. Without this a brand-new channel renders a literally blank
           pane — `#message-list` has zero children and the scroller's
           innerText is empty (E2E case 4, task 01a0312e).

           Gated on THREE things, all load-bearing:

             * `@active_space != nil` — distinguishes "loaded and empty"
               from "no space entered yet". `enter_space/3` runs
               synchronously in `handle_params/3`, so an active_space
               always implies the message window has been loaded; there is
               no async in-flight window where this would flash.
             * `MapSet.size(@rendered_message_ids) == 0` — the stream is
               write-only in the template, so this MapSet is the only
               readable count. It is maintained on every path that adds or
               removes a row (append, prepend, prune, delete), so a channel
               whose only messages are soft-deleted correctly reads as
               empty here too.
             * `archived_at == nil` — an archived channel already has
               `archived_banner/1` above the scroller explaining the
               read-only state, and its composer is suppressed. Stacking a
               "say something to get started" invitation on top of a
               channel nobody can post to is the defect this clause exists
               to prevent. --%>
      <%!-- These controls sit after the padded message list. Give their
           own last row clearance above the phone's floating chat dock. --%>
      <div
        :if={
          not @embedded and @active_space != nil and @active_space.archived_at == nil and
            MapSet.size(@rendered_message_ids) == 0
        }
        id="empty-room-agents"
        class="pb-[var(--phone-chrome-bottom)] lg:pb-0"
      >
        <.empty_state variant={:conversational}>
          <:system_message>
            — no messages yet in #{masked_space_name(assigns, @active_space.name)} —
          </:system_message>
          <:body>
            <%= if @can_add_room_agents? do %>
              Add an agent to this space, then @ them to start.
            <% else %>
              This space is quiet. Send a message to start.
            <% end %>
          </:body>
          <:chips
            :if={@can_add_room_agents?}
            label="+ Add an agent"
            event={JS.push("open_room_agent_picker")}
          />
        </.empty_state>
        <.room_agent_picker picker={@room_agent_picker} />
      </div>

      <%!-- THE SAME STATE, WORDED FOR A CALL (task 01a084bf stage 4).

           WHY THIS LIVES HERE AND NOT IN THE RAIL. The rail's Chat pane has
           to distinguish itself from its Transcript pane — both are "words
           from this call" and "Chat" / "Transcript" are too short to carry
           the difference — so the distinction goes in the empty states.
           The condition is "the bound chat space has no messages", and this
           function is the only place that fact is known: it is
           `:rendered_message_ids`, this LiveView's own MapSet, maintained on
           every path that adds or removes a row. `CallShell.call_rail/1`
           cannot see it, and `MeetingLive` counting the space itself would
           be a second source of truth for one fact, drifting on every
           delete and prune. The rail's own former
           `data-role="call-rail-chat-empty"` was gated on `@chat == []` —
           "the caller supplied no slot", a DIFFERENT state, and one
           `served_tabs/1` has since made unreachable through a rendered
           Chat tab.

           The role name is the rail's because the rail's gate and its e2e
           case read it; `@embedded` is what scopes it, and today the
           meetings Chat pane is the only embed there is.

           REPLACES the conversational card above rather than stacking on
           it: two empty states in one 312px column is worse than either,
           and "Connect your agent and @ them to plan and work in this
           space" is not what someone mid-call needs. The type matches
           `transcript_pane.ex`'s `data-role="transcript-empty"` line
           exactly, because the two panes are read side by side and the
           difference between them should be the WORDS.

           THE COPY MUST NOT IMPLY CAPTURE OR LOADING. No spinner, no
           "listening", no "waiting" — the same refusal the transcript
           pane's own empty state is held to. It names typing, says where
           speech goes instead, and stops. --%>
      <p
        :if={
          @embedded and @active_space != nil and @active_space.archived_at == nil and
            MapSet.size(@rendered_message_ids) == 0
        }
        class="px-3 py-5 text-[12.5px] leading-normal text-subtle"
        data-role="call-rail-chat-empty"
      >
        <%= if @embedded_context == "studio" do %>
          Start the conversation. Share an idea, invite your team, or @mention an agent to build together.
        <% else %>
          Nothing typed yet. Messages appear here as people type them; the Transcript tab is for
          what people say out loud.
        <% end %>
      </p>

      <%!-- Bottom sentinel: fires `load_newer_messages` when visible AND
           :newest_evicted? is true. Only renders after the live tail
           has been evicted by a prepend (Stage 2's prune logic). --%>
      <div
        :if={@newest_evicted?}
        id="chat-scroll-sentinel-bottom"
        phx-hook="InfiniteScroll"
        data-direction="newer"
        data-loading={if @loading_newer, do: "true"}
        class="flex justify-center py-2 text-xs text-subtle"
      >
        <span :if={@loading_newer} class="hero-arrow-path size-3 animate-spin"></span>
        <span :if={!@loading_newer}>Loading newer messages…</span>
      </div>
    </div>
    """
  end

  attr(:streaming_replies, :map, required: true)
  # participant id -> palette slot id; the bubble wears the same
  # `data-agent-slot` the settled row will (task 01a1557a rung 3 stage 2).
  attr(:agent_slots_map, :map, default: %{})
  attr(:participants_map, :map, required: true)

  @doc """
  The in-flight agent reply bubbles — one per streaming chunk.

  Skinned from the same slot tokens as the settled agent row: the row's
  rail and tint (`msg-agent`), ring and name. The caret is a status (in
  progress), so it is base-content, never the hue; the body is full
  base-content, as a settled message body is.

  The bubbles sit in `#chat-streaming-replies`, an always-rendered container
  with no box of its own (`contents`, so each bubble is still laid out as a
  child of the dock). A bubble arriving is then inserted INSIDE that
  container, never as a new sibling ahead of the composer area: LiveView's
  DOM patch would walk past the composer area and re-append it after the new
  node, and the focused field would blur (rung 10 stage 5; the typing
  indicator's shape, see `typing_indicator/1`).
  """
  def streaming_replies(assigns) do
    ~H"""
    <%!-- Streaming reply bubbles --%>
    <div id="chat-streaming-replies" class="contents">
      <div
        :for={{chunk_id, entry} <- @streaming_replies}
        :if={entry.text != nil and entry.text != ""}
        id={"streaming-#{chunk_id}"}
        class="flex-shrink-0 px-5 pb-2 msg-agent"
        data-agent-slot={
          Platform.Agents.ColorPalette.slot_for(Map.get(@agent_slots_map, entry.participant_id))
        }
      >
        <div class="flex items-start gap-2">
          <%!-- The face shown WHILE the agent is typing. It has to be the same
             avatar the settled message row draws, or the image would pop in
             only once the stream finishes and read as a rendering bug. --%>
          <.agent_avatar
            name={PresenceHooks.sender_name(@participants_map, entry.participant_id)}
            avatar_url={PresenceHooks.sender_avatar_url(@participants_map, entry.participant_id)}
            size="sm"
            class="msg-agent-avatar"
          />
          <div class="min-w-0 flex-1">
            <div class="mb-0.5 msg-agent-name">
              {PresenceHooks.sender_name(@participants_map, entry.participant_id)}
            </div>
            <div data-role="streaming-body" class="text-sm text-base-content">
              {entry.text}<span
                data-role="streaming-caret"
                class="inline-block w-1.5 h-4 animate-pulse ml-0.5 align-middle rounded-sm bg-base-content"
              ></span>
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end

  attr(:agent_typing_pids, :any, required: true)
  attr(:streaming_replies, :map, required: true)
  attr(:participants_map, :map, required: true)
  # Agents a message here is waiting on (`PresenceHooks`' `:agent_busy`):
  # "<Agent> is busy · <activity> · since <time>" while its runtime is
  # connected and it is working on something else, "Waiting for <Agent>"
  # while its runtime is offline and the message is held for it.
  attr(:agent_busy, :map, default: %{})

  @doc """
  The agent-typing dots. Suppressed while a stream is in flight — the
  bubble above already shows the agent is working.

  The wrapper (`#chat-typing-indicator`) is ALWAYS rendered; only its
  contents come and go, and while nobody is typing it is `hidden` (so it
  takes no height and paints no glass band). It sits in `#chat-dock`
  directly before the composer area, and a wrapper that came and went
  would be a new sibling there: LiveView's DOM patch then re-adds the
  composer area, and the focused field blurs. Measured on the dev rig
  before this (redesign rung 10, stage 5): an Enter send in a space with
  an agent lost focus about 60ms later, when "Atlas is thinking…"
  appeared. The DOM id is its morph key, so a re-render of the template
  never mints it anew (see `Partials.MentionList`'s "Ids").
  """
  def typing_indicator(assigns) do
    assigns =
      assign(
        assigns,
        :typing?,
        not MapSet.equal?(assigns.agent_typing_pids, MapSet.new()) and
          assigns.streaming_replies == %{}
      )

    busy =
      assigns.agent_busy
      |> Enum.reject(fn {pid, _} -> MapSet.member?(assigns.agent_typing_pids, pid) end)
      |> Enum.sort_by(fn {pid, _} -> pid end)

    assigns =
      assigns
      |> assign(:busy_entries, busy)
      |> assign(:shown?, assigns.typing? or busy != [])

    ~H"""
    <%!-- Typing indicator --%>
    <div
      id="chat-typing-indicator"
      data-role="typing-indicator"
      data-typing={to_string(@typing?)}
      hidden={!@shown?}
      class={[
        "flex-shrink-0 px-5 pb-1 items-center gap-x-2 gap-y-0.5 flex-wrap text-xs text-subtle",
        if(@shown?, do: "flex", else: "hidden")
      ]}
    >
      <span
        :for={{pid, busy} <- @busy_entries}
        id={"agent-busy-#{pid}"}
        data-role="agent-busy"
        data-state={busy[:state]}
        class="basis-full"
      >
        {busy_line(busy, busy_name(@participants_map, pid, busy))}
        <span :if={busy[:state] == "busy" && match?(%DateTime{}, busy[:since])}>
          · since
          <PlatformWeb.Components.ChatMessage.local_time
            id={"agent-busy-since-#{pid}"}
            timestamp={busy[:since]}
          />
        </span>
      </span>
      <span :if={@typing?} class="flex gap-0.5 items-center">
        <span
          class="inline-block size-1.5 rounded-full bg-base-content/40 animate-bounce"
          style="animation-delay: 0ms"
        >
        </span>
        <span
          class="inline-block size-1.5 rounded-full bg-base-content/40 animate-bounce"
          style="animation-delay: 150ms"
        >
        </span>
        <span
          class="inline-block size-1.5 rounded-full bg-base-content/40 animate-bounce"
          style="animation-delay: 300ms"
        >
        </span>
      </span>
      <span :if={@typing?}>
        {PresenceHooks.thinking_label(@agent_typing_pids, @participants_map)} is thinking…
      </span>
    </div>
    """
  end

  @doc """
  The text of one busy line, before its "since" time: "<Agent> is busy",
  with " · <activity>" when the agent's activity is known; or, for a message
  held for an offline runtime, "Waiting for <Agent> · your message will be
  delivered when it reconnects".
  """
  @spec busy_line(map(), String.t()) :: String.t()
  def busy_line(%{state: "queued"}, name),
    do: "Waiting for #{name} · your message will be delivered when it reconnects"

  def busy_line(%{activity: activity}, name) when is_binary(activity) and activity != "",
    do: "#{name} is busy · #{activity}"

  def busy_line(_busy, name), do: "#{name} is busy"

  defp busy_name(participants_map, pid, busy) do
    if Map.has_key?(participants_map, pid),
      do: PresenceHooks.sender_name(participants_map, pid),
      else: busy[:agent_name] || "This agent"
  end

  attr(:active_space, :any, required: true)
  attr(:compose_form, :any, required: true)
  attr(:current_participant, :any, required: true)
  attr(:uploads, :any, required: true)
  attr(:mention_suggestions, :list, required: true)
  attr(:mention_source, :any, required: true)
  # The typed @query, for the list's empty row ("No one matches ..."). nil
  # (the default) means the caller does not pass it; the list then opens only
  # with suggestions and simply stays closed when nothing matches.
  attr(:mention_query, :string, default: nil)
  attr(:mask_names?, :boolean, required: true)
  attr(:revealed_section_ids, :any, required: true)
  attr(:sidebar_sections, :list, required: true)
  # Large file uploads (task 01a120be): the server's limits, for the
  # LargeUpload hook's routing. Default keeps every other caller rendering as
  # before. The pending cards are in the timeline (`message_scroller/1`).
  attr(:limits, :map, default: nil)
  # Staged large files (task 01a120be), shown as file chips in the tray.
  attr(:large_staged, :list, default: [])
  # The ＋ menu (rung 11): open state, the space's canvases for its Recent
  # canvases rows, and the one canvas staged in the tray.
  attr(:attach_menu_open, :boolean, default: false)
  attr(:canvases, :list, default: [])
  attr(:attach_canvas, :any, default: nil)
  attr(:attach_failed, :list, default: [])
  # A main-log reply to an agent message (task 01a174f5 stage 2): nil, or
  # `ReplyHooks`' `%{message_id, author, preview, agent_slot, space_id}`.
  attr(:reply_target, :map, default: nil)
  # The next-message suggestion (task 01a2b499): nil, or
  # `ComposerSuggestionHooks`' `%{text, key, space_id}`.
  attr(:suggestion, :map, default: nil)

  @doc """
  The compose input area: the compose form with its in-flow @mention list, the
  staged tray, the attachments file input and the no-participant error line.

  The three masking attrs are declared because the field's placeholder
  interpolates `masked_space_name/2`, which reads them through TOLERANT
  `assigns[...]` access — a missing declaration renders the REAL channel
  name into the placeholder with screen-share masking switched on, and
  every markup assertion still passes.
  """
  def composer(assigns) do
    tray = %{
      uploads: assigns.uploads,
      large_upload_staged: assigns.large_staged,
      attach_failed: assigns.attach_failed,
      attach_canvas: assigns.attach_canvas
    }

    assigns =
      assigns
      |> assign(:staged?, AttachHooks.staged?(tray))
      |> assign(:send_state, AttachHooks.send_state(tray))

    ~H"""
    <div class="flex-shrink-0 compose-input-area safe-area-bottom">
      <.large_upload_root
        :if={@active_space && is_nil(@active_space.archived_at) && @limits}
        limits={@limits}
      />
      <%!-- Composer is structurally absent on archived spaces (task
           019e95ea stage 2) — hiding is affordance; the context layer
           rejects the writes regardless. --%>
      <.form
        :if={@active_space && is_nil(@active_space.archived_at)}
        for={@compose_form}
        id="compose-form"
        phx-hook="ButtonLoading"
        phx-submit="send_message"
        phx-change="compose_changed"
        class="flex flex-col gap-2"
      >
        <%!-- The @mention list (redesign rung 10, stage 3): in flow, directly
             above the pill, on the composer's glass. Open only for this
             form's own query; the inline thread reply has its own. Its
             wrapper is always rendered (see MentionList's moduledoc), so
             opening it never moves the field. --%>
        <.mention_list
          open={
            @mention_source == "compose-form" and
              MentionList.open?(@mention_suggestions, @mention_query)
          }
          id="compose-mention-list"
          suggestions={@mention_suggestions}
          query={@mention_query}
          field_id={@compose_form[:text].id}
        />

        <%!-- The desktop ＋ popover, anchored above ＋ (the sheet is the
             phone's; both read `@attach_menu_open`). --%>
        <%!-- In an always-rendered, box-less slot: the popover coming and
             going is then never a new sibling ahead of the pill (rung 10
             stage 5; see `typing_indicator/1`). --%>
        <div id="compose-attach-popover-slot" class="contents">
          <.attach_popover :if={@attach_menu_open} canvases={@canvases} />
        </div>

        <%!-- The 'Replying to' chip (task 01a174f5 stage 2), in an
             always-rendered, box-less slot for the same reason as the
             popover's above: its coming and going is never a new sibling
             ahead of the pill. Shown only for a target set in THIS space. --%>
        <div id="compose-reply-slot" class="contents">
          <.reply_chip
            :if={@reply_target && @reply_target.space_id == @active_space.id}
            target={@reply_target}
          />
        </div>

        <%!-- The next-message suggestion (task 01a2b499). Always rendered
             and box-less, like the slots above, so a suggestion arriving
             never adds a sibling ahead of the pill. `phx-update="ignore"`:
             the ComposeSuggestion hook owns the children (the touch chip)
             and LiveView still merges the data attributes it reads. On a
             fine pointer the hook paints `data-text` as ghost text in the
             empty field; on touch it shows a chip here. --%>
        <div
          id="compose-suggestion"
          class="contents"
          phx-hook="ComposeSuggestion"
          phx-update="ignore"
          data-role="compose-suggestion"
          data-field={@compose_form[:text].id}
          data-text={suggestion_for(@suggestion, @active_space)[:text]}
          data-key={suggestion_for(@suggestion, @active_space)[:key]}
        >
        </div>

        <%!-- Pill-shaped compose bar --%>
        <div class="compose-pill-bar" data-role="compose-mention-anchor">
          <%!-- The staged tray (rung 11): first in the glass field, above
               the caption line, absent when nothing is staged. --%>
          <%!-- The tray comes and goes (a pasted image stages while the
               field has focus) inside an always-rendered, box-less slot,
               so it is never a new sibling ahead of the field: the DOM
               patch would re-append the field after it and blur it (rung
               10 stage 5). `contents` keeps the tray's own flex item
               rules (`order-first basis-full`) working in the pill. --%>
          <div id="compose-staged-slot" class="contents">
            <.staged_tray
              uploads={@uploads}
              large_staged={@large_staged}
              limits={@limits}
              canvas={@attach_canvas}
              failed={@attach_failed}
            />
          </div>

          <%!-- ＋ opens the attach sheet on a phone and the popover on
               desktop; ＋ again adds more. --%>
          <button
            type="button"
            id="compose-attach-button"
            phx-click={if @attach_menu_open, do: "attach_menu_close", else: "attach_menu_open"}
            class="compose-pill-attach cursor-pointer text-subtle active:bg-base-300 lg:hover:bg-base-300/50 transition-colors"
            aria-label="Attach"
            aria-haspopup="dialog"
            aria-expanded={to_string(@attach_menu_open)}
            title="Attach files"
          >
            <span class="hero-plus size-5"></span>
          </button>

          <%!-- The rich field (redesign rung 10): a contenteditable whose
               @mentions are chips. LiveView never patches what is typed
               (`phx-update="ignore"`); ComposeInput serializes it to ADR
               0037 `@[Name]` text in the hidden `compose[text]` input on
               every edit, which is what `phx-change` and `phx-submit` read.
               That input is a `<textarea>` with the `hidden` attribute:
               an `<input type="text">` strips line breaks from its value, so
               every Return and Shift+Enter was lost at send (task 01a1b671).
               Not `type="hidden"`: LiveViewTest's `form/3` refuses a typed
               value for a hidden input (one fixed value only), and the
               textarea is equally invisible, unfocusable and absent from
               the accessibility tree. The explicit
               `tabindex="0"` is what lets `JS.focus/1` (Reply on an agent
               message, task 01a174f5 stage 2) take it: Chrome reports a
               contenteditable's `tabIndex` as -1, and LiveView's
               focusability check reads that property. --%>
          <textarea
            name="compose[text]"
            id="compose_text_value"
            hidden
            autocomplete="off"
          >{Phoenix.HTML.Form.normalize_value("textarea", @compose_form[:text].value)}</textarea>
          <div
            id={@compose_form[:text].id}
            class="compose-field"
            contenteditable="true"
            tabindex="0"
            phx-hook="ComposeInput"
            phx-update="ignore"
            role="combobox"
            aria-autocomplete="list"
            aria-expanded="false"
            aria-controls="compose-mention-list"
            aria-multiline="true"
            aria-label="Message"
            enterkeyhint="enter"
            data-draft-key={if @active_space, do: "chat-draft:" <> @active_space.id, else: nil}
            data-placeholder={
              if @staged?,
                do: "Add a message (optional) — Enter to send",
                else:
                  "Message ##{masked_space_name(assigns, (@active_space && @active_space.name) || "")}"
            }
            data-placeholder-touch={@staged? && "Add a message (optional)"}
            data-value-input="compose_text_value"
          ></div>

          <%!-- Inserts "@" at the caret, which opens the mention list. The
               hook prevents the press from taking focus off the field. --%>
          <button
            type="button"
            data-role="compose-mention-button"
            class="compose-mention-button"
            aria-label="Mention someone"
            title="Mention someone"
          >
            @
          </button>

          <%!-- Direction m3 rules 4-5: Send waits for every upload and
               refuses while a failed or too-large file is staged; files
               with an empty caption send. --%>
          <button
            type="submit"
            class="compose-pill-send"
            disabled={
              is_nil(@current_participant) or @send_state != :ready or
                (composer_empty?(@compose_form) and not @staged?)
            }
            data-send-blocked={to_string(is_nil(@current_participant) or @send_state != :ready)}
            data-staged={to_string(@staged?)}
            aria-label={if @send_state == :uploading, do: "Uploading", else: "Send message"}
            title="Send"
          >
            <span class="hero-paper-airplane size-4 -rotate-45"></span>
            <%!-- The send ring (send feel "4g", lib/send_feel.js): a
                 decoration that goes out on a send. Its own element because
                 the phone Send already spends ::before (its disc) and
                 ::after (its 44px tap square). --%>
            <span class="send-ring" aria-hidden="true"></span>
          </button>
        </div>

        <.live_file_input upload={@uploads.attachments} class="sr-only" />
      </.form>

      <p :if={is_nil(@current_participant) && @active_space} class="mt-1 text-xs text-error">
        Unable to join space — messages are read-only.
      </p>
    </div>
    """
  end

  attr(:target, :map, required: true)

  @doc """
  'Replying to <author>' above the composer field while a main-log reply to
  an agent message is being written (task 01a174f5 stage 2). Built from
  rung 9's `message-context-reply-to` block (`Partials.MessageContext`):
  rounded-box on `base-200`, a 13px author line and the excerpt; since
  stage 3 it is the shared `PlatformWeb.Components.ReplyQuote` block. The
  2px leading bar is the quoted agent's accent (`--ag`, set by
  `data-agent-slot`); text never sits on it. The author is `base-content` semibold, the excerpt `text-subtle`
  (two lines). The x cancels (`cancel_reply`), as does Escape.
  """
  def reply_chip(assigns) do
    assigns = assign(assigns, :quote, Map.put(assigns.target, :status, :visible))

    ~H"""
    <.reply_quote
      id="compose-reply-chip"
      quote={@quote}
      role="compose-reply-chip"
      part="compose-reply"
      lead="Replying to"
      data-reply-to={@target.message_id}
      phx-window-keydown="cancel_reply"
      phx-key="Escape"
    >
      <:action>
        <button
          type="button"
          data-role="compose-reply-cancel"
          aria-label="Cancel reply"
          title="Cancel reply"
          phx-click="cancel_reply"
          class="inline-flex size-11 shrink-0 items-center justify-center self-start rounded-full text-base-content lg:size-9 lg:min-h-9 lg:hover:bg-base-300 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-focus-ring"
        >
          <span class="hero-x-mark size-5" aria-hidden="true"></span>
        </button>
      </:action>
    </.reply_quote>
    """
  end

  defp masked_space_name(assigns, name), do: ChatLive.masked_space_name(assigns, name)

  # Only a suggestion computed for the space on screen; `%{}` otherwise, so
  # the attributes render absent.
  defp suggestion_for(%{space_id: id, text: text, key: key}, %{id: id})
       when is_binary(text) and text != "",
       do: %{text: text, key: key}

  defp suggestion_for(_suggestion, _space), do: %{}

  # ── Large file uploads (task 01a120be) ───────────────────────────────

  attr(:limits, :map, required: true)

  @doc """
  The element the `LargeUpload` JS hook runs on: it takes files over the
  composer's inline cap out of the composer's file input and starts the uploads the
  server reserved. `data-inline-max` is that cap, from the server; the
  browser holds no limit of its own. It renders nothing visible: the pending
  cards are drawn in the timeline (`large_upload_timeline/1`).
  """
  def large_upload_root(assigns) do
    ~H"""
    <div id="large-upload-root" phx-hook="LargeUpload" data-inline-max={@limits.inline_max_bytes}>
    </div>
    """
  end

  attr(:active_space, :any, required: true)
  attr(:current_participant, :any, required: true)
  attr(:participants_map, :map, required: true)

  @doc """
  The sender's pending large-file cards, as rows at the END OF THE TIMELINE
  (design canvas 01a120be-f336, "the attachment card is the progress bar").

  The container is `phx-update="ignore"` and the `LargeUploadTimeline` hook
  draws the rows into it from the browser's upload registry, which holds the
  File and the offset. Neither a socket reconnect (a new LiveView process,
  fresh assigns) nor a hook remount loses a card: LiveView never touches the
  rows, and a remount redraws them from the registry.

  Each row is cloned from `#large-upload-row-template`, the sender's own
  message row with the real avatar and name, and the card inside it is the
  posted attachment at its final size (video: the `max-w-md` box with an
  `aspect-video` frame and one `py-2` line; any other file: the paper-clip
  chip), plus a 3px primary bar along its bottom edge and a mono counter
  ("412 of 900 MB · about 2 min"). When the last chunk lands, the server
  posts the message, and the card stays where it is until that message is in
  `#message-list`; then the message takes its place.

  The id carries the space id, so moving to another space mounts a fresh
  container that draws only that space's uploads.
  """
  def large_upload_timeline(assigns) do
    ~H"""
    <div
      id={"large-upload-timeline-#{@active_space.id}"}
      phx-hook="LargeUploadTimeline"
      phx-update="ignore"
      data-space-id={@active_space.id}
      data-role="large-upload-timeline"
      class="px-5"
    >
    </div>
    <template id="large-upload-row-template">
      <div
        data-role="large-upload-row"
        data-participant-id={@current_participant.id}
        data-is-own-message="true"
        class="group relative rounded-2xl bg-base-200/60"
      >
        <div class="message-row-inner flex gap-3 px-2 py-2 rounded-2xl">
          <div class="flex-shrink-0 mt-0.5 message-avatar">
            <.human_avatar
              name={PresenceHooks.sender_name(@participants_map, @current_participant.id)}
              avatar_url={PresenceHooks.sender_avatar_url(@participants_map, @current_participant.id)}
              seed={
                PresenceHooks.sender_avatar_seed(@participants_map, %{
                  participant_id: @current_participant.id
                })
              }
              size="md"
            />
          </div>
          <div class="flex-1 min-w-0" data-slot="body">
            <div class="flex items-baseline gap-2 message-header">
              <span class="text-sm font-bold text-base-content">
                {PresenceHooks.sender_name(@participants_map, @current_participant.id)}
              </span>
              <span data-slot="time" class="text-[10px] text-subtle"></span>
            </div>
          </div>
        </div>
      </div>
    </template>
    """
  end

  @doc """
  Truncate a file name in the middle so the extension survives:
  `launch-walkthrough-final-cut.mov` -> `launch-walk…l-cut.mov`.
  """
  @spec middle_truncate(String.t(), pos_integer()) :: String.t()
  def middle_truncate(name, max \\ 32)

  def middle_truncate(name, max) when is_binary(name) do
    if String.length(name) <= max do
      name
    else
      ext = Path.extname(name)
      ext = if String.length(ext) > 8, do: "", else: ext
      base = String.slice(name, 0, String.length(name) - String.length(ext))
      keep = max - String.length(ext) - 1
      head = div(keep + 1, 2)
      tail = keep - head
      String.slice(base, 0, head) <> "…" <> String.slice(base, -tail, tail) <> ext
    end
  end

  def middle_truncate(_name, _max), do: ""
end
