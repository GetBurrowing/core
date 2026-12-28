defmodule PlatformWeb.ShellLive do
  @moduledoc "Mount hook that injects shell assigns for all authenticated surfaces."

  import Ecto.Query
  import Phoenix.Component
  import Phoenix.LiveView

  require Logger

  alias Platform.Accounts
  alias Platform.Accounts.ThemePreference
  alias Platform.Access.Live, as: AccessLive
  alias Platform.Access.Scope
  alias Platform.Agents.{Agent, AgentServer, WorkspaceBootstrap}
  alias Platform.Chat
  alias Platform.Inbox
  alias Platform.Meetings
  alias Platform.Meetings.State, as: MeetingState
  alias PlatformWeb.MeetingBarPresence
  alias PlatformWeb.MeetingPresenceEvents
  alias Platform.Push
  alias Platform.Repo
  alias Platform.Tasks
  alias PlatformWeb.Components.IconRail
  alias PlatformWeb.MeetingLive.CalendarWindow
  alias PlatformWeb.SpaceTopics

  # The LiveViews that mask names on the page and handle `toggle_mask_names`
  # themselves (TasksLive through `PlatformWeb.Tasks.MaskHooks`). The shell's
  # clause yields to them. A guard test holds this list equal to the set of
  # modules defining a `"toggle_mask_names"` handler.
  @mask_page_views [PlatformWeb.ChatLive, PlatformWeb.TasksLive]

  def on_mount(:default, _params, session, socket) do
    raw_user_id = session["current_user_id"]

    user_record =
      case raw_user_id do
        user_id when is_binary(user_id) -> Accounts.get_user(user_id)
        _ -> nil
      end

    current_user =
      case user_record do
        %{name: name} when is_binary(name) and name != "" -> name
        %{email: email} when is_binary(email) -> email
        _ -> session["user_email"] || session["user_id"] || raw_user_id || "user"
      end

    # MT/RBAC stack 2 (task 019e3c4a): admin nav is now gated on real
    # root-org admin membership, not the legacy `Accounts.root_user?/1`
    # stub which returned `true` for every user. We use the *pure*
    # `root_admin_preloaded?/1` variant so this lookup costs zero extra
    # Repo queries — `Accounts.get_user/1` (called a few lines above)
    # preloaded `:org_memberships` with the nested `:org`.
    # Both assigns are kept so existing components (sidebar, bottom_rail,
    # more_sheet) that read `root_user` continue to render correctly
    # while new code adopts `root_admin?` via the LiveAuth hook.
    root_user = Platform.Tenancy.root_admin_preloaded?(user_record)

    active_module = derive_active_module(socket.view)

    socket =
      socket
      # Task 019fe4b1 stage 3: the shell's chat coverage is no longer scoped to
      # one arbitrary space. It is a LIST of space ids, so a `presence_diff` or
      # a `{:new_message, _}` on any of them can rebuild what the shell shows.
      #
      # Task 01a01a1b stage 2: this assign NAMES THE SET CURRENTLY HELD by
      # the `:presence` owner. The `{:presence_spaces_resolved, ids}` branch
      # below reconciles against the incoming set — holding the ids that
      # appeared, releasing the ids that dropped out — and then assigns
      # exactly that incoming set. It no longer accumulates the union of
      # every set resolved during the session.
      #
      # Task 01a01f4c: the set is now `Chat.list_member_space_ids/1`, which is
      # participation-only. It is named `:shell_chat_space_ids` and NOT
      # `:presence_space_ids`, because it is deliberately WIDER than what
      # `Chat.Presence.list_online_for_viewer/1` may read: that function
      # re-derives its own org-fenced set. Scoping a presence render off this
      # assign, exactly the use the old name invited, is a cross-org identity
      # leak. It is also NOT `:subscribed_space_ids`, which belongs to
      # `ChatLive` on this same socket.
      #
      # Both the hold and the release go through `PlatformWeb.SpaceTopics`,
      # which owns the single `chat:space:<id>` registration on this pid, so a
      # release here unsubscribes only when no other surface still holds the
      # space. Do not subscribe or unsubscribe `chat:space:<id>` directly from
      # this module.
      |> assign(:shell_chat_space_ids, [])

    # PubSub subscribes only on the WS-connected mount. The chat subscribe set
    # is resolved in a `start_async/3` Task, which sends
    # `{:presence_spaces_resolved, ids}` back so the LV process installs the
    # subscriptions itself (a Task subscribing would put the messages in a
    # mailbox that dies with it).
    socket =
      if connected?(socket) do
        lv_pid = self()

        # Task 01a01a1b stage 2: seed the holder map before ANY surface takes
        # out a `chat:space:<id>` subscription. This on_mount hook runs before
        # the view's own `mount/3`, so seeding here covers ChatLive and
        # TasksLive too; `ensure_holders/1` is idempotent and never discards
        # live holders.
        socket = SpaceTopics.ensure_holders(socket)

        # Subscribe once per LV to the tasks board topic so the bottom-nav
        # Tasks badge stays live (task 019e1322 Stage 3). We don't need a
        # per-user topic — the board topic broadcasts every {:task_*}
        # event; we filter by assignee in handle_info before recomputing
        # the count.
        Platform.Tasks.subscribe_board()

        # Only authenticated user sessions subscribe to their inbox topic —
        # anonymous/non-user mounts skip it (the is_binary guard IS the
        # `type: :user` gate). External users are real user records, so they
        # subscribe and get their own scoped count.
        if is_binary(raw_user_id), do: Inbox.subscribe(raw_user_id)
        if is_binary(raw_user_id), do: AccessLive.subscribe(raw_user_id)
        if is_binary(raw_user_id), do: Platform.SupportAccess.subscribe()

        socket
        |> start_async(:shell_chat_space_ids, fn ->
          resolve_chat_space_ids(lv_pid, raw_user_id)
        end)
        |> maybe_subscribe_meeting_state(raw_user_id)
      else
        socket
      end

    # Task 01a00066 stage 3. Self-heal stale inbox rows ONCE per mount, right
    # before the first `Inbox.unread_count/1` below, so the badge that renders
    # is computed from reconciled state. This on_mount runs on every surface
    # including the external `chat.` host's `:external_chat` live_session,
    # which is the whole point: `/inbox` is fenced off from external users by
    # `PlatformWeb.Plugs.ExternalUserScope`, so `InboxLive.load_items/1` — the
    # other reconcile entry point — is unreachable for exactly the users who
    # most need the healing. Mount-only is deliberate: the
    # `:inbox_count_refresh` hook fires on every inbox PubSub event and
    # reconciling there would turn one badge broadcast into a scan-and-write
    # storm that can re-enter itself via `{:inbox_changed, …}`.
    reconcile_inbox(raw_user_id)
    branding = Platform.Branding.get()

    socket =
      socket
      |> assign(:current_user, current_user)
      |> assign(:current_user_record, user_record)
      |> assign(:current_user_id, raw_user_id)
      |> assign(:current_path, "/")
      |> assign(:agent_status, default_agent_status())
      |> assign(:more_sheet_open, false)
      |> assign(:active_module, active_module)
      |> assign(:root_user, root_user)
      # The install's app name, read once per mount from the branding row:
      # the alt text of the Burrow mark (task 01a120c5 stage 2) and the label
      # text (stage 3) in the sidebar header, never a compiled product name.
      |> assign(:brand_name, branding.app_name)
      |> assign(:gaming_experience?, branding.experience == "gaming")
      |> assign(:tasks_count, compute_tasks_count(raw_user_id))
      |> assign(:inbox_unread_count, compute_inbox_count(raw_user_id))
      # Task 01a01b29 stage 1: one chat-unread total for the whole viewer, so
      # the rail can show it from /tasks without a second tab. Seeded here so
      # the number is right on first paint rather than only after the next
      # chat event. Stage 2 renders it; nothing reads this assign yet.
      |> assign(:chat_unread_count, compute_chat_unread(user_record))
      # Coalescing flag for the deferred recompute below. See
      # `queue_chat_unread_refresh/1`.
      |> assign(:chat_unread_refresh_queued, false)
      # The theme picker's one open flag (task 01a1557a stage 4). Its checked
      # row and chips live in the browser, owned by the ThemePicker hook.
      |> assign(:theme_picker_open, false)
      # The published org themes this person can see (task 01a1557a-fe9b
      # stage 3), read once per mount for the picker's "Your themes" rows and
      # Settings' Theme value. The root layout reads its own copy on the dead
      # render, which is what paints them; see Platform.Theming.OrgThemeCss.
      |> assign(:org_themes, Platform.Theming.list_published_for_user(user_record))
      # Screen-share name masking, seeded on EVERY shell page (task 01a1600d
      # stage 1) so the shell's "Names masked" chip can read the same
      # `:mask_names?` the page reads. ChatLive, `Tasks.MaskHooks` and
      # SettingsLive seed the identical value again in their own mounts and
      # keep it current through their own handlers; every other page masks
      # nothing and only changes it through the `toggle_mask_names` clause in
      # `:drawer_events` below. No render-time clock: the chip agrees with
      # the page because both read this one mount-seeded assign.
      |> assign(:mask_names?, Accounts.mask_names?(user_record))
      |> assign(:mask_chip_open, false)
      # The viewer's IANA zone for the chip's end time (the `timezone` connect
      # param app.js sends), resolved the way SettingsLive does. nil on the
      # dead render and for an unknown zone; `PlatformWeb.MaskNamesLabel`
      # then prints UTC and says so.
      |> assign(:mask_zone, mask_zone(socket))
      # Vendor support banner (task 01a1b362 stage 2): every live session,
      # read on mount and re-read on `{:support_access_changed, _}`.
      |> assign_support_banner(user_record)
      |> assign(:meeting_active, false)
      |> assign(:meeting_space_id, nil)
      |> assign(:meeting_space_name, nil)
      |> assign(:meeting_space_slug, nil)
      |> assign(:meeting_slug, nil)
      |> assign(:meeting_call_kind, nil)
      |> assign(:meeting_started_at, nil)
      |> assign(:in_call_room, false)
      |> assign(:meeting_presence_sub, nil)
      # Task 01a2ba9f stage 3: "Call ended · <name>" for a moment after the
      # call ends (`show_meeting_ended/2`), else nil.
      |> assign(:meeting_ended, nil)
      |> MeetingBarPresence.reset()
      # Task 01a1e82a stage 2: the live meeting behind the bar (toasts, the
      # host-ended broadcast, "End for everyone"). See MeetingPresenceEvents.
      |> assign(:meeting_project_sub, nil)
      |> MeetingPresenceEvents.reset()
      # Stage 4 (task 019ee06b): the no-ChatLive bar-toggle fallback caches
      # the post-toggle mic/camera state here so it can flip them on each
      # click without round-tripping. Defaults mirror MeetingBarLive's
      # `mount/1` assigns. Also updated when `:meeting_media_state` is
      # received (from ANY source — MeetingHooks on another tab, or this
      # shell's own broadcast) so the cache stays the authority.
      |> assign(:shell_bar_mic_on, true)
      |> assign(:shell_bar_camera_on, false)
      # Task 01a13c62 stage 3: the native call's capabilities while the
      # Burrow iOS app owns the media, else nil. See `shell_meeting_toggle/2`.
      |> assign(:shell_bar_native, nil)
      # Task 019ffb7b stage 3: the browser's notification-permission state,
      # reported by the `PushSubscribe` hook mounted at
      # `shell.html.heex`. Seeded here rather than in ChatLive so every
      # surface running this on_mount has it. The five wire values are
      # "unknown", "prompt", "granted", "denied" and "unsupported";
      # "unknown" means the client has not reported yet, and nothing that
      # keys on this assign may render until it has.
      |> assign(:push_permission, "unknown")
      # Task 019ffb7b stage 4 rework: the browser refused the request without
      # ever asking the user (private window, or notifications off for all
      # sites). Deliberately a flag beside `:push_permission` and not a value
      # of it. See the `push_permission_state` clause below.
      |> assign(:push_auto_denied, false)
      # Task 01a1557a-e538 stage 4: this browser's "Push on this device" is
      # turned off in Settings (a per-browser opt-out the PushSubscribe hook
      # keeps). Another fact beside `:push_permission`, which stays "granted".
      |> assign(:push_opted_out, false)
      # Task 01a10d8e: the native shell the PushSubscribe hook runs in
      # ("android" | "ios"), or nil in a browser. Another fact beside
      # `:push_permission`, never a value of it. Inside Burrow Android
      # "denied" is not a browser block, so the /inbox row offers the re-ask.
      |> assign(:push_native_platform, nil)
      # Task 019ffe52 fix B: the browser granted permission and the device
      # still did not get registered. Deliberately a fact beside
      # `:push_permission` rather than a sixth value of it, exactly as
      # `:push_auto_denied` above: the five wire values are a fixed vocabulary
      # that several readers key on by string, and the honest state here needs
      # two facts anyway ("permission granted" AND "registration failed"),
      # which one string cannot carry.
      #
      # WHY a reason and not a boolean. It shipped as `true`/`false` and the designer
      # rejected the copy on review: "If we are going to tell the user
      # something is broken, we need to tell them how to fix (whether they need
      # to do something, or we need to do something)." That question cannot be
      # answered from a boolean, because the two failure routes have opposite
      # answers. `:no_participant` means the user is in no conversations and
      # there is nothing for them to do; `:subscribe_failed` means the browser
      # refused the subscribe and a reload can genuinely change it. One flag
      # covering both forced the copy vague, which is what she caught.
      #
      # nil | :no_participant | :subscribe_failed.
      |> assign(:push_registration_failed, nil)
      # Same rework: the blocked row names the browser and gives the real
      # clicks, so it needs the user agent. Read once at mount from the
      # connect info; it cannot change for the life of the socket.
      |> assign(:user_agent, connect_user_agent(socket))
      # Task 019ffb7b stage 6: seed the AppBadge hook with the count it must
      # paint before any inbox event fires. Without this the OS badge and the
      # title prefix stay blank on a fresh load until the next inbox change,
      # which for an already-behind user is exactly the moment the marker
      # matters most. Connected-only: a dead render has no client to receive
      # the event.
      |> push_app_badge()
      |> maybe_seed_meeting_state(raw_user_id)
      # Vendor support (task 01a1b362 stage 2): a session started or ended,
      # or the switch changed. Re-read the banner, then let a view that shows
      # more (SettingsLive's Support card) refresh through
      # `on_support_access_changed/1`, the `on_access_changed/1` shape.
      # Halts: no view handles the message itself.
      |> attach_hook(:support_access, :handle_info, fn
        {:support_access_changed, _}, socket ->
          socket = assign_support_banner(socket, socket.assigns[:current_user_record])

          socket =
            if function_exported?(socket.view, :on_support_access_changed, 1),
              do: socket.view.on_support_access_changed(socket),
              else: socket

          {:halt, socket}

        _msg, socket ->
          {:cont, socket}
      end)
      # The banner's End now (task 01a232d8 stage 3, ADR 0064): the owner or
      # any install admin ends every live visit from whichever page they are
      # on. `SupportAccess.end_session/2` re-checks who may.
      |> attach_hook(:support_banner_end, :handle_event, fn
        "end_support_sessions", _params, socket ->
          user = socket.assigns[:current_user_record]

          if PlatformWeb.SettingsLive.Support.support_admin?(user) do
            Enum.each(
              Platform.SupportAccess.active_sessions_all(),
              &Platform.SupportAccess.end_session(user, &1.id)
            )
          end

          {:halt, assign_support_banner(socket, user)}

        _event, _params, socket ->
          {:cont, socket}
      end)
      |> attach_hook(:track_path, :handle_params, fn params, url, socket ->
        uri = URI.parse(url)

        # `?more=1` arrives with the More sheet up: the More tab on the
        # Burrow Play pages (dead views, `GamingShell`) is a link here, as
        # there is no ShellLive there to take `open_more_sheet`.
        socket =
          if params["more"] == "1", do: assign(socket, :more_sheet_open, true), else: socket

        # Task 01a1e82a stage 1: the top bar hides ONLY in the call room
        # (`/meetings/<meeting_slug>`, or a chat call's own chat while its
        # call view is open, task 01a2ba9f stage 1). One definition:
        # `MeetingBarPresence.in_call_room?/3`. `:call_view_open` here is
        # the value BEFORE the host's `handle_params`; ChatLive refreshes
        # `:in_call_room` itself when it opens or minimizes the view.
        in_call_room =
          MeetingBarPresence.in_call_room?(
            uri.path,
            MeetingBarPresence.call(socket.assigns),
            socket.assigns[:call_view_open] == true
          )

        # Task 01a01b29 stage 1: navigating INTO a channel is what calls
        # `mark_read_at_channel_tip/2` (`chat/messages_hooks.ex`), which moves
        # the read watermark for that space. Queue the recompute rather than
        # running it inline: the same one-mailbox-turn deferral used for
        # `{:new_message, _}` puts it after that write, so the number reflects
        # the read instead of the state just before it.
        #
        # Gated on `chat_surface?/1` because `MessagesHooks.enter_space/3` and
        # `enter_space_anchored/4` are called from `chat_live.ex` and nowhere
        # else, so `/chat` and `/chat/:space_slug` are the complete set of
        # paths that can move a watermark. Queuing on every navigation of every
        # surface would schedule a recompute that provably cannot change the
        # answer, and the cost is not theoretical: the extra mailbox turn is
        # enough to lose an unrelated `send_update/2` race in the meeting-bar
        # tests. Measured, not guessed.
        socket =
          socket
          |> assign(:current_path, uri.path)
          |> assign(:in_call_room, in_call_room)

        if chat_surface?(uri.path) do
          {:cont, queue_chat_unread_refresh(socket)}
        else
          {:cont, socket}
        end
      end)
      # The `start_async/3` Task's result is only `:ok`; its work is the
      # `{:presence_spaces_resolved, ids}` message it sends. Halted here so no
      # view needs a `handle_async/3` for it.
      |> attach_hook(:shell_chat_space_ids, :handle_async, fn
        :shell_chat_space_ids, _result, socket -> {:halt, socket}
        _name, _result, socket -> {:cont, socket}
      end)
      |> attach_hook(:roster_updates, :handle_info, fn
        # Task 01a01a1b stage 3. The shell releases ITS OWN holds when the
        # viewer loses access to a space, because nobody else may.
        #
        # Before this task ChatLive's `{:participant_left, _}` clause called a
        # bare `ChatPubSub.unsubscribe/1`, which is `Registry.unregister/2` and
        # therefore destroyed the shell's registration along with chat's. Now
        # that each surface releases only its own hold, chat letting go is no
        # longer enough: the shell's `:presence` hold kept the topic alive and a
        # revoked channel went on delivering `{:new_message, _}` — the exact
        # leak task 01a0181f closed. Correct ownership has to be paired with the
        # owner actually doing its half.
        #
        # `:shell_chat_space_ids` is `Chat.list_member_space_ids/1`, which is
        # precisely "the spaces this viewer has a participant row in". So this
        # is not a second predicate that could drift from that one — the row
        # this event announces the deletion of IS the row that query selects
        # on, and the space has left the set by construction.
        #
        # `:cont`, not `:halt`: ChatLive's own release clause is downstream of
        # this hook and has to see the same event.
        {:participant_left, %{participant_type: "user"} = participant}, socket ->
          if participant.participant_id == socket.assigns[:current_user_id] do
            sid = participant.space_id
            held = socket.assigns[:shell_chat_space_ids] || []

            {:cont,
             socket
             |> SpaceTopics.release(sid, :presence)
             |> assign(:shell_chat_space_ids, List.delete(held, sid))}
          else
            {:cont, socket}
          end

        # Task 019fe4b1 stage 3: the subscribe set is resolved in a Task
        # (`resolve_chat_space_ids/2`), so it hands the set back here and the
        # LV process installs the subscriptions itself. Subscribing from the
        # Task would put the messages in a mailbox that dies with it.
        {:presence_spaces_resolved, space_ids}, socket when is_list(space_ids) ->
          # Task 01a01a1b stage 2, finding 2. This used to be append-only:
          # it subscribed `space_ids -- already` and assigned
          # `Enum.uniq(already ++ space_ids)`, so a space that dropped out of
          # the viewer's presence set kept both its live subscription and its
          # entry in the assign, forever. Now it is a genuine reconcile
          # against the incoming set, and the assign names what is held.
          current = socket.assigns[:shell_chat_space_ids] || []

          socket =
            Enum.reduce(space_ids -- current, socket, fn id, acc ->
              SpaceTopics.hold(acc, id, :presence)
            end)

          socket =
            Enum.reduce(current -- space_ids, socket, fn id, acc ->
              SpaceTopics.release(acc, id, :presence)
            end)

          socket = assign(socket, :shell_chat_space_ids, space_ids)

          # Task 01a01b29 stage 1: between the mount-time seed and this branch
          # resolving, this process hears nothing, so a message arriving in
          # that window would stay invisible until the next event. Recomputing
          # once the subscriptions are installed closes the window
          # deterministically.
          #
          # Skipped for an empty resolved set: `total_unread_for_viewer/1`
          # intersects the counts with a KIND-FILTERED SUBSET of this list, so
          # with no spaces at all the recompute can only reproduce the seed's
          # 0. Same reason as the `chat_surface?/1` gate above, and it keeps a
          # viewer with no channels from paying a mailbox turn on every mount.
          if space_ids == [] do
            {:halt, socket}
          else
            {:halt, queue_chat_unread_refresh(socket)}
          end

        # The shell subscribes every member space, so a `presence_diff` reaches
        # every view on this pid. Since the people-online badge was deleted
        # (task 01a1557a-8f80 stage 3) the shell has no use for it; it halts
        # the diff for views with no clause for it and forwards it to a view
        # that opts in with `:presence_diff_downstream?` (ChatLive's
        # PresenceHooks, which refreshes the Members sheet).
        %Phoenix.Socket.Broadcast{event: "presence_diff"}, socket ->
          if socket.assigns[:presence_diff_downstream?] do
            {:cont, socket}
          else
            {:halt, socket}
          end

        {:meeting_joined, payload}, socket ->
          space_id = payload[:space_id]
          space_name = payload[:space_name]
          space_slug = payload[:space_slug] || space_id
          meeting_slug = payload[:meeting_slug]
          call_kind = MeetingState.call_kind(payload[:call_kind], meeting_slug)
          started_at = payload[:started_at] || DateTime.utc_now()

          # Task 01a1e82a stage 2: the restore-on-reconnect join re-broadcasts
          # `:meeting_joined` for a user who never left; that is not a join to
          # announce.
          rejoin? =
            socket.assigns[:meeting_active] == true and
              socket.assigns[:meeting_space_id] == space_id

          socket =
            socket
            |> assign(:meeting_active, true)
            |> assign(:meeting_space_id, space_id)
            |> assign(:meeting_space_name, space_name)
            |> assign(:meeting_space_slug, space_slug)
            |> assign(:meeting_slug, meeting_slug)
            |> assign(:meeting_call_kind, call_kind)
            |> assign(:meeting_started_at, started_at)
            |> assign(:meeting_ended, nil)
            # See the `:track_path` hook above: only the call room hides the bar.
            |> MeetingBarPresence.refresh_in_call_room()
            |> MeetingBarPresence.assign_roster()
            |> MeetingPresenceEvents.track()
            |> MeetingBarPresence.schedule_subscribe()
            # A chat under this shell hides its Call while the call is
            # elsewhere (task 01a2ba9f stage 4 review); this hook halts the
            # message before the chat's own hooks would see it.
            |> PlatformWeb.ChatLive.MeetingHooks.refresh_call_elsewhere()

          socket =
            if rejoin?,
              do: socket,
              else: MeetingPresenceEvents.push_joined(socket, joined_media(socket))

          {:halt, socket}

        # Task 01a1e82a stage 1: runs after the host LV's mount, so the
        # presence subscription can see whether the host already holds one.
        # See `PlatformWeb.MeetingBarPresence`.
        :meeting_bar_presence_subscribe, socket ->
          {:halt,
           socket
           |> MeetingBarPresence.subscribe()
           |> MeetingPresenceEvents.subscribe()}

        # Task 01a1e82a stage 2: the meeting this shell is in was ended
        # (`Meetings.end_meeting/1`). Leave it the way the bar's Leave does,
        # silently (no "You left"), and say who ended it.
        {:meeting_ended, %Meetings.Meeting{} = meeting}, socket ->
          socket =
            if MeetingPresenceEvents.current_meeting?(socket, meeting) do
              # Task 01a2ba9f stage 3: the strip says "Call ended" for a
              # moment where it was showing (not in the call room, which has
              # its own ended screen). Read before the leave resets it.
              strip? = socket.assigns[:in_call_room] != true
              name = socket.assigns[:meeting_space_name]

              # Toast first: it names the meeting from assigns the leave resets.
              {socket, _left} =
                socket
                |> MeetingPresenceEvents.push_ended(meeting)
                |> shell_leave_meeting()

              if strip?, do: show_meeting_ended(socket, name), else: socket
            else
              socket
            end

          project_event_result(socket)

        # An edit to the meeting the host MeetingLive page shows (round 2 of
        # task 01a23daf): the page renames itself from it, so it passes on
        # even when the shell owns the subscription it came in on.
        {:meeting_updated, %Meetings.Meeting{id: id}, _changes},
        %{view: PlatformWeb.MeetingLive, assigns: %{meeting: %Meetings.Meeting{id: id}}} =
            socket ->
          {:cont, socket}

        # Every other lifecycle event on the project topic: only a shell-owned
        # subscription swallows it; a host that subscribed itself expects it.
        {tag, %Meetings.Meeting{}}, socket
        when tag in [
               :meeting_created,
               :meeting_started,
               :meeting_resumed,
               :meeting_cancelled,
               :meeting_rescheduled,
               :meeting_deleted
             ] ->
          project_event_result(socket)

        {:meeting_updated, %Meetings.Meeting{}, _changes}, socket ->
          project_event_result(socket)

        # A move of the meeting the host MeetingLive page shows (task 01a23c2b
        # stage 3): the page re-homes its Project row from it and names the
        # move, so it passes on even when the shell owns the subscription it
        # came in on (the viewer in that meeting's call), as the edit clause
        # above does. The shell follows the meeting to the new project's topic
        # exactly as the general clause below does.
        {:meeting_moved, %Meetings.Meeting{id: id} = meeting, _move},
        %{view: PlatformWeb.MeetingLive, assigns: %{meeting: %Meetings.Meeting{id: id}}} =
            socket ->
          {:cont, follow_moved_meeting(socket, meeting)}

        # Task 01a23c2b stage 2: the meeting this shell is in moved to another
        # project. Its later lifecycle events (`{:meeting_ended, _}` above)
        # are broadcast on the NEW project's topic, so follow it there:
        # `subscribe/1` releases the old topic if the shell owned it. The
        # halt/cont answer is the one for the subscription the message came in
        # on, read before the switch.
        {:meeting_moved, %Meetings.Meeting{} = meeting, _move}, socket ->
          result = project_event_result(socket)
          put_elem(result, 1, follow_moved_meeting(socket, meeting))

        # The bar's avatars and "<N> here" follow the active meeting space's
        # presence. Halt only when the shell owns the subscription; when the
        # host (ChatLive / MeetingLive MeetingHooks) subscribed, it expects
        # the update too.
        {:meeting_presence_update, %{space_id: space_id}}, socket ->
          if space_id == socket.assigns[:meeting_space_id] do
            socket = MeetingBarPresence.assign_roster(socket)

            if MeetingBarPresence.owns_update?(socket, space_id),
              do: {:halt, socket},
              else: {:cont, socket}
          else
            {:cont, socket}
          end

        {:meeting_media_state, %{mic_enabled: mic, camera_enabled: camera} = payload}, socket ->
          # Stage 3 (task 019ee06b): MeetingHooks broadcasts the authoritative
          # post-toggle mic/camera state on `MeetingState.topic(user_id)`.
          # The bar is a LiveComponent so it can't subscribe to PubSub itself —
          # forward the new values via `send_update/2`, the canonical Phoenix
          # pattern for pushing fresh assigns into a LiveComponent from its
          # host LV's `handle_info`. `Map.has_key?/2`-style override on the
          # component side keeps a `false` from the server from being lost.
          #
          # Stage 4 (task 019ee06b): also mirror into the shell's cached
          # `:shell_bar_*` assigns so the no-ChatLive bar-toggle fallback
          # (`shell_meeting_toggle/2`) always flips off the current truth.
          #
          # Task 01a13c62 stage 3: a native-call producer adds `:native` and
          # `:mic_pending`; a browser producer sends neither, so the bar's
          # native state is touched only when the payload carries it.
          native_update = payload |> Map.take([:native, :mic_pending]) |> Enum.to_list()

          send_update(
            PlatformWeb.MeetingBarLive,
            [id: "meeting-bar", mic_on: mic, camera_on: camera] ++ native_update
          )

          socket =
            if Map.has_key?(payload, :native),
              do: assign(socket, :shell_bar_native, payload.native),
              else: socket

          {:halt,
           socket
           |> assign(:shell_bar_mic_on, mic)
           |> assign(:shell_bar_camera_on, camera)}

        {:meeting_left, _payload}, socket ->
          # Task 01a1e82a stage 2: a leave from another surface (the call
          # room's or the chat's own Leave) still says "You left <name>". The
          # shell's own leave paths reset `:meeting_active` before this
          # broadcast loops back, so they are not announced twice.
          left =
            if socket.assigns[:meeting_active] == true,
              do: MeetingPresenceEvents.left_payload(socket)

          socket = if left, do: MeetingPresenceEvents.push_left(socket, left), else: socket

          # Task 01a2ba9f stage 3: a chat or DM call has no host, so it ends
          # when the last person leaves. This leave left nobody behind: the
          # strip (where it showed) says "Call ended" for a moment.
          ended_name =
            if left && left.count == 0 && socket.assigns[:in_call_room] != true,
              do: socket.assigns[:meeting_space_name]

          socket =
            socket
            |> MeetingPresenceEvents.release()
            |> MeetingPresenceEvents.reset()
            |> assign(:meeting_active, false)
            |> assign(:meeting_space_id, nil)
            |> assign(:meeting_space_name, nil)
            |> assign(:meeting_space_slug, nil)
            |> assign(:meeting_slug, nil)
            |> assign(:meeting_call_kind, nil)
            |> assign(:meeting_started_at, nil)
            |> assign(:in_call_room, false)
            |> MeetingBarPresence.release()
            |> MeetingBarPresence.reset()
            # Stage 4 (task 019ee06b): reset cached bar state on leave so a
            # fresh join starts from MeetingBarLive's mount defaults again.
            |> assign(:shell_bar_mic_on, true)
            |> assign(:shell_bar_camera_on, false)
            |> assign(:shell_bar_native, nil)
            |> PlatformWeb.ChatLive.MeetingHooks.refresh_call_elsewhere()

          reset_bar()

          socket = if left && ended_name, do: show_meeting_ended(socket, ended_name), else: socket

          {:halt, socket}

        {:meeting_bar_ended_clear, at}, socket ->
          socket =
            if match?(%{at: ^at}, socket.assigns[:meeting_ended]),
              do: assign(socket, :meeting_ended, nil),
              else: socket

          {:halt, socket}

        # Task 01a2ba9f stage 3: the strip's View call (its page has no Room
        # for a call the server still lists). A call this user still holds
        # is restored by its own room, so go there; anything else says
        # "Call unavailable", whose Close clears the stale record.
        :meeting_bar_view_call, socket ->
          call = MeetingBarPresence.call(socket.assigns)

          socket =
            if call &&
                 MeetingBarPresence.holds_call?(
                   socket.assigns[:current_user_id],
                   socket.assigns[:meeting_space_id]
                 ) do
              push_navigate(socket, to: PlatformWeb.MeetingBarLive.return_to_call_path(call))
            else
              send_update(PlatformWeb.MeetingBarLive, id: "meeting-bar", conn: "unavailable")
              socket
            end

          {:halt, socket}

        :meeting_bar_dismiss, socket ->
          {socket, _left} = shell_leave_meeting(socket)
          {:halt, socket}

        :meeting_bar_leave, socket ->
          # The bar's "Leave" button sends this. See `shell_leave_meeting/1`;
          # task 01a1e82a stage 2 adds the "You left <name>" toast.
          {socket, left} = shell_leave_meeting(socket)
          {:halt, MeetingPresenceEvents.push_left(socket, left)}

        _msg, socket ->
          {:cont, socket}
      end)
      # Tasks-board PubSub → recompute the badge count for the current user
      # (task 019e1322 Stage 3). Single Repo.aggregate, runs in the LV
      # process, idempotent. Filtering by assignee inside the query is
      # cheaper than filtering messages here.
      |> attach_hook(:tasks_count_refresh, :handle_info, fn
        {evt, _payload}, socket
        when evt in [:task_created, :task_updated, :task_deleted] ->
          new_count = compute_tasks_count(socket.assigns[:current_user_id])

          if new_count == socket.assigns[:tasks_count] do
            {:cont, socket}
          else
            {:cont, assign(socket, :tasks_count, new_count)}
          end

        _msg, socket ->
          {:cont, socket}
      end)
      # Inbox PubSub (inbox:<user_id>) → keep the sidebar Inbox badge live.
      # On ANY inbox event, RECOMPUTE the count from the DB via
      # `Inbox.unread_count/1` (one indexed COUNT) and re-assign — exactly like
      # the Tasks badge (`compute_tasks_count`). The old running +1 / -1 counter
      # drifted: it only reacted to add/dismiss, so a `mark_read` or a
      # `dismiss_by_source` rollup dismissal (now broadcast as `:inbox_changed`)
      # silently desynced the badge from the list. The count is
      # `Inbox.reachable_badge_scope/1`, which composes on the list's
      # `unread_scope/1` and adds `is_nil(read_at)`: the badge is the list's
      # unopened subset (task 01a11703), so every counted row is listed, and a
      # read action row is listed without being counted. Opening a row from
      # /inbox (`Inbox.open_item/2`) broadcasts, so the badge moves live.
      # We stay `:cont` so InboxLive's own `handle_info` still runs on `/inbox`.
      |> attach_hook(:access_live_apply, :handle_info, fn
        {:access_changed, _change_id}, socket ->
          user = Accounts.get_user(socket.assigns.current_user_id)

          socket =
            socket
            |> assign(:current_user_record, user)
            |> assign(:access_scope, Scope.for_user(user))

          socket =
            if function_exported?(socket.view, :on_access_changed, 1),
              do: socket.view.on_access_changed(socket),
              else: socket

          {:halt, socket}

        # The person saved their navigation in another window (`Platform.Navigation`).
        {:navigation_changed, _user_id}, socket ->
          user = Accounts.get_user(socket.assigns.current_user_id)
          {:halt, assign(socket, :current_user_record, user)}

        _msg, socket ->
          {:cont, socket}
      end)
      |> attach_hook(:inbox_count_refresh, :handle_info, fn
        {evt, _payload}, socket
        when evt in [:inbox_item_added, :inbox_item_dismissed, :inbox_item_read, :inbox_changed] ->
          new_count = compute_inbox_count(socket.assigns[:current_user_id])

          if new_count == socket.assigns.inbox_unread_count do
            {:cont, socket}
          else
            # Same recomputed number feeds both consumers: the rail badge
            # (assign) and the OS/app-icon + title-prefix markers (pushed to
            # the `AppBadge` hook). Pushing from here is why that hook needs
            # no PubSub subscription and no polling of its own — task
            # 019ffb7b stage 6.
            {:cont, socket |> assign(:inbox_unread_count, new_count) |> push_app_badge()}
          end

        _msg, socket ->
          {:cont, socket}
      end)
      # Chat PubSub (`chat:space:<id>`) -> keep the shell's chat-unread total
      # live on every surface, /tasks included (task 01a01b29 stage 1).
      #
      # THIS HOOK TAKES OUT NO SUBSCRIPTION, DELIBERATELY. The
      # `{:presence_spaces_resolved, _}` branch above already subscribed this
      # process to `chat:space:<id>` for every space the viewer participates
      # in. That set CONTAINS the set counted here: the count adds a kind
      # allow-list on top of the same participation predicate, so every counted
      # space is one this process hears from, and the extra subscriptions cost
      # a recompute that returns the same integer. `Phoenix.PubSub`'s registry
      # runs `keys: :duplicate`, so subscribing a topic this pid already holds
      # registers it twice and every broadcast then fires `handle_info` twice,
      # while a single `unsubscribe` (`Registry.unregister/2`) drops ALL of
      # this pid's registrations for it. That pair is how the unread badge died
      # in `cb429830`. This is a consumer of an existing subscription and must
      # stay one.
      |> attach_hook(:chat_count_refresh, :handle_info, fn
        {evt, _payload}, socket when evt in [:new_message, :message_deleted] ->
          # `:cont`, never `:halt`. On `/chat`, `ChatLive`'s `MessagesHooks`
          # consumes the same `{:new_message, _}`; halting here would kill the
          # message list.
          {:cont, queue_chat_unread_refresh(socket)}

        :chat_unread_refresh, socket ->
          # `:halt` because nothing else consumes this message and an
          # unhandled `handle_info` logs a warning.
          new_count = compute_chat_unread(socket.assigns[:current_user_record])
          socket = assign(socket, :chat_unread_refresh_queued, false)

          if new_count == socket.assigns[:chat_unread_count] do
            {:halt, socket}
          else
            {:halt, assign(socket, :chat_unread_count, new_count)}
          end

        _msg, socket ->
          {:cont, socket}
      end)
      |> attach_hook(:drawer_events, :handle_event, fn
        # Stage 4 (task 019ee06b): meeting-bar JS hook pushes these to the
        # active LiveView. On /chat the ChatLive's MeetingHooks owns the
        # toggle (assigns :mic_enabled / :camera_enabled, drives the local
        # LiveKit room, broadcasts via MeetingState) and `:halt`s the event
        # — we yield to it by returning `:cont` here. On any other route
        # (e.g. /tasks) MeetingHooks is NOT attached, so :mic_enabled is
        # absent and ShellLive becomes the single producer: flip the cached
        # bar-state, push the LiveKit toggle for the MeetingClient JS hook
        # listening on the global socket (meeting_client.js:37-38), and
        # broadcast the authoritative post-toggle pair via
        # `MeetingState.broadcast_media_state/2`. The broadcast loops back
        # into ShellLive's `:meeting_media_state` handler which `send_update`s
        # the bar — same path MeetingHooks uses, so the surfaces converge.
        "meeting_toggle_mic", _params, socket ->
          if Map.has_key?(socket.assigns, :mic_enabled) do
            {:cont, socket}
          else
            {:halt, shell_meeting_toggle(socket, :mic)}
          end

        "meeting_toggle_camera", _params, socket ->
          if Map.has_key?(socket.assigns, :camera_enabled) do
            {:cont, socket}
          else
            {:halt, shell_meeting_toggle(socket, :camera)}
          end

        # Task 01a1e82a remediation round 2: on a page without the chat's
        # call client the bar toggles the LiveKit room in the browser
        # (`toggleLocalMedia` in meeting_bar.js) and reports the pair the
        # room CONFIRMED. Cache it and fan it out, so MeetingState, other
        # tabs and a later return to the chat agree with the room. Nothing
        # is flipped optimistically and no `toggle-mic` is pushed.
        "meeting_media_confirmed", %{"mic" => mic, "camera" => camera}, socket
        when is_boolean(mic) and is_boolean(camera) ->
          if uid = socket.assigns[:current_user_id] do
            MeetingState.broadcast_media_state(uid, %{mic_enabled: mic, camera_enabled: camera})
          end

          {:halt,
           socket
           |> assign(:shell_bar_mic_on, mic)
           |> assign(:shell_bar_camera_on, camera)}

        "meeting_media_confirmed", _params, socket ->
          {:halt, socket}

        # Task 01a2ba9f stage 2: the iOS app's NATIVE call, seen from a page
        # with no call client mounted (/tasks, /calendar, a chat other than
        # the call's). `meeting_client.js` is what normally reports the native
        # call, and it is gone with its element, so the bar's
        # `meeting_bar_native` island talks to the plugin itself and reports
        # here: `pending` while a mute it asked for is unconfirmed, then the
        # call's CONFIRMED pair (or `null` for a mic the call would not
        # report, which the strip shows as "Microphone status unavailable").
        #
        # Only from a LIVE native call (`live: true`, Moore's review): the
        # strip shows in the app for a call on any device, and an idle
        # plugin's `mic: false` broadcast here turned the computer's web
        # strip to "Microphone off" over a live mic. Anything else is dropped
        # before it is stored or fanned out.
        "meeting_bar_native", %{"live" => true} = params, socket ->
          {:halt, shell_native_media(socket, params)}

        "meeting_bar_native", _params, socket ->
          {:halt, socket}

        # Task 01a1e82a stage 2: the explicit leave the full-load guard
        # ("Leave call and go") and the phone Leave sheet use. The same server
        # path as the bar's Leave (left_at stamped, other tabs flipped); the
        # "You left" payload comes back as the reply, because the guard
        # stashes it for the page it is about to load instead of showing it.
        "meeting_presence_leave", _params, socket ->
          {socket, left} = shell_leave_meeting(socket)
          {:halt, %{left: left}, socket}

        # The phone Leave sheet's "End for everyone", offered only to the
        # meeting's host. The `{:meeting_ended, _}` broadcast then takes
        # every shell in the call out of it.
        "meeting_presence_end", _params, socket ->
          _ = PlatformWeb.MeetingPresenceEvents.end_for_everyone(socket)
          {:halt, socket}

        # Mobile bottom-nav More tab → opens the long-tail sheet (task 019e1322 Stage 2)
        "open_more_sheet", _params, socket ->
          {:halt, assign(socket, :more_sheet_open, true)}

        "close_more_sheet", _params, socket ->
          {:halt, assign(socket, :more_sheet_open, false)}

        "toggle_theme_picker", _params, socket ->
          {:halt, assign(socket, :theme_picker_open, !socket.assigns[:theme_picker_open])}

        "close_theme_picker", _params, socket ->
          {:halt, assign(socket, :theme_picker_open, false)}

        # The "Names masked" chip's confirm (task 01a1600d stage 2): the chip
        # only opens it, so a stray tap during a screen share never unmasks.
        "toggle_mask_chip", _params, socket ->
          {:halt, assign(socket, :mask_chip_open, !socket.assigns[:mask_chip_open])}

        "close_mask_chip", _params, socket ->
          {:halt, assign(socket, :mask_chip_open, false)}

        # The ThemePicker hook has already applied the choice in the browser
        # (window.burrowTheme.apply); this stores it so the next load, on any
        # device, server-renders it (task 01a1557a stage 4). An anonymous
        # shell or a value outside the registry writes nothing.
        #
        # Both theme events reply (task 01a19555 stage 3): `ok: false` tells
        # the hook the write was refused (anonymous, or a value outside the
        # registry), and the hook re-applies the previous theme and shows its
        # save error.
        "set_theme", params, socket ->
          {reply, socket} = put_theme_reply(socket, params)
          {:halt, reply, socket}

        # "Use install default": forget the stored choice. The reply carries
        # the install default the hook has already applied.
        "clear_theme", _params, socket ->
          {reply, socket} = clear_theme_reply(socket)
          {:halt, reply, socket}

        # Screen-share name masking (task 01a1600d stage 1). `masked` is the
        # DESIRED state, as the Chat and Tasks rails already send it. The
        # chip's confirm (always closed by this event) sends it from any page.
        #
        # On a masking page (`@mask_page_views`) the page's own handler owns
        # the event: it clears its per-LiveView reveal set and relabels its
        # rail, and it writes through `put_mask_names/2` below. Yield to it,
        # so there is one write per event. Everywhere else nothing on the page
        # is masked, so the shell writes and halts. On /settings that also
        # flips the switch, which renders from `@mask_names?` and
        # `@current_user_record`.
        #
        # WHY a list of views and not a probe for a `:mask_names?` assign:
        # every shell socket now carries `:mask_names?` (seeded above), and
        # SettingsLive holds it too but handles `set_mask_names`, not this
        # event. An assign probe would yield on every page and this event
        # would then reach a LiveView with no clause for it.
        "toggle_mask_names", params, socket ->
          socket = assign(socket, :mask_chip_open, false)

          if socket.view in @mask_page_views do
            {:cont, socket}
          else
            {:halt, shell_toggle_mask_names(socket, params["masked"] in ["true", true])}
          end

        _event, _params, socket ->
          {:cont, socket}
      end)
      # Web-push wiring (task 019ffb7b stage 3). These four events come from
      # the `PushSubscribe` hook anchored in `shell.html.heex`, plus the
      # `enable_notifications` click that the chat banner and the `/inbox`
      # notification-state row (stage 4) emit. They lived on
      # `PlatformWeb.ChatLive` until this stage, which bound the whole feature
      # to `/chat`.
      #
      # The attach is the right home rather than the template alone: the
      # `:external_chat` and `:meet_member` live_sessions run this same
      # on_mount chain while rendering the chrome-less `:external` / `:guest`
      # layouts, so a template-only move would drop them.
      |> attach_hook(:push_events, :handle_event, fn
        "push_subscribed", %{"endpoint" => endpoint, "keys" => keys}, socket ->
          # `Platform.Push.subscribe/2` keys a subscription to a
          # `Chat.Participant` id, which is per-space. `:current_participant`
          # is assigned by ChatLive and MeetingLive and by nothing else, so off
          # those surfaces this clause used to have nothing to key to and threw
          # the endpoint away.
          #
          # It no longer needs to. `Push.subscribe_for_user/2` files the device
          # against a user-typed participant row the user already has, and
          # `Push.distinct_endpoint_subscriptions/1` resolves a user's devices
          # across ALL of their user-typed rows, so one row is reachable from
          # every conversation. No re-keying of `push_subscriptions` required
          # (task 019ffe52).
          #
          # A user in no space at all still has nowhere to file to, so the
          # failure branch survives fix A and has to be reported honestly
          # (task 019ffe52 fix B). This clause used to assign "granted"
          # unconditionally, OUTSIDE the write, so a registration that wrote
          # nothing still told the user notifications were on.
          #
          # On success: the permission moves to "granted" and the failure reason
          # clears to nil, so a retry that works undoes an earlier failure. On
          # failure: `:push_permission` is left exactly as it was, because this
          # event is not evidence about the browser's permission either way,
          # and `:push_registration_failed` carries the REASON instead.
          #
          # `:no_participant` is the reason every failure on this path reduces
          # to for the user: their account is in no conversation, so there is
          # no row to key a subscription to. `:no_user` (no session on the
          # socket) and a changeset error are not distinct from the user's
          # point of view and there is nothing they could do about either, so
          # they take the same copy rather than inventing states nobody can
          # act on. The specific reason still reaches the log below.
          attrs = %{
            endpoint: endpoint,
            keys: %{p256dh: keys["p256dh"], auth: keys["auth"]}
          }

          result =
            case {socket.assigns[:current_participant], socket.assigns[:current_user_id]} do
              {%{id: participant_id}, _} -> Push.subscribe(participant_id, attrs)
              {nil, user_id} when is_binary(user_id) -> Push.subscribe_for_user(user_id, attrs)
              {nil, _} -> {:error, :no_user}
            end

          case result do
            {:ok, _subscription} ->
              {:halt,
               socket
               |> assign(:push_registration_failed, nil)
               |> assign(:push_opted_out, false)
               |> assign(:push_permission, "granted")}

            {:error, reason} ->
              Logger.warning(
                "web push registration not stored: " <>
                  inspect(reason, printable_limit: 500)
              )

              {:halt, assign(socket, :push_registration_failed, :no_participant)}
          end

        # `auto_denied` (stage 4 rework) is a SEPARATE fact, carried beside the
        # permission rather than folded into it: the five wire values above are
        # a fixed vocabulary that several readers key on by string, so a sixth
        # would break them silently. The hook sets it when the browser refused
        # without ever showing a dialog. See
        # `assets/js/hooks/push_subscribe.js`. Absent from older payloads and
        # from every non-denied state, hence the `== true`.
        "push_permission_state", %{"state" => state} = params, socket ->
          {:halt,
           socket
           |> assign(:push_permission, state)
           |> assign(:push_auto_denied, params["auto_denied"] == true)
           |> assign(:push_opted_out, params["opted_out"] == true)
           |> assign(:push_native_platform, native_platform(params["native_platform"]))}

        "push_unsupported", _params, socket ->
          {:halt, assign(socket, :push_permission, "unsupported")}

        # pushManager.subscribe/1 rejected after the browser already granted
        # permission. Deliberately leaves :push_permission alone: a failed
        # subscribe is not a denial, and downgrading the assign would hide
        # the banner from a user who still has no working subscription.
        #
        # This is the client-side twin of the `push_subscribed` failure branch
        # above (task 019ffe52 fix B): same assign, DIFFERENT reason. It first
        # shipped setting the same boolean as that branch, on the argument that
        # one user-visible outcome reached from two directions should be one
        # state. Design review killed that argument: the outcomes are not the
        # same, because who has to act differs. Here the browser refused the
        # subscribe, so a reload can genuinely change the result and the user
        # is the one who can try. There, the account is in no conversation and
        # the user can do nothing at all. Collapsing the two is what made the
        # copy unactionable.
        "push_subscribe_failed", params, socket ->
          Logger.warning(
            "web push subscribe failed: " <>
              inspect(Map.take(params, ["name", "message"]), printable_limit: 500)
          )

          {:halt, assign(socket, :push_registration_failed, :subscribe_failed)}

        # Fired by the chat banner and, from stage 4, by the `/inbox`
        # notification-state row (`PlatformWeb.Components.NotificationState`).
        # Handled here rather than per-LiveView so both call sites reach the
        # same handler on every surface that runs this on_mount chain.
        "enable_notifications", _params, socket ->
          {:halt, push_event(socket, "request_push_permission", %{})}

        # Settings' "Push on this device" switch turned off (task 01a1557a-e538
        # stage 4). Web push only: the hook unsubscribes this browser, sets
        # its opt-out and answers with `push_unsubscribed`.
        "disable_notifications", _params, socket ->
          {:halt, push_event(socket, "disable_push", %{})}

        # The hook dropped this browser's subscription. Forget the endpoint for
        # THIS user only (`Push.unsubscribe_for_user/2` never touches another
        # user's row for the same endpoint) and show the switch off.
        "push_unsubscribed", params, socket ->
          case {socket.assigns[:current_user_id], params["endpoint"]} do
            {user_id, endpoint} when is_binary(user_id) and is_binary(endpoint) ->
              Push.unsubscribe_for_user(user_id, endpoint)

            _ ->
              :ok
          end

          {:halt, assign(socket, :push_opted_out, true)}

        _event, _params, socket ->
          {:cont, socket}
      end)

    {:cont, socket}
  end

  # Only the two shells that exist; anything else a client sends is a browser.
  defp native_platform(platform) when platform in ["android", "ios"], do: platform
  defp native_platform(_), do: nil

  # Raw user-agent header for the surfaces that vary copy by browser (today:
  # the `/inbox` blocked-notifications row). Requires `:user_agent` in the
  # LiveSocket's `connect_info` (see `PlatformWeb.Endpoint`), or the connected
  # mount would report nil and silently undo what the dead render worked out.
  #
  # `get_connect_info/2` raises anywhere but a root LiveView's mount, and
  # ChatLive also mounts nested under MeetingLive through `embedded_mount/3`.
  # Guarding on the same key LiveView checks means such a mount degrades to
  # the generic instruction instead of crashing the surface.
  defp connect_user_agent(socket) do
    if socket.private[:connect_info], do: get_connect_info(socket, :user_agent)
  end

  def default_agent_status do
    # Use non-blocking status() to avoid blocking mount
    status = WorkspaceBootstrap.status()

    result =
      case status do
        %{reachable?: true} -> :online
        %{configured?: true} -> :offline
        _ -> fallback_default_agent_status()
      end

    # Boot the runtime asynchronously if not already running. Task 01a089e5
    # stage 3: was a bare `Task.start` — see `WorkspaceBootstrap.boot_async/1`
    # for why this now runs under `Platform.TaskSupervisor`.
    unless status.reachable? do
      WorkspaceBootstrap.boot_async()
    end

    result
  end

  defp fallback_default_agent_status do
    case default_persisted_agent() do
      %Agent{} = agent ->
        case AgentServer.start_agent(agent) do
          {:ok, pid} when is_pid(pid) ->
            :online

          {:error, _reason} ->
            if agent.status == "paused", do: :paused, else: :offline
        end

      nil ->
        :unknown
    end
  end

  defp default_persisted_agent do
    from(a in Agent,
      where: a.slug == "main" and a.status != "archived",
      limit: 1
    )
    |> Repo.one()
  rescue
    _ -> nil
  end

  # The shell's chat subscribe set (task 01a01f4c): `Chat.list_member_space_ids/1`,
  # participation-only and every kind. It decides which `chat:space:<id>`
  # topics this pid holds, so it decides whether the rail badge can move on a
  # live post from `/tasks`. It carries no names, which is why it carries no
  # org fence. Runs in the `start_async/3` Task and hands the set back as
  # `{:presence_spaces_resolved, ids}` for the LV process to subscribe.
  #
  # `list_member_space_ids/1` is guarded `when is_binary(user_id)`, and a nil
  # user is reachable: `ShellLive` runs first in every `on_mount` chain, ahead
  # of `LiveAuth`, so the Task has already spawned before any auth redirect
  # can halt the mount (see `router.ex`).
  defp resolve_chat_space_ids(lv_pid, user_id) when is_binary(user_id) do
    send(lv_pid, {:presence_spaces_resolved, Chat.list_member_space_ids(user_id)})
    :ok
  end

  defp resolve_chat_space_ids(lv_pid, _user_id) do
    send(lv_pid, {:presence_spaces_resolved, []})
    :ok
  end

  defp maybe_subscribe_meeting_state(socket, raw_user_id) when is_binary(raw_user_id) do
    MeetingState.subscribe(raw_user_id)
    socket
  end

  defp maybe_subscribe_meeting_state(socket, _), do: socket

  # On a fresh shell mount (e.g. after a `live_navigate`), the one-shot
  # `:meeting_joined` PubSub event from the original join is long gone — so
  # the mini-bar would render hidden even though the user is still in a
  # meeting. Synchronously hydrate from the ETS-backed `Platform.Meetings.State`
  # cache (stage 1) so the bar paints correctly on first render.
  #
  # Only runs on the WS-connected mount (skipping the static/disconnected
  # render) — matches the existing async-load pattern. ETS lookup is
  # lock-free so it's cheap even at peak.
  defp maybe_seed_meeting_state(socket, raw_user_id) when is_binary(raw_user_id) do
    if connected?(socket) do
      seed_meeting_state_from_storage(socket, raw_user_id)
    else
      socket
    end
  end

  defp maybe_seed_meeting_state(socket, _), do: socket

  defp seed_meeting_state_from_storage(socket, raw_user_id) when is_binary(raw_user_id) do
    case MeetingState.get_for_user(raw_user_id) do
      %{
        space_id: space_id,
        space_name: space_name,
        space_slug: space_slug,
        meeting_slug: meeting_slug,
        started_at: started_at
      } = state ->
        socket
        |> assign(:meeting_active, true)
        |> assign(:meeting_space_id, space_id)
        |> assign(:meeting_space_name, space_name)
        |> assign(:meeting_space_slug, space_slug)
        |> assign(:meeting_slug, meeting_slug)
        |> assign(:meeting_call_kind, MeetingState.call_kind(state[:call_kind], meeting_slug))
        |> assign(:meeting_started_at, started_at)
        |> MeetingBarPresence.assign_roster()
        |> MeetingPresenceEvents.track()
        |> MeetingBarPresence.schedule_subscribe()

      _ ->
        socket
    end
  end

  # The bar's Leave, the guard's "Leave call and go" and a host-ended
  # meeting all leave through here. Two cleanup steps in order: (1) stamp the
  # durable participant row server-side via `Meetings.leave_for_user/2` so a
  # presence-driven roster refetch after the COUNT decrement does NOT still
  # see this user as active, then (2) broadcast the leave event so any other
  # LV tabs for this user flip out of meeting mode. The bar path used to skip
  # (1) entirely — MeetingHooks' `stamp_local_left/1` was the only
  # leave-stamp writer and it only fires when the in-chat LV (where
  # MeetingHooks is attached) is still mounted (task 019ee06b).
  #
  # Returns the socket with the meeting assigns reset, plus the "You left"
  # payload (task 01a1e82a stage 2), read after (1) and before the reset.
  defp shell_leave_meeting(socket) do
    space_id = socket.assigns[:meeting_space_id]
    uid = socket.assigns[:current_user_id]

    if space_id && uid do
      Meetings.leave_for_user(space_id, uid)
    end

    left = MeetingPresenceEvents.left_payload(socket)

    socket =
      socket
      |> assign(:meeting_active, false)
      |> assign(:meeting_space_id, nil)
      |> assign(:meeting_space_name, nil)
      |> assign(:meeting_space_slug, nil)
      |> assign(:meeting_slug, nil)
      |> assign(:meeting_call_kind, nil)
      |> assign(:meeting_started_at, nil)
      |> assign(:in_call_room, false)
      |> MeetingBarPresence.release()
      |> MeetingBarPresence.reset()
      |> MeetingPresenceEvents.release()
      |> MeetingPresenceEvents.reset()
      |> assign(:shell_bar_mic_on, true)
      |> assign(:shell_bar_camera_on, false)
      |> assign(:shell_bar_native, nil)

    # Broadcast after the reset, so this process's own `:meeting_left`
    # finds `:meeting_active` false and does not announce the leave again.
    if uid do
      MeetingState.broadcast_left(uid)
    end

    reset_bar()

    {socket, left}
  end

  # The strip's per-call state back to a fresh mount's: no native call, no
  # mute in flight, the microphone unreported and the call connected (task
  # 01a2ba9f stage 3), so the next join never inherits this one's.
  defp reset_bar do
    send_update(PlatformWeb.MeetingBarLive,
      id: "meeting-bar",
      native: nil,
      mic_pending: false,
      mic_on: nil,
      conn: "connected",
      reconnect: true
    )
  end

  # How long "Call ended" stays before the strip goes (direction canvas
  # 01a2baa1: "briefly show 'Call ended' before removing the strip").
  @meeting_ended_ms 4_000

  @doc false
  def meeting_ended_ms, do: @meeting_ended_ms

  defp show_meeting_ended(socket, name) do
    at = System.unique_integer([:monotonic])
    Process.send_after(self(), {:meeting_bar_ended_clear, at}, @meeting_ended_ms)
    assign(socket, :meeting_ended, %{name: name, at: at})
  end

  # The meeting this shell is in moved: take the new project's topic
  # (`subscribe/1` releases the old one if the shell owned it).
  defp follow_moved_meeting(socket, %Meetings.Meeting{} = meeting) do
    if MeetingPresenceEvents.current_meeting?(socket, meeting) and
         socket.assigns[:meeting_project_id] != meeting.project_id do
      socket
      |> assign(:meeting_project_id, meeting.project_id)
      |> MeetingPresenceEvents.subscribe()
    else
      socket
    end
  end

  defp project_event_result(socket) do
    if MeetingPresenceEvents.owns_update?(socket), do: {:halt, socket}, else: {:cont, socket}
  end

  # The mic / camera pair the "You joined" toast names: the committed media
  # intent when one is cached, else the bar's defaults.
  defp joined_media(socket) do
    case MeetingState.media_intent(socket.assigns[:current_user_id]) do
      %{mic_enabled: mic, camera_enabled: camera} ->
        %{mic: mic, camera: camera}

      nil ->
        %{
          mic: socket.assigns[:shell_bar_mic_on] != false,
          camera: socket.assigns[:shell_bar_camera_on] == true
        }
    end
  end

  # Derive a human-readable module name from the LiveView module atom.
  defp derive_active_module(view) do
    case view do
      PlatformWeb.GameStudioLive ->
        "Studio"

      PlatformWeb.ChatLive ->
        "Chat"

      PlatformWeb.ControlCenterLive ->
        "Agents"

      PlatformWeb.AgentConfigLive ->
        "Agents"

      PlatformWeb.TasksLive ->
        "Tasks"

      PlatformWeb.MeetingLive ->
        "Meetings"

      PlatformWeb.SkillsLive ->
        "Skills"

      PlatformWeb.ChangelogLive ->
        "Changelog"

      PlatformWeb.BookingSettingsLive ->
        "Booking links"

      PlatformWeb.SettingsLive ->
        "Settings"

      PlatformWeb.UsageLive ->
        "Usage"

      PlatformWeb.AdminPromptsLive ->
        "Admin"

      PlatformWeb.AdminFederationLive ->
        "Admin"

      PlatformWeb.AdminOrgsLive ->
        "Admin"

      PlatformWeb.AdminSignInUsersLive ->
        "Admin"

      PlatformWeb.AdminVaultLive ->
        "Admin"

      # Task 01a10315 stage 5: "Connect your AI", not the module name.
      PlatformWeb.ConnectAiLive ->
        "Connect your AI"

      PlatformWeb.GettingStartedLive ->
        "Getting started"

      # Task 01a19554-fd07 stage 2: the first-run goal box at /start; the
      # fallback below would print "FirstRun" in the mobile header.
      PlatformWeb.FirstRunLive ->
        "Get started"

      # Task 01a1a2e4-9265 stage 4: the fallback would print "AccessRoles".
      PlatformWeb.AccessRolesLive ->
        "Custom roles"

      # Task 01a1b7b6 stage 3: the fallback would print "AdminUpdates".
      PlatformWeb.AdminUpdatesLive ->
        "Updates"

      # Task 01a23366 stage 4: the fallback would print "AdminAgentsAcrossOrgs".
      PlatformWeb.AdminAgentsAcrossOrgsLive ->
        "Agents across organisations"

      # Task 01a23287 stage 5: the fallback would print "Rollup" and
      # "AdminHeadquarters". Both views exist only on a linked install.
      PlatformWeb.RollupLive ->
        "Locations"

      PlatformWeb.AdminHeadquartersLive ->
        "Headquarters"

      _ ->
        view
        |> Module.split()
        |> List.last()
        |> String.replace("Live", "")
        |> String.replace("_", " ")
    end
  end

  # `set_theme` from the ThemePicker hook (task 01a1557a stage 4). Only the
  # two registry fields are passed on, and `Accounts.put_theme_preference/2`
  # validates them against `ThemePreference` (an org preset only when it is
  # in the person's visible published set, read at the write; task
  # 01a1557a-fe9b stage 3); an invalid value or a shell with
  # no `%User{}` record (anonymous) leaves the socket and the row untouched.
  # `:current_user` on ShellLive is a display-name string, so the record is
  # the only handle on the user. Public only so the anonymous branch can be
  # tested without an anonymous ShellLive route.
  #
  # An org preset also pushes `burrow:org-theme` with that theme's CSS (task
  # 01a1557a stage 5). The root layout's `<style id="org-themes">` is only
  # rendered on a full page load, so a theme published after it loaded (the
  # picker lists it, because a live navigation remounts the shell) has no
  # CSS on the page and nothing repaints. The ThemePicker hook injects the
  # block into #org-themes when its preset is not already registered there.
  # The payload is built here, never from client input: the theme is re-read
  # from the person's visible published set and rendered by OrgThemeCss,
  # which re-sanitises every stored value through the Tokens allowlist.
  @doc false
  def put_theme(socket, params), do: socket |> put_theme_reply(params) |> elem(1)

  @doc false
  # `put_theme/2` plus the reply the hook reads: `%{ok: true}` when the
  # choice was stored, `%{ok: false}` with the socket and the row untouched
  # otherwise (task 01a19555 stage 3).
  def put_theme_reply(socket, params) when is_map(params) do
    with %Accounts.User{} = user <- socket.assigns[:current_user_record],
         {:ok, %Accounts.User{} = updated} <-
           Accounts.put_theme_preference(user, Map.take(params, ["preset", "mode"])) do
      socket =
        socket
        |> assign(:current_user_record, updated)
        |> push_org_theme(updated)

      {%{ok: true}, socket}
    else
      _ -> {%{ok: false}, socket}
    end
  end

  def put_theme_reply(socket, _params), do: {%{ok: false}, socket}

  @doc false
  # `clear_theme` (task 01a19555 stage 3): deletes the stored choice through
  # `Accounts.clear_theme_preference/1` and replies with the install default
  # the person now follows. An anonymous shell writes nothing: `ok: false`.
  def clear_theme_reply(socket) do
    default = ThemePreference.default()

    with %Accounts.User{} = user <- socket.assigns[:current_user_record],
         {:ok, %Accounts.User{} = updated} <- Accounts.clear_theme_preference(user) do
      {%{ok: true, preset: default["preset"], mode: default["mode"]},
       assign(socket, :current_user_record, updated)}
    else
      _ -> {%{ok: false, preset: default["preset"], mode: default["mode"]}, socket}
    end
  end

  defp push_org_theme(socket, user) do
    # The STORED preset (what put_theme_preference just accepted), looked up
    # in the visible published set, which is the visibility check.
    preset = get_in(user.preferences || %{}, ["theme", "preset"])

    with "org-" <> _ <- preset,
         %Platform.Theming.OrgTheme{} = theme <-
           user
           |> Platform.Theming.list_published_for_user()
           |> Enum.find(&(Platform.Theming.OrgTheme.preset_id(&1) == preset)),
         css when is_binary(css) <- Platform.Theming.OrgThemeCss.render([theme]) do
      push_event(socket, "burrow:org-theme", %{preset: preset, css: css})
    else
      _ -> socket
    end
  end

  @doc false
  # Public for the guard test that compares this list with every module that
  # defines a `"toggle_mask_names"` handler.
  def mask_page_views, do: @mask_page_views

  @doc """
  Persist the person's screen-share name masking (on = masked for 12 hours,
  off = the key is deleted) and keep `:current_user_record` current.

  The web layer's only route to `Platform.Accounts.put_mask_names/3`: the
  Chat and Tasks rails' `toggle_mask_names`, SettingsLive's
  `set_mask_names` and the shell's own `toggle_mask_names` clause all call
  this. On `{:ok, user}` the socket's `:current_user_record` becomes the
  updated user, so anything reading the mask's end time from it (Settings'
  helper, the shell chip) reads the new value rather than the one loaded at
  mount. On error (an anonymous session has no user row) the socket comes
  back unchanged.

  It does NOT assign `:mask_names?`. Each caller keeps that, so each page's
  own semantics, including the anonymous assign-only mode, are unchanged.
  """
  @spec put_mask_names(Phoenix.LiveView.Socket.t(), boolean()) :: Phoenix.LiveView.Socket.t()
  def put_mask_names(socket, masked?) when is_boolean(masked?) do
    case Accounts.put_mask_names(socket.assigns[:current_user_record], masked?) do
      {:ok, %Accounts.User{} = updated} -> assign(socket, :current_user_record, updated)
      _error -> socket
    end
  end

  # The shell's write for a page that masks nothing. `:mask_names?` follows
  # the STORED state when the write landed and is left alone when it did not.
  defp shell_toggle_mask_names(socket, masked?) do
    before = socket.assigns[:current_user_record]
    socket = put_mask_names(socket, masked?)

    case socket.assigns[:current_user_record] do
      ^before -> socket
      updated -> assign(socket, :mask_names?, Accounts.mask_names?(updated))
    end
  end

  # Every signed-in viewer sees the banner while a session is live: it is the
  # honesty mechanism, so it is not limited to admins. "Details" links to
  # Settings → Support only for a viewer who can see that card.
  # Only on an install with a vendor key configured: without one no session
  # can be issued, and every other install's shell mount stays one query
  # lighter (tasks_live_switch_budget_test).
  defp assign_support_banner(socket, %Accounts.User{} = user) do
    if Platform.SupportAccess.Config.configured?(),
      do: assign_live_support_banner(socket, user),
      else: assign_support_banner(socket, nil)
  end

  defp assign_support_banner(socket, _user) do
    socket
    |> assign(:support_sessions, [])
    |> assign(:support_details?, false)
  end

  defp assign_live_support_banner(socket, user) do
    socket
    |> assign(:support_sessions, Platform.SupportAccess.active_sessions_all())
    |> assign(:support_details?, PlatformWeb.SettingsLive.Support.support_admin?(user))
  end

  defp mask_zone(socket) do
    if connected?(socket),
      do: CalendarWindow.resolve_time_zone((get_connect_params(socket) || %{})["timezone"])
  end

  # Stage 4 (task 019ee06b): no-ChatLive fallback for bar-initiated
  # `meeting_toggle_mic` / `meeting_toggle_camera` events from the
  # MeetingBar JS hook. Three side effects, in order:
  #
  #   1. Flip the corresponding cached `:shell_bar_*` assign so a rapid
  #      double-click reads the post-toggle truth, not the stale default.
  #   2. `push_event(socket, "toggle-mic"|"toggle-camera", %{})` — the
  #      MeetingClient JS hook listens on the global LiveView socket
  #      (`meeting_client.js:37-38`), so a push from ANY mounted LV
  #      reaches LiveKit. This is what actually mutes/unmutes the local
  #      track when MeetingHooks isn't mounted.
  #   3. Broadcast the authoritative pair via
  #      `MeetingState.broadcast_media_state/2`. The broadcast loops back
  #      into this same shell's `:meeting_media_state` handler, which
  #      `send_update`s the bar — same convergence path as MeetingHooks
  #      so every consumer (other tabs on /chat, other shells) ends in
  #      lockstep.
  #
  # Anonymous shells (no `current_user_id`) skip the broadcast — there's
  # no per-user topic to fan out on. We still flip the local cache so a
  # logged-in-soon-to-be flow doesn't drift.
  #
  # Task 01a13c62 stage 3: while the native call owns the media
  # (`:shell_bar_native` set) the fallback never flips. It asks with the
  # same `%{want: bool}` MeetingHooks sends, and the bar changes only when
  # `meeting_client.js` reports the CONFIRMED state. Where no MeetingClient
  # is mounted the ask goes nowhere and the bar keeps showing the truth.
  # See the `meeting_bar_native` event. The native map is what the call's
  # `capabilities()` said (or, without them, what the shell already holds);
  # it rides the same `:meeting_media_state` broadcast MeetingHooks sends, so
  # the bar, MeetingState and other tabs converge on the call's truth.
  defp shell_native_media(socket, params) do
    mic = params["mic"]
    camera = params["camera"]
    pending? = params["pending"] == true

    # A mic the call has not reported cannot be shown or toggled: the strip
    # says "Microphone status unavailable" and offers no Mute until it does
    # (an unknown is not a mute in flight, so it is not `mic_pending`).
    native =
      case {shell_native_caps(params["caps"], socket.assigns[:shell_bar_native]), mic} do
        {caps, m} when is_boolean(m) -> caps
        {caps, _unknown} -> %{caps | mic: false}
      end

    mic_on = if is_boolean(mic), do: mic, else: socket.assigns[:shell_bar_mic_on] != false

    camera_on =
      if is_boolean(camera), do: camera, else: socket.assigns[:shell_bar_camera_on] == true

    if uid = socket.assigns[:current_user_id] do
      MeetingState.broadcast_media_state(uid, %{
        mic_enabled: mic_on,
        camera_enabled: camera_on,
        native: native,
        mic_pending: pending?
      })
    end

    socket
    |> assign(:shell_bar_native, native)
    |> assign(:shell_bar_mic_on, mic_on)
    |> assign(:shell_bar_camera_on, camera_on)
  end

  defp shell_native_caps(%{} = caps, _held),
    do: %{
      mic: caps["mic"] == true,
      camera: false,
      active_speakers: caps["activeSpeakers"] == true
    }

  defp shell_native_caps(_caps, %{} = held), do: held
  defp shell_native_caps(_caps, _held), do: %{mic: false, camera: false, active_speakers: false}

  defp shell_meeting_toggle(%{assigns: %{shell_bar_native: %{mic: true}}} = socket, :mic) do
    push_event(socket, "toggle-mic", %{want: !socket.assigns.shell_bar_mic_on})
  end

  defp shell_meeting_toggle(%{assigns: %{shell_bar_native: %{}}} = socket, _media), do: socket

  defp shell_meeting_toggle(socket, :mic) do
    new_mic = !socket.assigns.shell_bar_mic_on
    camera = socket.assigns.shell_bar_camera_on

    socket = assign(socket, :shell_bar_mic_on, new_mic)

    if uid = socket.assigns[:current_user_id] do
      MeetingState.broadcast_media_state(uid, %{
        mic_enabled: new_mic,
        camera_enabled: camera
      })
    end

    push_event(socket, "toggle-mic", %{})
  end

  defp shell_meeting_toggle(socket, :camera) do
    new_camera = !socket.assigns.shell_bar_camera_on
    mic = socket.assigns.shell_bar_mic_on

    socket = assign(socket, :shell_bar_camera_on, new_camera)

    if uid = socket.assigns[:current_user_id] do
      MeetingState.broadcast_media_state(uid, %{
        mic_enabled: mic,
        camera_enabled: new_camera
      })
    end

    push_event(socket, "toggle-camera", %{})
  end

  # Initial badge count for the bottom-nav Tasks tab. Wraps Platform.Tasks
  # so the call site stays compact + we can swap in clear-on-visit logic
  # later without touching mount.
  defp compute_tasks_count(user_id) do
    Tasks.count_in_progress_for_user(user_id)
  rescue
    # Fail-open: a count error shouldn't block the shell from mounting.
    # Bottom-nav just renders 0 → badge hidden. Logged for observability.
    e ->
      require Logger
      Logger.warning("[ShellLive] tasks_count compute failed: #{inspect(e)}")
      0
  end

  # Unread count for the desktop sidebar Inbox badge. Fail-open like
  # compute_tasks_count — a count error renders 0 (badge hidden) rather than
  # blocking the shell mount. Anonymous/non-user mounts (nil id) are 0 too.
  #
  # Task 01a00066 stage 4: this is the reachability-aware count, not the raw
  # one — a count never includes something the viewer has no way to act on.
  # BOTH the mount assign and the `:inbox_count_refresh` recompute go through
  # here, so the first paint and the live badge can never disagree about what
  # is being counted. For an internal user it equals `Inbox.unread_count/1`.
  defp compute_inbox_count(user_id) when is_binary(user_id) do
    Inbox.reachable_unread_count(user_id)
  rescue
    e ->
      require Logger
      Logger.warning("[ShellLive] inbox_count compute failed: #{inspect(e)}")
      0
  end

  defp compute_inbox_count(_), do: 0

  # Task 01a01b29 stage 1. Chat-unread total for the sidebar Chat row.
  # Same fail-open posture as `compute_inbox_count/1`: a count error renders 0
  # rather than failing a shell mount. Takes the loaded user struct because
  # that is what `Chat.total_unread_for_viewer/1` accepts; since task 01a01f4c
  # the count itself needs only the id.
  #
  # Cost, stated so a reviewer does not have to go find it:
  # `Chat.unread_counts_for_user/1` is one `Repo.all` plus one `count` per
  # participant row (N+1). Acceptable at the coalesced rate this is called at
  # (see `queue_chat_unread_refresh/1`); collapsing it into one grouped
  # aggregate is a real follow-up and belongs inside that function, never in a
  # fork of it.
  defp compute_chat_unread(%{id: user_id} = user) when is_binary(user_id) do
    Chat.total_unread_for_viewer(user)
  rescue
    e ->
      Logger.warning("[ShellLive] chat_unread compute failed: #{inspect(e)}")
      0
  end

  defp compute_chat_unread(_), do: 0

  # `/chat` and `/chat/:space_slug` (both live_sessions declare exactly these)
  # are the only routes that mount `ChatLive`, which is the only caller of
  # `MessagesHooks.enter_space/3` and `enter_space_anchored/4`, which are the
  # only writers of the read watermark on entry.
  defp chat_surface?("/chat"), do: true
  defp chat_surface?("/chat/" <> _), do: true
  defp chat_surface?(_), do: false

  # Coalesce a burst of chat events into ONE recompute on the next mailbox
  # turn, and never increment in memory.
  #
  # THE DEFERRAL IS THE POINT. Do not "simplify" this into an inline
  # recompute. ShellLive's hooks attach at `on_mount`, so they run BEFORE
  # `ChatLive`'s `MessagesHooks` on the same `{:new_message, _}`, and
  # `MessagesHooks` calls `Chat.mark_space_read/2` for a message in the active
  # space. An inline recompute would read the watermark from before that write
  # and over-report by one for the whole time the viewer sits on `/chat`.
  # Sending ourselves a message guarantees the recompute runs after
  # `MessagesHooks` has finished, by process semantics rather than by luck.
  #
  # Recomputing (rather than a running +1) is also what makes this idempotent
  # under double delivery, which is a live possibility in this process:
  # `ChatLive` subscribes to overlapping topics in the same pid.
  #
  # Connected-only, same posture as `push_app_badge/1`. The `:track_path`
  # `handle_params` hook also runs on the DISCONNECTED (static) render, which
  # executes in the HTTP request process rather than a LiveView process, so
  # `send(self(), ...)` there would post to a mailbox that never runs
  # `handle_info` and then dies. The connected mount that follows queues it
  # properly.
  @doc """
  Queue one recompute of the icon rail's Chat-unread badge on the next mailbox
  turn. Public because a sibling hook in the SAME LiveView process
  (`PlatformWeb.ChatLive`'s "Mark all as read") moves read cursors outside the
  `{:new_message, _}` path this module already listens to, and the badge has to
  follow that write without waiting for a navigation.

  A no-op on a disconnected socket and while a refresh is already queued, so
  callers may call it freely.
  """
  @spec queue_chat_unread_refresh(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def queue_chat_unread_refresh(socket) do
    cond do
      not connected?(socket) -> socket
      socket.assigns[:chat_unread_refresh_queued] -> socket
      true -> queue_chat_unread_refresh!(socket)
    end
  end

  defp queue_chat_unread_refresh!(socket) do
    send(self(), :chat_unread_refresh)
    assign(socket, :chat_unread_refresh_queued, true)
  end

  # Task 01a00066 stage 3. One idempotent reconcile pass per mount. Same
  # rescue-and-log posture as compute_inbox_count/1: a reconcile failure must
  # never fail a mount — the badge simply renders the un-healed count.
  defp reconcile_inbox(user_id) when is_binary(user_id) do
    Inbox.reconcile_for_user(user_id)
    :ok
  rescue
    e ->
      require Logger
      Logger.warning("[ShellLive] inbox reconcile failed: #{inspect(e)}")
      :ok
  end

  defp reconcile_inbox(_), do: :ok

  # Task 019ffb7b stage 6. Mirror the already-computed `:inbox_unread_count`
  # onto the `AppBadge` JS hook (`assets/js/hooks/app_badge.js`), which paints
  # `navigator.setAppBadge` on the app icon of an installed window and a
  # `(3) ` document-title prefix in a plain tab.
  #
  # Server-pushed rather than client-polled: this module already recomputes
  # the count on every inbox event, so the hook needs neither a timer nor a
  # second PubSub subscription. There is exactly one counter in the system.
  #
  # `count` is the raw integer because `setAppBadge` takes a Number and the
  # platform formats large values itself. `label` is `IconRail.badge_text/1`
  # — the same "9+" cap the Inbox badge renders, reused rather than
  # reimplemented, so the two markers can never show different numbers.
  # Both are sent in one event so the client never has to derive one from
  # the other.
  #
  # Connected-only: `push_event/3` on a disconnected mount has no client to
  # deliver to, and the connected mount that follows pushes the same value.
  defp push_app_badge(socket) do
    if connected?(socket) do
      count = socket.assigns[:inbox_unread_count] || 0
      push_event(socket, "app_badge", %{count: count, label: IconRail.badge_text(count)})
    else
      socket
    end
  end
end
