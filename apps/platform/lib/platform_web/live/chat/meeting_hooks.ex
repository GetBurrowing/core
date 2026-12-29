defmodule PlatformWeb.ChatLive.MeetingHooks do
  @moduledoc """
  Lifecycle hook for the Meeting feature in `PlatformWeb.ChatLive`.

  See ADR 0035. This module owns the LIVE meeting path that uses
  `MeetingClient` (client-side LiveKit) + `MeetingState` broadcasts.

  ## Historical context

  ChatLive briefly hosted two parallel meeting UIs — `@in_meeting` (this
  one, the live path) and `@meeting_active` (an earlier DB-participant
  model that was never fully wired up and whose broadcast path had no
  real-world trigger). The dead path is gone — this module is the
  single source of truth.

  ## Assigns owned

    * `:in_meeting` — user is actively in the LiveKit room
    * `:meetings_enabled` — feature flag from `Platform.Meetings.enabled?/0`
    * `:mic_enabled`, `:camera_enabled`, `:screen_share_enabled` — local
      media state mirrored from the MeetingClient JS hook
    * `:meeting_counts` — sidebar badges (space_id → participant count)
    * `:quickmeet_meeting_id` / `:quickmeet_meeting` — the joined
      meeting, set on a successful quickmeet join and cleared on leave.
      Before task 01a05b14 stage 6 this module assigned NO meeting id at
      all, which is why the quickmeet panel could not render a rail: not
      because the markup was missing, but because there was nothing to
      read it from.
    * `:agent_activity` — `%Platform.Meetings.AgentActivity{}`, hydrated
      at join and folded from `{:agent_activity, …}` on the meeting
      shell topic
    * `:agents_by_id`, `:meeting_candidates`,
      `:meeting_candidates_closed`, `:meeting_candidate_events`,
      `:candidate_error` — the rail's People and Canvas panes
    * `:active_meeting_tab`, `:quickmeet_rail_open` — rail tab and the
      `<lg` sheet's open state

  ## Events

    * `"meeting_join"` — ensure DB room, generate token, push_event to
      `MeetingClient` JS hook, broadcast via `MeetingState`
    * `"meeting_leave"` — broadcast via `MeetingState`, reset media
      state, push_event `"leave-meeting"` to the JS hook
    * `"meeting_left"` — from `meeting_client.js` on
      `RoomEvent.Disconnected` (same effect as `meeting_leave` but
      without the push_event)
    * `"meeting_toggle_mic"` / `"meeting_toggle_camera"` /
      `"meeting_toggle_screen_share"` — flip local state and push to JS
    * `"meeting_screen_share_state"` — from `MeetingShareButton` JS hook;
      mirrors the post-toggle screen-share enabled-state back to the
      server WITHOUT pushing another browser event (the hook ran the
      LiveKit work itself inside the click handler to keep the user-
      activation flag alive for `getDisplayMedia`).

  ## Info handled

    * `{:meeting_presence_update, %{space_id, active, count}}` — update
      sidebar count map
    * `{:meeting_presence_summary, %{space_id}}` — refresh full
      `meeting_counts` from DB

  ## Usage

      # In ChatLive.mount/3, when connected?(socket):
      socket = PlatformWeb.ChatLive.MeetingHooks.attach(socket, all_space_ids)

      # In ChatLive.terminate/2:
      PlatformWeb.ChatLive.MeetingHooks.on_terminate(socket)
  """

  require Logger

  import Phoenix.Component, only: [assign: 3, assign_new: 3, update: 3]

  import Phoenix.LiveView,
    only: [
      attach_hook: 4,
      detach_hook: 3,
      push_event: 3,
      put_flash: 3,
      connected?: 1,
      get_connect_params: 1,
      push_patch: 2
    ]

  alias Platform.Accounts
  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.SpaceAccess
  alias Platform.Meetings
  alias Platform.Meetings.AgentActivity
  alias Platform.Meetings.DeviceTranscription
  alias Platform.Meetings.DmCall
  alias Platform.Meetings.PubSub, as: MeetingsPubSub
  alias Platform.Meetings.Room
  alias Platform.Meetings.ServiceState
  alias Platform.Meetings.State, as: MeetingState
  alias PlatformWeb.Components.Meetings.CallShell
  alias PlatformWeb.Components.Meetings.CandidateRail
  alias PlatformWeb.ChatLive.MeetingHumanInvite
  alias PlatformWeb.ChatLive.TranscriberMarkersHook
  alias PlatformWeb.SpaceTopics

  @human_invite_events MeetingHumanInvite.events()

  @doc """
  Attach Meeting handlers. Call from `ChatLive.mount/3`.

  If `space_ids` is non-empty, subscribes to per-space presence topics
  for the sidebar badges and eagerly loads the current counts.
  """
  @spec attach(Phoenix.LiveView.Socket.t(), [binary()]) :: Phoenix.LiveView.Socket.t()
  def attach(socket, space_ids \\ []) do
    socket =
      socket
      |> assign(:in_meeting, false)
      # Task 01a2ba9f stage 1: whether the in-chat call view (phone overlay,
      # desktop rail) is up. Server-held so the banner, a reload and a
      # history entry all agree with what is on screen. See `set_call_view/2`.
      |> assign(:call_view_open, false)
      |> assign(:call_name, nil)
      # A call the person holds in ANOTHER space (`call_elsewhere/2`): hides
      # this chat's Call, as `:in_meeting` does. See `assign_call_elsewhere/1`.
      |> assign(:call_elsewhere, false)
      |> assign(:call_elsewhere_held, nil)
      # The call the person held when this view mounted: the Room its
      # meeting client adopts, so a later `meeting_left` knows its own call
      # even if the person has moved to another since. See `left_own_call/2`.
      |> assign(:mounted_call_space_id, held_call_space_id(socket.assigns[:user_id]))
      |> assign(:meetings_enabled, Meetings.enabled?())
      |> assign(:mic_enabled, true)
      |> assign(:camera_enabled, true)
      # Task 01a08d5a stage 3: the two literal seeds above are the
      # FIRST-JOIN defaults, and this overlay is what keeps a committed
      # mute alive across a socket drop. See `seed_media_intent/1`.
      |> seed_media_intent()
      |> assign_native_call_defaults()
      |> assign_screen_share(false)
      |> assign(:meeting_counts, %{})
      |> assign(:meeting_participants, [])
      # `assign_new`, not `assign`: on `/meetings` this runs AFTER
      # `MeetingLive.mount` has already built both from the roster, and a
      # plain assign here blanked the People tab on first render.
      |> assign_new(:invite_rows, fn -> [] end)
      |> assign_new(:invitable_agents, fn -> [] end)
      |> assign_call_shell_defaults()
      # Task 01a0d4fe stage 5: BEFORE the two hooks below, which halt the
      # events they own (the mic toggle among them). See the module.
      |> TranscriberMarkersHook.attach()
      |> attach_hook(:meeting_events, :handle_event, &handle_event/3)
      |> attach_hook(:meeting_info, :handle_info, &handle_info/2)
      # Task 01a223a2 stage 4: the fallback notices.
      |> PlatformWeb.ChatLive.MeetingServiceHooks.attach()

    socket = assign(socket, :meeting_reconnect?, reconnect_mount?(socket))

    # V3 fix (task 019ee06b): subscribe ChatLive's MeetingHooks to its own
    # user's `meeting:state:{user_id}` topic so bar-side toggles (which
    # broadcast `:meeting_media_state` here) update the chat-side
    # `:mic_enabled` / `:camera_enabled` assigns. Without this, only
    # ShellLive subscribed — ChatLive kept its initial defaults and the
    # next in-chat toggle click flipped against stale state (resulting in
    # the bar going dark, then bouncing back on the next bar tap).
    socket =
      if connected?(socket) do
        case socket.assigns[:user_id] do
          uid when is_binary(uid) -> MeetingState.subscribe(uid)
          _ -> :ok
        end

        socket
      else
        socket
      end

    if connected?(socket) and space_ids != [] do
      Enum.each(space_ids, &MeetingsPubSub.subscribe_presence/1)
      MeetingsPubSub.subscribe_presence_summary()

      assign(socket, :meeting_counts, Meetings.active_meeting_counts(space_ids))
    else
      socket
    end
  end

  defp held_call_space_id(user_id) do
    case MeetingState.get_for_user(user_id) do
      %{space_id: id} when is_binary(id) -> id
      _ -> nil
    end
  end

  # A reconnect mount is one LiveView has re-established after a transient
  # socket drop (a 1006 close). LiveView increments the `_mounts` connect
  # param on every reconnect, so `> 0` distinguishes a reconnect from a
  # fresh first mount. A first mount (`_mounts == 0` or absent, or a
  # disconnected/static render) must still require the explicit Join
  # button — only a reconnect auto-restores the user into the live meeting.
  defp reconnect_mount?(socket) do
    connected?(socket) and
      case get_connect_params(socket) do
        %{"_mounts" => mounts} when is_integer(mounts) -> mounts > 0
        _ -> false
      end
  end

  # Task 01a08d5a stage 3: committed mic/camera intent survives a remount.
  #
  # THE DEFECT. A LiveView socket drop (a 1006 close) tears the LV process
  # down; the reconnect mount runs `attach/2` again, which re-seeded
  # `:mic_enabled` / `:camera_enabled` to the literal `true`. The
  # `#meeting-client` dataset rendered from those assigns is what the JS
  # hook reads — on `reconnected()` / `_adoptRoom` to re-engage tracks,
  # and in `_join` when `maybe_restore_on_reconnect/2` re-pushes
  # `join-meeting` — so a mic the user had muted came back LIVE. The
  # reviewer's control (dataset held "false", direct `_join`: audio pubs
  # 0) showed the JS honours the dataset; the dataset was the thing that
  # did not survive the mount.
  #
  # THE SOURCE OF TRUTH. `Platform.Meetings.State` already keeps one ETS
  # row per user for exactly this lifetime — written by `do_join/1` via
  # `broadcast_joined/5`, deleted by `broadcast_left/1`, read by
  # `ShellLive` to hydrate the mini-bar on a fresh mount. Every producer
  # of a committed toggle (`toggle_mic/1`, `toggle_camera/1`, the shell
  # bar's `shell_meeting_toggle/2`) already funnels through
  # `broadcast_media_state/2`, which now also caches the pair onto that
  # row. So the overlay below is a lock-free ETS read with no new
  # storage, no new handshake, and it converges every producer.
  #
  # WHY NOT the alternatives:
  #   * Reading the client dataset after the mount — that IS the value
  #     being clobbered; the server renders the dataset, not the client.
  #   * A client push of intent before the restore join — the restore
  #     `do_join` runs inside `handle_params` on the mount, before any
  #     hook `pushEvent` can land (the hook mounts after first render),
  #     and the reviewer showed the dataset must be right BEFORE `_join`.
  #   * The LiveKit participant's published state — Burrow keeps no
  #     server-side mirror of track mute state; `media_states` pushes are
  #     the viewer's observation of OTHER participants and are never
  #     persisted (see `apply_media_states/2`).
  #   * Widening `maybe_restore_on_reconnect/2` only — the enable-only
  #     `_reconcileLocalMedia` runs on `reconnected()` too, with no
  #     restore join at all (the reviewer's socket-drop case), so the
  #     seed has to be right at `attach/2`, not at the join.
  #
  # FIRST-JOIN DEFAULTS ARE UNCHANGED: a user with no meeting in progress
  # has no row, `media_intent/1` is nil, and the literal seeds stand.
  # `reset_meeting_state/1` still re-seeds `true` when a meeting genuinely
  # ends — and `broadcast_left/1` deletes the row on that path, so the
  # next join starts clean. This overlay is deliberately not gated on
  # `reconnect_mount?/1`: a `live_navigate` remount (`_mounts == 0`)
  # adopts the surviving Room through the same dataset-reading path and
  # must not un-mute either; the row's existence is the gate.
  #
  # A pair committed BEFORE the space's live call started belongs to an
  # earlier call whose row outlived it (a dm_call ended by the sweep or the
  # webhook, with no `meeting_leave` from this socket), so it is skipped.
  defp seed_media_intent(socket) do
    user_id = socket.assigns[:user_id]

    case MeetingState.media_intent(user_id) do
      %{mic_enabled: mic, camera_enabled: camera} ->
        if intent_predates_live_call?(user_id) do
          socket
        else
          socket
          |> assign(:mic_enabled, mic)
          |> assign(:camera_enabled, camera)
          |> assign(:media_intent_seeded_at, MeetingState.media_intent_at(user_id))
        end

      nil ->
        socket
    end
  end

  # The JOIN-time half of the check above (task 01a28136 stage 4). At mount
  # there may be no live call yet: the sweep ended the old one, and the person
  # whose row is stale is about to start the next one themselves. So a pair
  # this socket only SEEDED from the row (never toggled here) is dropped back
  # to the first-join defaults when the call being joined started after that
  # pair was committed, which a call this join just created always did. A
  # mute made in this socket (the lobby, or the same call) cleared the marker
  # and stands.
  defp drop_stale_seeded_intent(socket, %{started_at: %DateTime{} = started}) do
    case socket.assigns[:media_intent_seeded_at] do
      %DateTime{} = at ->
        if DateTime.compare(at, started) == :lt do
          socket
          |> assign(:mic_enabled, true)
          |> assign(:camera_enabled, true)
          |> assign(:media_intent_seeded_at, nil)
        else
          socket
        end

      _ ->
        socket
    end
  end

  defp drop_stale_seeded_intent(socket, _call), do: socket

  defp intent_predates_live_call?(user_id) do
    with %DateTime{} = at <- MeetingState.media_intent_at(user_id),
         %{space_id: space_id} when is_binary(space_id) <- MeetingState.get_for_user(user_id),
         %{started_at: %DateTime{} = started} <- live_call_for_space(space_id) do
      DateTime.compare(at, started) == :lt
    else
      _ -> false
    end
  end

  defp live_call_for_space(space_id) do
    Meetings.get_live_meeting_for_space(space_id) ||
      Meetings.get_live_dm_call_for_space(space_id)
  end

  # Guest twin. A guest has no user_id and no row; the pair is cached
  # under a hash of the invite token (`MeetingState.guest_intent_key/1`)
  # that `MeetingLive`'s guest mount assigns as `:guest_intent_key`
  # before `attach_guest/1` runs. A pre-provisioned-name token lands the
  # reconnect mount straight back in `:in_meeting` with a fresh
  # `join-meeting`, so the same dataset window exists for guests.
  defp seed_guest_media_intent(socket) do
    case MeetingState.guest_media_intent(socket.assigns[:guest_intent_key]) do
      %{mic_enabled: mic, camera_enabled: camera} ->
        socket
        |> assign(:mic_enabled, mic)
        |> assign(:camera_enabled, camera)

      nil ->
        socket
    end
  end

  # Guest toggles do not broadcast (no per-user topic); persist the pair
  # directly so `seed_guest_media_intent/1` finds it on the next mount.
  defp persist_guest_media_intent(socket) do
    MeetingState.put_guest_media_intent(socket.assigns[:guest_intent_key], %{
      mic_enabled: socket.assigns.mic_enabled,
      camera_enabled: socket.assigns.camera_enabled
    })

    socket
  end

  defp clear_guest_media_intent(socket) do
    MeetingState.clear_guest_media_intent(socket.assigns[:guest_intent_key])
    socket
  end

  @doc """
  Attach a guest-flavored variant of the meeting event hook for the
  guest ingress path in `PlatformWeb.MeetingLive` (task 019f498d
  stage 3).

  The guest surface has `:user_id = nil` (no authenticated account).
  Calling the standard `attach/2` would install `handle_event/3`
  clauses whose leave paths call `MeetingState.broadcast_left/1` and
  `stamp_local_left/1` — both of which crash on a nil user_id
  (`broadcast_left/1` is `is_binary`-guarded; `stamp_local_left/1`
  requires a durable participant row to stamp). This variant installs
  the same media-toggle + screen-share + leave surface but skips the
  user_id-dependent side effects when `:user_id` is nil.

  Seeds the same media-state assigns `attach/2` seeds so the top-bar
  controls render with sane defaults — with `:in_meeting` deliberately
  `false` here; MeetingLive's guest mount flips it to `true` after the
  `join-meeting` push_event lands. Does NOT subscribe to
  `MeetingState.topic(user_id)` (there is no user_id), does NOT prime
  `:meeting_counts` from durable membership (the guest surface has no
  sidebar count map to feed), and does NOT install the `:meeting_info`
  handler (guest LV owns its own presence/canvas handlers via
  MeetingLive's `handle_info/2`).
  """
  @spec attach_guest(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def attach_guest(socket) do
    socket
    |> assign(:in_meeting, false)
    |> assign(:meetings_enabled, Meetings.enabled?())
    # `assign_new`, NOT `assign` (task 01a07410 / FE-17 stage 4). This
    # runs twice on the guest surface: once at mount, and again from
    # `enter_meeting_as_guest/3` on the `:name_entry -> :in_meeting`
    # transition. The lobby's mic and camera toggles write these two
    # assigns while the guest is still in `:name_entry`; a plain `assign`
    # here reset both to `true` on the transition, so a guest who muted in
    # the lobby entered the room live. First seed is `true` (the pre-lobby
    # default); every later pass keeps whatever the toggles chose.
    |> assign_new(:mic_enabled, fn -> true end)
    |> assign_new(:camera_enabled, fn -> true end)
    # Task 01a08d5a stage 3 — a reconnect MOUNT is a fresh socket, so
    # `assign_new` seeds `true` again there; the ETS overlay restores the
    # committed pair. See `seed_media_intent/1` for the reasoning.
    |> seed_guest_media_intent()
    |> assign_native_call_defaults()
    |> assign_screen_share(false)
    |> assign(:meeting_counts, %{})
    |> assign(:meeting_participants, [])
    |> assign_new(:invite_rows, fn -> [] end)
    |> assign_new(:invitable_agents, fn -> [] end)
    |> assign_call_shell_defaults()
    # Idempotent hook install: the guest surface calls attach_guest/1
    # once at mount (`:name_entry` state seeds the shell tree) and again
    # on the `:name_entry → :in_meeting` transition (submit_name event).
    # `attach_hook/4` raises on duplicate id; detach first so both
    # entry points are safe to call.
    |> detach_hook(:meeting_events, :handle_event)
    # Task 01a0d4fe stage 5: re-attached ahead of `:meeting_events` on every
    # pass, for the same halt-order reason as in `attach/2`.
    |> TranscriberMarkersHook.attach()
    |> attach_hook(:meeting_events, :handle_event, &handle_guest_event/3)
    |> PlatformWeb.ChatLive.MeetingServiceHooks.assign_defaults()
  end

  @doc """
  Release the three meetings-family topics the guest surface subscribed on
  entry (task `01a02c4e` stage 4), and clear the record.

  ## Which defect this closes, and which it does NOT

  Stage 1 MEASURED the `:guest_meeting` route and found it holds **zero**
  `chat:space:<id>` registrations — `ChatPubSub` is called exactly once in
  `meeting_live.ex`, from the `handle_params/3` `:show` body the guest never
  reaches (the guest mount clause seeds `:state` and the `:state`-guarded
  no-op returns first). So no `chat:space` hold was invented here to match
  the originating ticket's prose. Route B's real leak is the MEETINGS family
  taken by `MeetingLive.enter_guest_topics/2`:
  `MeetingsPubSub.subscribe_presence/1`, `subscribe_meeting/1` and
  `subscribe_room/1` — all three of which already ship a matching
  `unsubscribe_*`, so this needs no new PubSub API.

  ## Why release matters even though process death would clean up

  Two reasons, and only the second is about leaving:

    * **Re-entry.** `"submit_name"` re-enters `enter_meeting_as_guest/3`, so
      a guest who submits a name while already `:in_meeting` would subscribe
      a SECOND time on a live subscription. `Phoenix.PubSub` runs its
      registry `keys: :duplicate` and `subscribe/3` is a bare
      `Registry.register/3`, so that is a genuine duplicate registration and
      a doubled delivery — not an idempotent no-op.
    * **Explicit leave.** The guest's Leave button and the JS
      `RoomEvent.Disconnected` echo both land in `handle_guest_event/3`
      below, and the LiveView keeps running afterwards. Without this the
      process stays subscribed to a meeting it has left.

  Idempotent: `Phoenix.PubSub.unsubscribe/2` is `Registry.unregister/2`,
  which is `:ok` on a topic the pid never held. Safe on a socket that never
  entered (no `:guest_topic_subs`), which is why the fallthrough clause is a
  plain passthrough.
  """
  @spec release_guest_topics(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def release_guest_topics(socket) do
    case socket.assigns[:guest_topic_subs] do
      %{space_id: space_id, meeting_id: meeting_id} ->
        room_id = socket.assigns[:subscribed_room_id]

        if is_binary(space_id), do: MeetingsPubSub.unsubscribe_presence(space_id)
        if is_binary(meeting_id), do: MeetingsPubSub.unsubscribe_meeting(meeting_id)
        if is_binary(room_id), do: MeetingsPubSub.unsubscribe_room(room_id)

        socket
        |> assign(:guest_topic_subs, nil)
        |> assign(:subscribed_room_id, nil)

      _ ->
        socket
    end
  end

  @doc """
  The reconnect mount's one-shot flag. Call from the host LiveView once the
  active space is established (`ChatLive.handle_params/3`).

  A reconnect mount ALONE never restores the call (task 01a2bd9f stage 3,
  Moore's item 1). It used to: any reconnected page with an open participant
  row re-joined, so a computer that merely had the call's space open took the
  call back from the phone or another tab after a sleep or a network loss.
  The restore after a socket reconnect is now the tab's own report: the
  `meeting_return` island re-sends `call_tab_held` (this tab's
  sessionStorage marker) from the call client's `reconnected()`, and
  `restore_tab/2` restores only on that (`tab_holds_call?/3`). The page's
  own iOS app plugin re-sends `native_call_live` the same way.

  This consumes `:meeting_reconnect?` so a later `handle_params` (a space
  switch) never reads it as a reconnect.
  """
  @spec maybe_restore_on_reconnect(Phoenix.LiveView.Socket.t(), map() | nil) ::
          Phoenix.LiveView.Socket.t()
  def maybe_restore_on_reconnect(socket, space)

  def maybe_restore_on_reconnect(socket, %{id: _space_id} = _space) do
    if socket.assigns[:meeting_reconnect?] == true,
      do: assign(socket, :meeting_reconnect?, false),
      else: socket
  end

  def maybe_restore_on_reconnect(socket, _space), do: socket

  # ── Coming back to a held call (task 01a2bd9f stage 1) ─────────────────
  #
  # A page that was reloaded, discarded while another app was in front, or
  # mounted fresh after the server restarted showed Join while the person
  # was still in the call. The `meeting_return` island
  # (assets/js/lib/meeting_return.js) tells the server when the call is
  # provably THIS page's, and only then is it restored (Moore's must 1:
  # opening a page never takes the call from another device or tab):
  #
  # A RELOAD usually does not restore (task 01a2bd9f stage 3, Moore's
  # CHECK): its `pagehide` disconnects the Room, LiveKit reports the person
  # gone, and `Meetings.release_call_state/2` clears their call state before
  # the new page is up, so the marker finds no row and the page shows Join.
  # Only a page back before that leave lands restores. A page the phone
  # discarded closes no Room and restores from the call state. After a server
  # restart the call state is gone (it lives in memory) and LiveKit sends no
  # new `participant_joined`, so the open participant row's recorded holder
  # answers instead (`Meetings.call_holder/2`, Moore's round 2 must 1).
  #
  #   * `call_tab_held {room_name}`: this browser tab's own sessionStorage
  #     marker, written when its Room connected. `tab_holds_call?/3`.
  #   * `native_call_live {meeting_id, mic, camera}`: this page's own iOS app
  #     plugin reports a live call. `native_call_holds?/3`.
  #
  # Anything else (another device, another tab, a plain visit) needs a tap.
  # ChatLive's events are handled here; MeetingLive has its own clauses
  # (its join starts a scheduled meeting first).

  @doc """
  Whether `call_tab_held`'s `room_name` (this tab's marker) restores the call
  in `space_id` for `user_id`: the room is that space's, a browser tab holds
  that call (`Meetings.call_holder/2` is `:web`: the call state, or after a
  server restart the open participant row's recorded holder), and the user
  still has an active participant row there. The phone's call (`:native`)
  and another space's call are never restored from a tab. No open row, no
  restore: the call was left.
  """
  @spec tab_holds_call?(binary() | nil, binary() | nil, term()) :: boolean()
  def tab_holds_call?(user_id, space_id, room_name)
      when is_binary(user_id) and is_binary(space_id) and is_binary(room_name) do
    Meetings.space_id_for_room_name(room_name) == space_id and
      Meetings.call_holder(space_id, user_id) == :web and
      not is_nil(Meetings.active_participant_for_user_in_space(space_id, user_id))
  end

  def tab_holds_call?(_user_id, _space_id, _room_name), do: false

  @doc """
  Whether `native_call_live`'s `meeting_id` (this page's own plugin reports a
  live call) restores the call in `space_id` for `user_id`: it names the
  space's live meeting or DM call, the join gate admits the user, they hold
  a call in this space (`Meetings.call_holder/2`, native or web, so a server
  restart that wiped the call state still restores), and they still have an
  active participant row there.
  """
  @spec native_call_holds?(binary() | nil, binary() | nil, term()) :: boolean()
  def native_call_holds?(user_id, space_id, meeting_id)
      when is_binary(user_id) and is_binary(space_id) and is_binary(meeting_id) do
    call =
      Meetings.get_live_meeting_for_space(space_id) ||
        Meetings.get_live_dm_call_for_space(space_id)

    match?(%{id: ^meeting_id}, call) and Meetings.join_permitted?(space_id, user_id) and
      Meetings.call_holder(space_id, user_id) in [:native, :web] and
      not is_nil(Meetings.active_participant_for_user_in_space(space_id, user_id))
  end

  def native_call_holds?(_user_id, _space_id, _meeting_id), do: false

  @doc """
  The microphone and camera a restore enters the call with (Moore's must 3):
  the last CONFIRMED state, never an unmute. The plugin's reported booleans
  win; otherwise the pair committed on the call state row
  (`seed_media_intent/1`) stands; with neither, both are off rather than the
  first-join defaults. The choice is final for this join: the stale-intent
  reset in `do_join/1` does not apply to it.
  """
  @spec restore_media(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def restore_media(socket, params) do
    params = if is_map(params), do: params, else: %{}
    seeded? = not is_nil(socket.assigns[:media_intent_seeded_at])

    socket
    |> assign(:mic_enabled, confirmed(params["mic"], socket.assigns[:mic_enabled], seeded?))
    |> assign(
      :camera_enabled,
      confirmed(params["camera"], socket.assigns[:camera_enabled], seeded?)
    )
    |> assign(:media_intent_seeded_at, nil)
  end

  defp confirmed(reported, _current, _seeded?) when is_boolean(reported), do: reported
  defp confirmed(_reported, current, true) when is_boolean(current), do: current
  defp confirmed(_reported, _current, _seeded?), do: false

  @doc """
  ChatLive's `call_tab_held {room_name}`: restore the call when this tab's
  marker holds it (`tab_holds_call?/3`), on a fresh mount and after a socket
  reconnect alike (the island sends it from both). Public for the unit tests
  that drive a reconnect without a LiveView.
  """
  @spec restore_tab(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def restore_tab(socket, params) do
    params = if is_map(params), do: params, else: %{}

    socket
    |> restore_if_held(&tab_holds_call?(&1, &2, params["room_name"]), params, &join/1)
    |> keep_tab_report(params)
  end

  @doc """
  `call_tab_held`'s reply: whether this page holds the call now. The island
  clears a marker the server refused on a page with no Room of its own.
  """
  @spec tab_reply(Phoenix.LiveView.Socket.t()) :: %{held: boolean()}
  def tab_reply(socket), do: %{held: socket.assigns[:in_meeting] == true}

  @doc """
  Keep a `call_tab_held` report that did not restore, as `:held_tab_report`
  (task 01a2bd9f, Moore's review of stage 3 item 2). The tab sends it once,
  on mount or after a reconnect; when it lands before LiveKit's
  `participant_joined` has restored the call state there is no row yet and
  it is refused. The restore's `{:call_state_restored, _}` then re-runs the
  kept report (ChatLive here, MeetingLive in its own clause), and the same
  checks decide again. A join clears it (`attempt_join/1`).

  Only a page that still has its own Room keeps one (`has_room: true`, Moore's
  round 2 must 2). A page without one (a reload, which usually lands on
  Join) is refused for good: the island clears its marker on the refusal
  (`held: false` in the reply), so a marker left behind by a reload can never
  take the call the person later joins on another computer. A page in the
  call, or a report with no room name, keeps none either.
  """
  @spec keep_tab_report(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def keep_tab_report(socket, params) do
    report =
      if socket.assigns[:in_meeting] != true and is_map(params) and
           is_binary(params["room_name"]) and params["has_room"] == true,
         do: params

    assign(socket, :held_tab_report, report)
  end

  @doc """
  `join/1` for a restore on the page's own plugin report (`native_call_live`):
  the phone still holds that call, so a native-marked call state row stays
  native when the web join rewrites it (task 01a2bd9f stage 3, Moore's item
  1). Without this, the next reconnect of any tab read the phone's call as a
  web row. A web row stays web.
  """
  @spec join_keeping_native(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def join_keeping_native(socket) do
    space = socket.assigns[:active_space]

    native? =
      is_map(space) and Meetings.call_holder(space.id, socket.assigns[:user_id]) == :native

    socket
    |> assign(:join_keeps_native, native?)
    |> join()
    |> assign(:join_keeps_native, false)
  end

  # Throttled `join/1`, not the remount's `do_join/1`: these are client
  # pushes, and a page that keeps sending them must not mint without limit.
  defp restore_if_held(socket, held?, params, join) do
    space = socket.assigns[:active_space]
    user_id = socket.assigns[:user_id]

    cond do
      socket.assigns[:in_meeting] == true -> socket
      not is_binary(user_id) or is_nil(space) -> socket
      held?.(user_id, space.id) -> socket |> restore_media(params) |> join.()
      true -> socket
    end
  end

  @doc """
  Clean up on LV termination.

  Task 019e4b3e stage 2: a LiveView process dying does NOT mean the user
  left the meeting. Phoenix tears the LV process down on a transient socket
  drop (a 1006 close), and the LiveKit room is now kept alive across that
  reconnect (stage 1). Broadcasting "left" here would evict a participant
  who is merely reconnecting — the exact "I'm not in the participant list"
  symptom for the reconnect case.

  The authoritative leave signal is the LiveKit `participant_left` webhook
  (wired in 8251a49) as a backup, plus the EXPLICIT `meeting_leave` /
  `meeting_left` event handlers which now STAMP `left_at` on the durable
  participant row server-side (v4 case-2 fix, see `stamp_local_left/1`) and
  broadcast "left". `on_terminate/1` does NEITHER — it must not stamp
  `left_at` (that would evict a merely-reconnecting participant) and must
  not broadcast. It is intentionally a no-op for the meeting path; only an
  explicit, user-initiated leave decrements the roster.
  """
  @spec on_terminate(Phoenix.LiveView.Socket.t()) :: :ok
  def on_terminate(_socket), do: :ok

  @doc """
  Programmatically trigger a meeting join from outside the hook's own
  `handle_event/3` path (e.g. an auto-join `handle_info/2` in
  `PlatformWeb.MeetingLive`). Mirrors the `"meeting_join"` event handler
  byte-for-byte — both call into this so the LiveKit lifecycle (token
  mint, JS-hook push_event, `MeetingState` broadcast) stays in one
  place.

  Returns the new socket.

  Goes through the per-socket write throttle (see "Write throttle" below), so
  every explicit join shares one window with `meeting_rejoin_token`. That
  throttle is a backstop for a runaway client, not a per-user limit. The
  remount restore (`maybe_restore_on_reconnect/2` -> `do_join/1`) is exempt: it
  runs once per mount against a fresh, empty window, so a check there could
  never fire. A throttled
  join returns the socket with a flash and changes nothing else. A caller that
  does something before joining (the lobby clearing itself, starting the
  meeting) must ask `join_throttled?/1` first, so a throttled press leaves
  everything as it was.
  """
  @join_throttled_message "Too many join attempts. Try again in a minute."

  @spec join(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def join(socket) do
    if join_throttled?(socket) do
      Logger.debug("[MeetingHooks] meeting_join throttled")
      put_flash(socket, :error, @join_throttled_message)
    else
      case attempt_join(socket) do
        {:refused, socket} ->
          socket

        # Counted whether or not the join succeeded: a join that wrote and then
        # failed to mint is still a write.
        #
        # `write_throttle/1` can still say `:throttled`: `join_throttled?/1`
        # and the gate inside `join_for_user` are two reads, so an invite that
        # lands between them lets a join through a full window. The join has
        # already happened, so the socket is kept as it is (no slot taken, no
        # crash).
        {:attempted, socket} ->
          case write_throttle(socket) do
            {:ok, socket} -> socket
            {:error, :throttled} -> socket
          end
      end
    end
  end

  @doc """
  Would `join/1` be refused by the write throttle right now? Read-only: takes
  no slot and writes nothing. True only when the window is full AND the join
  would otherwise be permitted, so a caller the join gate refuses still gets
  the gate's own answer.
  """
  @spec join_throttled?(Phoenix.LiveView.Socket.t()) :: boolean()
  def join_throttled?(socket),
    do: write_window_full?(socket) and join_permitted_now?(socket)

  @doc "The flash a throttled join shows."
  @spec join_throttled_message() :: String.t()
  def join_throttled_message, do: @join_throttled_message

  @doc """
  A fresh LiveKit token for a signed-in member who is already in the call,
  for the client's rejoin after a network drop (`"meeting_rejoin_token"`).

  It is the SAME gate and the same room/identity as `join/1`:
  `Meetings.join_for_user/3` re-runs the join gate (an external user needs a
  live invite, so a revoked one is refused) and mints for `user:<id>` in the
  space's room. On top of that it refuses a socket that is not in the call,
  and a member whose chat-space row is gone (removed): `join_for_user/3`
  would quietly re-seat them, which a rejoin must never do.

  Returns `{result, socket}`: `result` is `{:ok, %{token: _, url: _}}` or
  `{:error, reason}`, and `socket` carries the updated write window. This is
  the function the `meeting_rejoin_token` handler calls; the throttle lives
  here, between the read-only gate and the write.
  """
  @spec rejoin_token(Phoenix.LiveView.Socket.t(), map()) ::
          {{:ok, %{token: String.t(), url: String.t() | nil, room_name: String.t() | nil}}
           | {:error, atom()}, Phoenix.LiveView.Socket.t()}
  def rejoin_token(socket, params \\ %{}) do
    with {:ok, space_id} <- rejoin_gate(socket, params),
         {:ok, socket} <- write_throttle(socket) do
      {rejoin_mint(socket, space_id), socket}
    else
      {:error, reason} -> {{:error, reason}, socket}
    end
  end

  # The read-only half of a member rejoin: no write, no broadcast. Throttling
  # runs between this and `rejoin_mint/2`, so a refused caller always gets the
  # real refusal and never spends a throttle slot. Slot taken as soon as this
  # passes, whether or not the mint then succeeds.
  defp rejoin_gate(socket, params) do
    # The space the call was JOINED in, never `:active_space`: that moves
    # when the user navigates inside the same LiveView, and a token minted
    # for wherever they are now would seat and activate the wrong room.
    with {:ok, space_id, same_call?} <- held_space(socket, params),
         :ok <- member_in_call_or_gate(socket, space_id, same_call?) do
      {:ok, space_id}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :rejoin_refused}
    end
  end

  # The write half: `join_for_user/3` upserts the participant and broadcasts.
  # `rejoin_gate/2` has already refused unless `is_binary(user_id)`.
  defp rejoin_mint(socket, space_id) do
    case Meetings.join_for_user(
           space_id,
           socket.assigns[:user_id],
           resolve_display_name(socket)
         ) do
      {:ok, %{token: token, room: room}} ->
        {:ok, %{token: token, url: Meetings.livekit_url(), room_name: room.livekit_room_name}}

      {:error, reason} ->
        {:error, reason}

      _ ->
        {:error, :rejoin_refused}
    end
  end

  # The space of the call the client holds, and whether this socket is in THAT
  # call. While the socket is in a call, `:call_space_id` (server-recorded by
  # `do_join/1`) names it. A room name the client sends that differs from it is
  # NOT evidence of a revoke (a remount's restore join can land in the URL's
  # space while the client still holds another room), so the held room is
  # mapped back to its space and gated on its own merits; the socket is then
  # not in that call (`same_call?` false) and nothing is minted for either
  # space. After a remount `:call_space_id` is gone and `:active_space` is the
  # URL's space, which says nothing about the call, so the held room name is
  # mapped by the server. The client never supplies a space id, and a name
  # that maps to no space is refused.
  defp held_space(socket, params) do
    room_name = if is_map(params), do: params["room_name"], else: nil

    case socket.assigns[:call_space_id] do
      space_id when is_binary(space_id) ->
        if is_nil(room_name) or room_name == Meetings.room_name_for_space(space_id),
          do: {:ok, space_id, true},
          else: map_held_room(room_name)

      _ when not is_nil(room_name) ->
        map_held_room(room_name)

      _ ->
        {:error, :not_in_meeting}
    end
  end

  defp map_held_room(room_name) do
    case Meetings.space_id_for_room_name(room_name) do
      nil -> {:error, :unknown_room}
      space_id -> {:ok, space_id, false}
    end
  end

  # The gate every rejoin passes, in or out of the call: the same join gate
  # the join uses (an external user needs a live invite), the org fence the
  # mount's space resolution uses, and a surviving chat-space row (a removed
  # member must not be re-seated by `join_for_user/3`). Only then does being
  # in THIS call decide between a token (`:ok`) and `:not_in_meeting`, which
  # is a benign remount, not a revoke.
  defp member_in_call_or_gate(socket, space_id, same_call?) do
    a = socket.assigns
    user_id = a[:user_id]

    # A user row that no longer exists would build a bare scope, which the
    # fence reads as `:unfenced`. Refuse before any fence. `Accounts.get_user/1`
    # does not filter `archived_at`, and archiving does not disconnect an open
    # LiveView, so an archived user is refused here too.
    with true <- is_binary(user_id) || {:error, :not_in_meeting},
         %{} = user <- Accounts.get_user(user_id) || {:error, :join_not_permitted},
         true <- is_nil(user.archived_at) || {:error, :join_not_permitted} do
      cond do
        not Meetings.join_permitted?(space_id, user_id) -> {:error, :join_not_permitted}
        not space_in_mount_fence?(user, space_id) -> {:error, :join_not_permitted}
        not still_seated?(space_id, user_id) -> {:error, :not_a_participant}
        same_call? and a[:in_meeting] == true -> :ok
        true -> {:error, :not_in_meeting}
      end
    end
  end

  # The fence the mount applies (`Access.fenced_ids(scope, :space)`), asked of
  # the one space (`Access.space_in_fence?/2`). The scope is built fresh from
  # the database on every rejoin, never the socket's `:access_scope`: that is
  # a mount-time snapshot refreshed only by grant/role changes, so an org
  # removal or switch mid-call would not show in it.
  defp space_in_mount_fence?(user, space_id),
    do: Platform.Access.space_in_fence?(Platform.Access.scope_for(user), space_id)

  # One exists-query for this user's row, not a load of the space's roster.
  defp still_seated?(space_id, user_id), do: Platform.Chat.participant?(space_id, user_id)

  @doc """
  The guest counterpart of `rejoin_token/2`. The guest keeps the identity
  (`guest:...`) and display name the original join minted, so they remain a
  guest in the same room. The invite link is re-checked first
  (`Meetings.resolve_guest_invite/2`), so a link revoked or lapsed mid-call
  gets no new token.

  Returns `{result, socket}` like `rejoin_token/2`.
  """
  @spec guest_rejoin_token(Phoenix.LiveView.Socket.t()) ::
          {{:ok, %{token: String.t(), url: String.t() | nil, room_name: String.t() | nil}}
           | {:error, atom()}, Phoenix.LiveView.Socket.t()}
  def guest_rejoin_token(socket) do
    with {:ok, meeting} <- guest_rejoin_gate(socket),
         {:ok, socket} <- write_throttle(socket) do
      {guest_rejoin_mint(socket, meeting), socket}
    else
      {:error, reason} -> {{:error, reason}, socket}
    end
  end

  # The read-only half (see `rejoin_gate/2`): the identity and invite checks.
  defp guest_rejoin_gate(socket) do
    a = socket.assigns

    with slug when is_binary(slug) <- a[:meeting_slug] || {:error, :not_in_meeting},
         invite when is_binary(invite) <- a[:guest_invite_token] || {:error, :not_in_meeting},
         # The invite is re-checked whether or not the socket is still in the
         # call: a remount (guest back in name entry) must not hide a revoke.
         {:ok, %{meeting: meeting}} <- Meetings.resolve_guest_invite(slug, invite),
         true <- a[:in_meeting] == true || {:error, :not_in_meeting} do
      {:ok, meeting}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :rejoin_refused}
    end
  end

  defp guest_rejoin_mint(socket, meeting) do
    a = socket.assigns

    case Meetings.guest_rejoin_token(meeting, a[:identity] || "", a[:display_name] || "") do
      {:ok, bundle} ->
        {:ok, %{token: bundle.token, url: bundle.livekit_url, room_name: bundle.room_name}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Reasons that mean "this person is not allowed back in". Only these reach
  # the client as `denied`, and the client then gives up. Every other failure
  # (not mounted in the call after a remount, LiveKit not configured, room
  # setup failing) is `unavailable`: the held token may still be good, so the
  # client falls back to it.
  @rejoin_denials [
    :join_not_permitted,
    :not_a_participant,
    :unknown_room,
    :revoked,
    :expired,
    :invalid
  ]

  @doc false
  # The reply carries a CLASS, never the reason: the join gate is
  # deliberately indistinguishable (see `Meetings.join_for_user/3`), so a
  # revoked external user must not learn which check refused them. The
  # reason goes to the server log only.
  @spec rejoin_reply({:ok, map()} | {:error, term()}) :: map()
  def rejoin_reply({:ok, %{token: _, url: _} = reply}), do: reply

  def rejoin_reply({:error, reason}) when reason in @rejoin_denials do
    Logger.info("[MeetingHooks] rejoin token denied: #{inspect(reason)}")
    %{error: "denied"}
  end

  # Debug, not warning: a hammering client would otherwise write a warning per
  # request. The client sees the same `unavailable` as any other transient.
  def rejoin_reply({:error, :throttled}) do
    Logger.debug("[MeetingHooks] rejoin token throttled")
    %{error: "unavailable"}
  end

  def rejoin_reply({:error, reason}) do
    Logger.warning("[MeetingHooks] rejoin token unavailable: #{loggable_reason(reason)}")
    %{error: "unavailable"}
  end

  # An atom is a code; anything else (an Ecto changeset with user ids and
  # names, a Req/exception struct that may carry request headers) is logged
  # by module name only.
  defp loggable_reason(reason) when is_atom(reason), do: inspect(reason)
  defp loggable_reason(%module{}), do: inspect(module)
  defp loggable_reason(_other), do: "non-atom reason"

  @doc """
  Reset every meeting-local assign — media state AND the call shell the
  quickmeet hydrated at join (task 01a05b14 stage 6).

  Public for the same reason `join/1` is: `"meeting_leave"` and
  `"meeting_left"` both funnel through it, and the teardown contract —
  notably that the `<lg` rail sheet comes back DOWN and the meeting
  topic is unsubscribed so a rejoin does not double-subscribe — is
  worth naming in a test rather than reaching through a hook callback.
  """
  @spec reset_state(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def reset_state(socket), do: reset_meeting_state(socket)

  @doc """
  Flip the local `:mic_enabled` assign, push `toggle-mic` to the
  MeetingClient JS hook, AND broadcast the authoritative post-toggle
  media-state pair to all subscribers on `MeetingState.topic(user_id)`.

  Public so the broadcast contract can be unit-tested directly; the
  private `handle_event("meeting_toggle_mic", ...)` hook clause is a thin
  delegate. The broadcast carries both `:mic_enabled` AND `:camera_enabled`
  so consumers never have to stitch partial updates — every event keeps
  the bar + in-chat controls in lockstep (see `MeetingState` moduledoc).
  """
  @spec toggle_mic(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def toggle_mic(%{assigns: %{native_call: %{}}} = socket), do: request_native_mic(socket)

  def toggle_mic(socket) do
    new_mic = !socket.assigns.mic_enabled

    socket
    |> assign(:mic_enabled, new_mic)
    |> assign(:media_error, nil)
    |> assign(:media_intent_seeded_at, nil)
    |> push_event("toggle-mic", %{})
    |> broadcast_media(new_mic, socket.assigns.camera_enabled)
  end

  @doc """
  Flip the local `:camera_enabled` assign, push `toggle-camera` to the
  MeetingClient JS hook, AND broadcast the authoritative post-toggle
  media-state pair to all subscribers on `MeetingState.topic(user_id)`.

  Symmetric companion to `toggle_mic/1` — same broadcast contract.
  """
  @spec toggle_camera(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  # A native call with no companion camera hides the button, so a stray
  # event changes nothing rather than lying. With the companion (task
  # 01a13ca2 stage 3) a tap asks the companion Room and waits for its
  # publication, exactly as the native mic does.
  def toggle_camera(%{assigns: %{native_call: %{camera: false}}} = socket), do: socket

  def toggle_camera(%{assigns: %{native_call: %{}}} = socket),
    do: request_companion_camera(socket)

  def toggle_camera(socket) do
    new_camera = !socket.assigns.camera_enabled

    socket
    |> assign(:camera_enabled, new_camera)
    |> assign(:media_intent_seeded_at, nil)
    |> push_event("toggle-camera", %{})
    |> broadcast_media(socket.assigns.mic_enabled, new_camera)
  end

  # Fan out the authoritative media-state pair if we know whose state it
  # is. No user_id → no broadcast (anonymous mount, defensive); the
  # `:mic_enabled`/`:camera_enabled` booleans must already be the
  # post-toggle truth, not nil/strings.
  defp broadcast_media(socket, mic, camera)
       when is_boolean(mic) and is_boolean(camera) do
    case socket.assigns[:user_id] do
      user_id when is_binary(user_id) ->
        MeetingState.broadcast_media_state(
          user_id,
          Map.merge(%{mic_enabled: mic, camera_enabled: camera}, native_bar_state(socket))
        )

      _ ->
        :ok
    end

    socket
  end

  # ── Native call media (task 01a13c62 stage 3) ─────────────────────────
  #
  # Inside the Burrow iOS app the `SuiteMeetings` plugin owns the call, and
  # `meeting_client.js` reports it with `native_call_attached` after the
  # native join. From then on the mic button shows only what the native call
  # CONFIRMED: a tap sets `:mic_pending` and asks the call (`toggle-mic`
  # `%{want: bool}`), and `:mic_enabled` changes only when
  # `native_media_state` arrives. The browser path keeps its optimistic flip.
  #
  # `:mic_pending` is a server assign, not a JS class, because morphdom
  # clobbers a JS-added class on the next render (the same argument as
  # `meeting_room.js`'s speaking rings). Every mount re-seeds it false
  # (`assign_native_call_defaults/1`), so a pending state always has an exit
  # even if the confirmation never arrives.

  @media_error_mic "Couldn't change the mic. Use the call controls."

  @doc "The one line shown when the native call did not confirm a page mute."
  @spec media_error_mic() :: String.t()
  def media_error_mic, do: @media_error_mic

  defp assign_native_call_defaults(socket) do
    socket
    |> assign(:native_call, nil)
    |> assign(:mic_pending, false)
    |> assign(:camera_pending, false)
    |> assign(:media_error, nil)
  end

  # A tap in native mode: ask, don't flip. A build whose page cannot drive
  # the mic (no `capabilities()`, so `mic: false`) hides the button; a stray
  # event is a no-op. A second tap while one is in flight is a no-op too:
  # the button is `disabled` then, and the first answer decides.
  defp request_native_mic(%{assigns: %{native_call: %{mic: true}, mic_pending: false}} = socket) do
    socket
    |> assign(:mic_pending, true)
    |> push_event("toggle-mic", %{want: !socket.assigns.mic_enabled})
    |> broadcast_native(socket.assigns.mic_enabled, socket.assigns.camera_enabled)
  end

  defp request_native_mic(socket), do: socket

  # ── The companion camera (task 01a13ca2 stage 3) ──────────────────────
  #
  # A build whose `capabilities().camera` is true gets a SECOND, video-only
  # LiveKit connection from the page (`join-companion`, identity
  # `video:user:<uuid>`, a mic-less token from
  # `Meetings.companion_token_for_user/3`). The native call keeps audio.
  # From then on `:camera_enabled` follows ONLY the companion's confirmed
  # publication (`companion_media_state`); the native snapshot's `camera`
  # is always false and is ignored. A tap sets `:camera_pending` and asks
  # (`toggle-camera %{want: bool}`), the same shape as the native mic.

  @media_error_camera "Couldn't change the camera."

  @doc "The one line shown when the companion did not confirm a camera change."
  @spec media_error_camera() :: String.t()
  def media_error_camera, do: @media_error_camera

  defp request_companion_camera(
         %{assigns: %{native_call: %{camera: true}, camera_pending: false}} = socket
       ) do
    socket
    |> assign(:camera_pending, true)
    |> push_event("toggle-camera", %{want: !socket.assigns.camera_enabled})
    |> broadcast_native(socket.assigns.mic_enabled, socket.assigns.camera_enabled)
  end

  defp request_companion_camera(socket), do: socket

  @doc """
  `native_call_attached` from `meeting_client.js`: the native call owns the
  media. Assigns `:native_call` (`%{mic, camera, active_speakers}`, booleans)
  and the confirmed mic/camera. A value the build did not report (`nil`)
  leaves the assign as it was.

  When the build reports `camera: true` and the socket has a user and a
  space, it mints the companion token and pushes `join-companion`
  `%{token, url, room_name}`; the camera then starts OFF until the
  companion's publication says otherwise. When the token cannot be minted
  (or there is no user, e.g. a guest), nothing is pushed and the call stays
  audio only: `native_call.camera` is false, so the UI is today's.
  """
  @spec apply_native_call_attached(Phoenix.LiveView.Socket.t(), map()) ::
          Phoenix.LiveView.Socket.t()
  def apply_native_call_attached(socket, params) when is_map(params) do
    caps = if is_map(params["capabilities"]), do: params["capabilities"], else: %{}

    {socket, companion?} =
      if caps["camera"] == true, do: join_companion(socket), else: {socket, false}

    native = %{
      mic: caps["mic"] == true,
      camera: companion?,
      active_speakers: caps["activeSpeakers"] == true
    }

    params = if companion?, do: Map.put(params, "camera", false), else: params

    socket
    |> assign(:native_call, native)
    |> assign(:mic_pending, false)
    |> assign(:camera_pending, false)
    |> assign(:media_error, nil)
    |> assign_confirmed_media(params)
  end

  def apply_native_call_attached(socket, _params), do: socket

  # The token is a bearer credential for the room: it goes to the page and
  # nowhere else (never into a log line).
  defp join_companion(socket) do
    with user_id when is_binary(user_id) <- socket.assigns[:user_id],
         space_id when is_binary(space_id) <- active_space_id(socket),
         {:ok, %{token: token, room: room}} <-
           Meetings.companion_token_for_user(space_id, user_id, resolve_display_name(socket)) do
      {push_event(socket, "join-companion", %{
         token: token,
         url: Meetings.livekit_url(),
         room_name: room.livekit_room_name
       }), true}
    else
      {:error, reason} ->
        Logger.debug("[MeetingHooks] companion not joined: #{inspect(reason)}")
        {socket, false}

      _ ->
        {socket, false}
    end
  end

  @doc """
  `companion_media_state` from `meeting_client.js`: the companion Room's
  CONFIRMED camera, read from its publication after a tap, a background
  turn-off or a dropped connection. Clears `:camera_pending`. With
  `"failed" => "camera"` it sets `:media_error`; a later confirmation clears
  a camera error (a mic error is the mic's to clear).
  """
  @spec apply_companion_media_state(Phoenix.LiveView.Socket.t(), map()) ::
          Phoenix.LiveView.Socket.t()
  def apply_companion_media_state(%{assigns: %{native_call: %{camera: true}}} = socket, params)
      when is_map(params) do
    error =
      cond do
        params["failed"] == "camera" -> @media_error_camera
        socket.assigns[:media_error] == @media_error_camera -> nil
        true -> socket.assigns[:media_error]
      end

    socket
    |> assign(:camera_pending, false)
    |> assign(:media_error, error)
    |> assign_confirmed_media(Map.take(params, ["camera"]))
  end

  def apply_companion_media_state(socket, _params), do: socket

  @doc """
  `native_media_state` from `meeting_client.js`: the CONFIRMED mic/camera,
  after a page tap or after any other change (the native call screen,
  Control Centre, AirPods, the host). Clears `:mic_pending`. With
  `"failed" => "mic"` it sets `:media_error`; without it, any error clears,
  so a late confirmation (the plugin waits 5 s, the page 3 s) heals it.
  """
  @spec apply_native_media_state(Phoenix.LiveView.Socket.t(), map()) ::
          Phoenix.LiveView.Socket.t()
  def apply_native_media_state(%{assigns: %{native_call: %{}}} = socket, params)
      when is_map(params) do
    error = if params["failed"] == "mic", do: @media_error_mic, else: nil

    socket
    |> assign(:mic_pending, false)
    |> assign(:media_error, error)
    |> assign_confirmed_media(native_media_params(socket, params))
  end

  def apply_native_media_state(socket, _params), do: socket

  # Copy from the design direction "an honest microphone": the cause, then
  # the one consequence every down line shares ("so others can't hear you").
  @mic_in_use "Another app may be using your microphone, so others can't hear you."
  @mic_not_allowed "Microphone access is off for this site, so others can't hear you."
  @mic_not_found "No microphone found, so others can't hear you."
  @mic_did_not_start "Your microphone didn't start, so others can't hear you."

  @doc """
  `meeting_mic_failed` from `meeting_client.js`: the browser could not start
  the mic (`setMicrophoneEnabled` threw on join or on a toggle), so nothing
  is published. The button, the committed intent on the `MeetingState` row,
  and the `:meeting_media_state` broadcast the mini bar and the viewer's own
  roster row read all go OFF, and the one-line error explains why. Only the
  error's `name` is sent (`NotReadableError`: another app holds the device).

  The native call reports its own confirmed state through
  `apply_native_media_state/2`, so this is a no-op there.
  """
  @spec apply_mic_failed(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def apply_mic_failed(%{assigns: %{native_call: %{}}} = socket, _params), do: socket

  def apply_mic_failed(socket, params) do
    camera = socket.assigns[:camera_enabled] != false

    socket
    |> assign(:mic_enabled, false)
    |> assign(:media_error, mic_failed_error(params))
    |> broadcast_native(false, camera)
  end

  defp mic_failed_error(%{"name" => name}) when name in ["NotReadableError", "AbortError"],
    do: @mic_in_use

  defp mic_failed_error(%{"name" => "NotAllowedError"}), do: @mic_not_allowed
  defp mic_failed_error(%{"name" => "NotFoundError"}), do: @mic_not_found
  defp mic_failed_error(_params), do: @mic_did_not_start

  # With the companion the native snapshot's `camera` (always false) says
  # nothing about the camera: only `companion_media_state` moves it.
  defp native_media_params(%{assigns: %{native_call: %{camera: true}}}, params),
    do: Map.delete(params, "camera")

  defp native_media_params(_socket, params), do: params

  defp assign_confirmed_media(socket, params) do
    socket =
      socket
      |> assign_reported(:mic_enabled, params["mic"])
      |> assign_reported(:camera_enabled, params["camera"])

    case socket.assigns do
      %{mic_enabled: mic, camera_enabled: camera} when is_boolean(mic) and is_boolean(camera) ->
        broadcast_native(socket, mic, camera)

      _ ->
        socket
    end
  end

  defp assign_reported(socket, key, value) when is_boolean(value), do: assign(socket, key, value)
  defp assign_reported(socket, _key, _value), do: socket

  # Guests have no per-user topic; persist the pair like their toggles do.
  defp broadcast_native(socket, mic, camera) do
    if is_binary(socket.assigns[:user_id]) do
      broadcast_media(socket, mic, camera)
    else
      persist_guest_media_intent(socket)
    end
  end

  # The mini bar lives in another LiveView's layout and follows this
  # surface only through `MeetingState.broadcast_media_state/2`, so native
  # mode and the pending flag ride along on the same message. Browser mode
  # adds nothing, keeping that payload byte-identical.
  defp native_bar_state(%{assigns: %{native_call: %{} = native} = assigns}) do
    %{native: native, mic_pending: assigns[:mic_pending] == true}
  end

  defp native_bar_state(_socket), do: %{}

  # ── Write throttle ────────────────────────────────────────────────────
  #
  # Every granted `meeting_rejoin_token` and `meeting_join` runs
  # `Meetings.join_for_user/3`, which writes (participant upsert, room
  # activation) and broadcasts. A sliding window per socket bounds how often
  # one LiveView can do that.
  #
  # What it does and does not claim. It is a BACKSTOP FOR A RUNAWAY CLIENT
  # (a stuck retry loop, a held key), not a limit on a member who wants to
  # cause writes. The window lives in a socket assign, so:
  #   * it is per LiveView process, not per user: a second tab or a remount
  #     starts a fresh window, and a user with N sockets gets N windows;
  #   * the remount restore (below) writes and broadcasts with no slot, and
  #     it is triggered by a connect parameter the client controls, so a
  #     client that reconnects on purpose is not bounded by this at all.
  # A per-user cap would need state outside the socket; that is its own PR.
  # Rejoin and join share ONE window: they are the same write, and a separate
  # window for each would let a caller double the budget by alternating.
  #
  # The remount restore (`maybe_restore_on_reconnect/2`) is exempt: it joins
  # once per mount, against a window that is empty because the mount just made
  # it, so a check there could never fire.
  #
  # One rule for join and rejoin: a request takes a slot as soon as the
  # read-only gate passes, and a throttled request changes nothing and says so.
  # A rejoin that is refused gets the real refusal (`denied`) and no slot; a
  # permitted rejoin with a full window gets `unavailable` (`rejoin_reply/1`).
  # A permitted join with a full window gets a flash (`join/1`), and a caller
  # that would clear state first (the lobby) checks `join_throttled?/1` before
  # touching anything. A throttled request is not recorded, so it never
  # extends the lockout.
  #
  # The limit, 120 per 60 s, against the real client (meeting_client.js): an
  # automatic rejoin attempt starts REJOIN_DELAY_MS (1500 ms) after a drop and
  # a failed attempt ends in "lost" with no automatic retry, so a flapping
  # link cannot ask faster than one per 1.5 s: 40 per window. The manual Rejoin
  # button ignores clicks while an attempt is in flight, so it adds no
  # concurrency. 120 is three times that cadence; the window start is
  # exclusive, so an exactly-at-cadence client would sit AT the limit with a
  # limit of 40, which is why there is margin. The client's real ceiling is
  # that 40 a minute: Rejoin is ignored while an attempt is in flight and
  # each attempt takes at least REJOIN_DELAY_MS. `join/1` is a button press,
  # a handful per minute at the extreme.
  @write_throttle_window_ms 60_000
  @write_throttle_limit 120

  @doc false
  def write_throttle_window_ms, do: @write_throttle_window_ms
  @doc false
  def write_throttle_limit, do: @write_throttle_limit

  @doc false
  # Records a write request at `now` (ms) in the socket's window. Returns the
  # updated socket, or `{:error, :throttled}` when the window is full.
  @spec write_throttle(Phoenix.LiveView.Socket.t(), integer()) ::
          {:ok, Phoenix.LiveView.Socket.t()} | {:error, :throttled}
  def write_throttle(socket, now \\ System.monotonic_time(:millisecond)) do
    if write_window_full?(socket, now) do
      {:error, :throttled}
    else
      {:ok, assign(socket, :write_requests, [now | recent_writes(socket, now)])}
    end
  end

  defp write_window_full?(socket, now \\ System.monotonic_time(:millisecond)),
    do: length(recent_writes(socket, now)) >= @write_throttle_limit

  defp recent_writes(socket, now),
    do:
      Enum.filter(socket.assigns[:write_requests] || [], &(&1 > now - @write_throttle_window_ms))

  # A join takes its slot unless the gate refused it before any write (see
  # `attempt_join/1`): the attempt is counted, not the outcome, so a join that
  # writes and then fails to mint is not free. Consulting
  # `Meetings.join_permitted?/2` before every join would add an invite query
  # that `MeetingHooksJoinGateTest` pins at one, so the predicate runs only
  # when the window is already full (`join_throttled?/1`).
  defp join_permitted_now?(socket) do
    with %{id: space_id} <- socket.assigns[:active_space],
         user_id when is_binary(user_id) <- socket.assigns[:user_id] do
      Meetings.join_permitted?(space_id, user_id)
    else
      _ -> false
    end
  end

  # ── Hook callbacks ────────────────────────────────────────────────────

  defp handle_event("meeting_join", _params, socket) do
    {:halt, join(socket)}
  end

  # The "left" toast's Rejoin (assets/js/meeting_presence.js `rejoinAt`)
  # pushes the call room's explicit Join, `join_meeting`. MeetingLive owns
  # that event (its lobby Join), so only ChatLive maps it onto its own
  # explicit join here (task 01a2ba9f stage 1). It is a click on Rejoin,
  # never a URL: `?call=open` does not reach this.
  defp handle_event("join_meeting", _params, %{view: PlatformWeb.ChatLive} = socket) do
    {:halt, join(socket)}
  end

  # Coming back to a held call (task 01a2bd9f stage 1), ChatLive's half. See
  # `tab_holds_call?/3`. MeetingLive handles both events itself.
  defp handle_event("call_tab_held", params, %{view: PlatformWeb.ChatLive} = socket) do
    socket = restore_tab(socket, params)
    {:halt, tab_reply(socket), socket}
  end

  defp handle_event("native_call_live", params, %{view: PlatformWeb.ChatLive} = socket) do
    held? = &native_call_holds?(&1, &2, params["meeting_id"])
    {:halt, restore_if_held(socket, held?, params, &join_keeping_native/1)}
  end

  # The call view's "Chat" (minimize). The call carries on behind the
  # banner; only the server-held view state changes (task 01a2ba9f stage 1).
  defp handle_event("call_view_minimize", _params, socket) do
    {:halt, set_call_view(socket, false)}
  end

  defp handle_event("meeting_rejoin_token", params, socket) do
    {result, socket} = rejoin_token(socket, params)
    {:halt, rejoin_reply(result), socket}
  end

  defp handle_event("meeting_leave", _params, socket) do
    stamp_local_left(socket)
    MeetingState.broadcast_left(socket.assigns.user_id)

    {:halt,
     socket
     |> reset_meeting_state()
     |> push_event("leave-meeting", %{})}
  end

  # Fired from meeting_client.js on RoomEvent.Disconnected (including
  # client-initiated leaves that already happened). A Disconnected whose
  # reason is DUPLICATE_IDENTITY carries `reason: "duplicate_identity"`: this
  # tab was replaced by the same user's other connection (the iOS app, another
  # tab), which is still in the call, so the shared participant row stays
  # open (task 01a2391c stage 6). This tab's own call UI still ends.
  #
  # A leave touches only its OWN call (task 01a2ba9f, the Switch finding):
  # the person may already be in another call by the time it lands (the
  # app's Switch, or a ring answered on the phone that took this tab's
  # identity off the LiveKit room). See `left_own_call/2`.
  defp handle_event("meeting_left", params, socket) do
    left_own_call(socket, disconnect_reason: left_reason(params), room_name: left_room(params))
    {:halt, reset_meeting_state(socket)}
  end

  defp handle_event("meeting_toggle_mic", _params, socket) do
    {:halt, toggle_mic(socket)}
  end

  defp handle_event("meeting_toggle_camera", _params, socket) do
    {:halt, toggle_camera(socket)}
  end

  defp handle_event("native_call_attached", params, socket) do
    {:halt, apply_native_call_attached(socket, params)}
  end

  defp handle_event("native_media_state", params, socket) do
    {:halt, apply_native_media_state(socket, params)}
  end

  defp handle_event("meeting_mic_failed", params, socket) when is_map(params) do
    {:halt, apply_mic_failed(socket, params)}
  end

  defp handle_event("companion_media_state", params, socket) do
    {:halt, apply_companion_media_state(socket, params)}
  end

  defp handle_event("meeting_toggle_screen_share", _params, socket) do
    {:halt,
     socket
     |> assign_screen_share(!socket.assigns.screen_share_enabled)
     |> push_event("toggle-screen-share", %{})}
  end

  # Client-side mirror from `MeetingShareButton` (task 019e420f stage 2).
  # The JS hook calls `setScreenShareEnabled` *inside* the click handler
  # to preserve the browser's user-activation flag, then pushes the
  # resulting boolean back here. We simply assign it — no push_event,
  # because the JS has already done the LiveKit work.
  defp handle_event("meeting_screen_share_state", %{"enabled" => enabled}, socket)
       when is_boolean(enabled) do
    {:halt, socket |> assign_screen_share(enabled) |> maybe_switch_to_screen(enabled)}
  end

  # The `<lg` call-rail sheet. Server state rather than a `JS.toggle/1`
  # because the overlay header's toggle and the sheet's own close button
  # are in two different breakpoint subtrees, and because the sheet must
  # come back DOWN when the user leaves the call — `leave_call_shell/1`
  # resets it. A client-only toggle would strand it open over the chat.
  defp handle_event("quickmeet_toggle_rail", _params, socket) do
    {:halt, assign(socket, :quickmeet_rail_open, !socket.assigns[:quickmeet_rail_open])}
  end

  # The People tab's Invite button on the quickmeet (task 01a0691d stage
  # 2). The body is `invite_agent_into_call/3` — the same `with` chain and
  # the same flashes `/meetings` runs — against the space this chat surface
  # is in a call on, then the roster refresh that turns the clicked row
  # `:pending`. Halted: `ChatLive` has no clause for this event and the
  # flash is already on the socket.
  defp handle_event("quickmeet_invite_agent", %{"agent-id" => agent_id}, socket)
       when is_binary(agent_id) do
    space_id = active_space_id(socket)

    socket =
      socket
      |> invite_agent_into_call(space_id, agent_id)
      |> maybe_refresh_roster(space_id)

    {:halt, socket}
  end

  # The quickmeet rail's pointer freeze (task 01a0740e stage 4). Halted
  # for the same reason `quickmeet_invite_agent` is: `ChatLive` has no
  # clause for these events, and the rail's own `CandidateClock` hook
  # pushes them from the chat panel as readily as from `/meetings`, so
  # letting them fall through is a `FunctionClauseError` on a hover.
  #
  # `CandidateRail.display_order/1` is the same sort the render runs, so
  # what is captured is what was on screen; the push itself carries
  # nothing but the fact that a pointer arrived.
  defp handle_event("candidate_rail_freeze", _params, socket) do
    order = CandidateRail.display_order(socket.assigns[:meeting_candidates] || [])

    {:halt, assign(socket, :candidate_order, order)}
  end

  defp handle_event("candidate_rail_thaw", _params, socket) do
    {:halt, assign(socket, :candidate_order, nil)}
  end

  # Right-rail tab select. DELIBERATELY the same event name `MeetingLive`
  # already ships (`"meeting_tab_select"`) rather than a quickmeet-flavoured
  # second name: `CallShell.call_rail/1` takes the event as an attr precisely
  # so both surfaces can speak one vocabulary, and a second name would mean a
  # reader of the rail's markup could not tell which handler a click reaches.
  #
  # THIS COMMENT SAT ABOVE `quickmeet_toggle_rail` until task 01a084bf stage
  # 4. It was written for this clause, the clause moved, and the block did
  # not — so the file described the tab handler over the body of the sheet
  # toggle. Anchored on the function it documents now.
  #
  # `{:halt, …}` means this hook, not `MeetingLive`'s own clause, is what
  # actually services the event on `/meetings` — the hook is attached there
  # too (`MeetingHooks.attach/2`, called from the `:show` `handle_params/3`).
  # That used to cost nothing, because the two clauses performed the identical
  # assign. It stopped being free in task 01a084bf stage 3, when arriving at
  # the Chat tab acquired a SECOND effect: clearing the unread dot. A clear
  # implemented only in `MeetingLive` is DEAD CODE on the surface that owns
  # the dot — verified by mutation in stage 4: deleting the clear from
  # `meeting_live.ex` reds nothing, deleting it from here reds three tests.
  #
  # `:call_rail_unread` is a `/meetings` assign; the quickmeet has no unread
  # affordance, so the clear is guarded on the key being present rather than
  # assigned unconditionally. Adding the key on the chat surface would put
  # state on a socket whose template never reads it.
  #
  # The value is NOT validated: `call_rail/1` coerces a tab this caller
  # cannot serve to People itself (`CallShell.served_tabs/1`), so a stale
  # `?tab=chat` on the quickmeet costs the tab and not the pane. It IS
  # normalised before the chat comparison, though, because a junk tab renders
  # People and must not clear a dot the viewer never read.
  defp handle_event("meeting_tab_select", %{"tab" => tab}, socket) when is_binary(tab) do
    socket = assign(socket, :active_meeting_tab, tab)

    cleared =
      if CallShell.normalize_tab(tab) == "chat" and
           Map.has_key?(socket.assigns, :call_rail_unread) do
        assign(socket, :call_rail_unread, false)
      else
        socket
      end

    {:halt, cleared}
  end

  # Active speakers from the viewer's own LiveKit client. The `MeetingRoom`
  # JS hook is mounted on BOTH surfaces (`chat_live.html.heex` and
  # `meeting_live.html.heex`) and a hook's `pushEvent` ignores `phx-target`,
  # so the push lands on whichever root LiveView owns the page. Before this
  # clause existed `ChatLive` had no handler at all: every speaker change
  # in a quickmeet was a `FunctionClauseError`, the process crash-remounted,
  # and the remount dropped transient rail state (`:typing`) that only
  # arrives over PubSub — which is how the quickmeet read `Idle` where
  # `/meetings` read `Writing` (task 01a05b14 stage 5). `{:halt, …}` is the
  # same implementation `/meetings` runs, so halting there costs nothing.
  defp handle_event("active_speakers", params, socket) do
    {:halt, apply_active_speakers(socket, params)}
  end

  # Per-identity remote mic/camera state from the viewer's own LiveKit
  # client (`MeetingClient._pushMediaStates`). Same plumbing story as
  # `active_speakers` directly above: `MeetingClient` is mounted on BOTH
  # `chat_live.html.heex` and `meeting_live.html.heex`, a hook's
  # `pushEvent` ignores `phx-target`, and a surface with no clause for an
  # event a mounted hook pushes is a `FunctionClauseError` per mute —
  # i.e. a crash-remount loop, not a missing indicator.
  defp handle_event("media_states", params, socket) do
    {:halt, apply_media_states(socket, params)}
  end

  # The name-first human invite inside the People pane's humans section
  # (task 01a18d0a-ec37 stage 2). One body for `/meetings` and the quickmeet;
  # see `MeetingHumanInvite` for the gates.
  defp handle_event(event, params, socket) when event in @human_invite_events do
    MeetingHumanInvite.handle_event(event, params, socket)
  end

  # On-device transcription (task 01a223a2 stage 3). The client posts a
  # segment its OWN recognizer heard from its OWN mic; the speaker is always
  # this socket's user, never a participant the client names.
  defp handle_event("meeting_device_segment", params, socket) when is_map(params) do
    reply =
      case DeviceTranscription.accept(device_caller(socket), params) do
        {:ok, _} -> %{ok: true}
        {:error, reason} -> %{ok: false, reason: Atom.to_string(reason)}
      end

    {:halt, reply, socket}
  end

  # The client has no recognizer, or the system voice failed: the room's
  # state says so rather than going quiet (task 01a223a2 stage 3).
  defp handle_event("device_transcription_unavailable", _params, socket) do
    with %Room{} = room <- call_room(socket),
         do: ServiceState.device_unavailable(room)

    {:halt, socket}
  end

  # One browser's speech synthesis failing is that viewer's problem, not the
  # room's (task 01a223a2 stage 6): the notice goes to this viewer only.
  defp handle_event("system_voice_unavailable", _params, socket) do
    {:halt, PlatformWeb.ChatLive.MeetingServiceHooks.local_notice(socket, :assistant_cant_speak)}
  end

  defp handle_event(_event, _params, socket), do: {:cont, socket}

  defp device_caller(socket) do
    assigns = socket.assigns

    if assigns[:in_meeting] do
      participant = assigns[:current_participant]

      %{
        user_id: assigns[:user_id],
        space_id: assigns[:call_space_id],
        room_name: assigns[:call_room_name],
        participant_id: participant && Map.get(participant, :id),
        display_name: participant && Map.get(participant, :display_name)
      }
    else
      %{}
    end
  end

  defp call_room(socket) do
    case socket.assigns[:in_meeting] && socket.assigns[:call_room_name] do
      name when is_binary(name) -> Meetings.get_room_by_name(name)
      _ -> nil
    end
  end

  # ── Guest-flavored event surface (task 019f498d stage 3) ────────────────
  #
  # Same event names as the authenticated handlers above but with the
  # user_id-dependent side effects (`broadcast_media` / `broadcast_left` /
  # `stamp_local_left`) elided. Called from `attach_guest/1` for the
  # guest ingress path in `PlatformWeb.MeetingLive` (chrome_mode: :none),
  # which has `:user_id = nil`.

  defp handle_guest_event("meeting_toggle_mic", _params, %{assigns: %{native_call: %{}}} = socket) do
    {:halt, request_native_mic(socket)}
  end

  defp handle_guest_event("meeting_toggle_mic", _params, socket) do
    new_mic = !socket.assigns.mic_enabled

    {:halt,
     socket
     |> assign(:mic_enabled, new_mic)
     |> persist_guest_media_intent()
     |> push_event("toggle-mic", %{})}
  end

  defp handle_guest_event(
         "meeting_toggle_camera",
         _params,
         %{assigns: %{native_call: %{camera: false}}} = socket
       ) do
    {:halt, socket}
  end

  defp handle_guest_event(
         "meeting_toggle_camera",
         _params,
         %{assigns: %{native_call: %{}}} = socket
       ) do
    {:halt, request_companion_camera(socket)}
  end

  defp handle_guest_event("meeting_toggle_camera", _params, socket) do
    new_camera = !socket.assigns.camera_enabled

    {:halt,
     socket
     |> assign(:camera_enabled, new_camera)
     |> persist_guest_media_intent()
     |> push_event("toggle-camera", %{})}
  end

  defp handle_guest_event("meeting_toggle_screen_share", _params, socket) do
    {:halt,
     socket
     |> assign_screen_share(!socket.assigns.screen_share_enabled)
     |> push_event("toggle-screen-share", %{})}
  end

  defp handle_guest_event("meeting_screen_share_state", %{"enabled" => enabled}, socket)
       when is_boolean(enabled) do
    {:halt, socket |> assign_screen_share(enabled) |> maybe_switch_to_screen(enabled)}
  end

  # Explicit leave from the top-bar Leave button. No durable participant row
  # to stamp (`stamp_local_left/1` requires `:user_id` binary), no
  # `MeetingState.broadcast_left/1` (also `is_binary`-guarded). Just reset
  # local media state and tell the JS hook to disconnect.
  #
  # Also drops the three meetings-family subscriptions taken on entry (task
  # `01a02c4e` stage 4) — the LiveView survives the leave, so without this
  # it keeps receiving presence/room/meeting broadcasts for a meeting it is
  # no longer in. See `release_guest_topics/1`.
  defp handle_guest_event("meeting_rejoin_token", _params, socket) do
    {result, socket} = guest_rejoin_token(socket)
    {:halt, rejoin_reply(result), socket}
  end

  defp handle_guest_event("meeting_leave", _params, socket) do
    {:halt,
     socket
     |> release_guest_topics()
     |> clear_guest_media_intent()
     |> reset_meeting_state()
     |> push_event("leave-meeting", %{})}
  end

  # Fired from meeting_client.js on RoomEvent.Disconnected. Symmetric to the
  # authenticated `meeting_left` path minus the user_id-dependent writes.
  # Releases the entry subscriptions too: this is the path a guest takes when
  # the connection drops rather than the button being clicked, and it is
  # reached WITHOUT `"meeting_leave"` having run. `release_guest_topics/1` is
  # idempotent, so the button path running both is fine.
  defp handle_guest_event("meeting_left", _params, socket) do
    {:halt,
     socket |> release_guest_topics() |> clear_guest_media_intent() |> reset_meeting_state()}
  end

  defp handle_guest_event("native_call_attached", params, socket) do
    {:halt, apply_native_call_attached(socket, params)}
  end

  defp handle_guest_event("native_media_state", params, socket) do
    {:halt, apply_native_media_state(socket, params)}
  end

  defp handle_guest_event("companion_media_state", params, socket) do
    {:halt, apply_companion_media_state(socket, params)}
  end

  defp handle_guest_event("active_speakers", params, socket) do
    {:halt, apply_active_speakers(socket, params)}
  end

  defp handle_guest_event("media_states", params, socket) do
    {:halt, apply_media_states(socket, params)}
  end

  # An anonymous guest gets no human invite control, and a forged event
  # from one is halted here and writes nothing. Halted rather than passed
  # on, so `MeetingLive` never sees it.
  defp handle_guest_event(event, _params, socket) when event in @human_invite_events,
    do: {:halt, socket}

  defp handle_guest_event(_event, _params, socket), do: {:cont, socket}

  # Screen-share-not-displaying fix: when a share STARTS on `/meetings`, flip
  # the center stage to Screen mode so `[data-screen-share-slot]` + the
  # `MeetingScreenShare` hook are actually in the DOM to render the track.
  #
  # The top-bar share button (`MeetingShareButton`) is present in EVERY stage
  # mode, but the published track only has a render target in Screen mode. A
  # sharer in the default Gallery mode therefore published the track into a
  # slot that wasn't mounted and saw nothing. This event is the
  # `MeetingShareButton` mirror, and on `/meetings` it's routed through THIS
  # attached hook (which `:halt`s before MeetingLive's own clause), so the
  # stage switch has to live here to run on the surface that has stage modes.
  #
  # Guarded on `:current_stage_mode` being assigned: only MeetingLive assigns
  # it. On the `/chat` quick-meet surface there are no stage modes (its
  # always-mounted `[data-quickmeet-screen-share-slot]` renders the share
  # without a switch), so this is a no-op there.
  #
  # We only auto-switch on the enable edge; on disable we leave the stage
  # where the user put it (no jarring jump back). `meeting_stage_mode_changed`
  # is pushed so the page-level `MeetingClient` hook re-docks the local
  # self-view into the new mode's strip dock, parity with `set_stage_mode`.
  defp maybe_switch_to_screen(socket, true) do
    case Map.get(socket.assigns, :current_stage_mode) do
      nil ->
        socket

      :screen ->
        socket

      _other ->
        # Task 01a0740d: the rail's collapse default is reasserted HERE and
        # not only in `MeetingLive`, because this hook returns `:halt` — on
        # `/meetings` a share-start never reaches `MeetingLive`'s own
        # `"meeting_screen_share_state"` clause, which survives purely as a
        # detach backstop. Reasserting in only one of the two would leave
        # the feature half-dead on the primary surface.
        #
        # The table itself is `MeetingLive.default_rail_collapsed?/1`. A
        # local `true` here would be a second copy of the same decision,
        # free to drift.
        collapsed = PlatformWeb.MeetingLive.default_rail_collapsed?(:screen)

        socket
        |> assign(:current_stage_mode, :screen)
        |> assign(:chat_panel_collapsed, collapsed)
        # Snap, never animate: nobody asked for this width change, the
        # share did.
        |> assign(:call_rail_animate, false)
        |> push_event("meeting_stage_mode_changed", %{mode: "screen"})
        |> push_event("meeting_chat_pane_collapsed_changed", %{collapsed: collapsed})
    end
  end

  # Disable edge: no stage switch, and therefore NO rail reassert either
  # (task 01a0740d). Stopping a share must not yank the rail back open on
  # someone who collapsed it deliberately.
  defp maybe_switch_to_screen(socket, false), do: socket

  # Every local share-state write goes through here (task 01a1a822 fix
  # stage, review round 2). Ending a share can put the gallery back into
  # two-up, and the two-up desktop rail default has to be re-applied at that
  # moment or the rail stays open and the pair stacks. The default is a
  # no-op off `/meetings` (it requires `:current_stage_mode == :gallery`,
  # which only MeetingLive assigns) and once the viewer has toggled the rail
  # this session.
  defp assign_screen_share(socket, enabled) do
    socket
    |> assign(:screen_share_enabled, enabled)
    |> PlatformWeb.MeetingLive.apply_two_up_rail_default()
  end

  # Return `{:cont, socket}` so the event continues to the host LV's own
  # `handle_info({:meeting_presence_update, _}, socket)` (notably
  # `PlatformWeb.MeetingLive`, which uses this event to (a) re-subscribe to
  # the now-active room topic and (b) refresh the server-presence roster on
  # `/meetings`). Halting here previously starved MeetingLive of presence
  # updates, so the room topic was never subscribed after activation and
  # subsequent joiners' `{:participant_joined, p}` broadcasts never reached
  # the existing viewers — symptom: a 2nd person joining your meeting got
  # audio but no tile until you reloaded.
  defp handle_info(
         {:meeting_presence_update, %{space_id: space_id, active: active, count: count}},
         socket
       ) do
    counts =
      if active do
        Map.put(socket.assigns.meeting_counts, space_id, count)
      else
        Map.delete(socket.assigns.meeting_counts, space_id)
      end

    socket =
      socket
      |> assign(:meeting_counts, counts)
      |> maybe_refresh_roster(space_id)

    {:cont, socket}
  end

  defp handle_info({:meeting_presence_summary, %{space_id: _space_id}}, socket) do
    space_ids = socket.assigns[:spaces] |> List.wrap() |> Enum.map(& &1.id)
    counts = Meetings.active_meeting_counts(space_ids)
    {:halt, assign(socket, :meeting_counts, counts)}
  end

  # V3 fix (task 019ee06b): keep ChatLive's local `:mic_enabled` /
  # `:camera_enabled` assigns in lockstep with the authoritative post-toggle
  # truth broadcast on `MeetingState.topic(user_id)`. Before this clause,
  # only ShellLive subscribed — so a bar-side mic tap broadcast on the topic
  # updated the bar but ChatLive's stale assigns stayed put, and the next
  # in-chat toggle flipped against stale state (apparent bug: the bar mic
  # icon went dark then bounced back on the next bar tap).
  #
  # The actual assign-update is delegated to `apply_media_state/2` so the
  # contract can be unit-tested directly (this private handle_info clause is
  # hook plumbing — the public delegate is the contract).
  defp handle_info(
         {:meeting_media_state, %{user_id: uid, mic_enabled: mic, camera_enabled: camera}},
         socket
       ) do
    {:cont, apply_media_state(socket, %{user_id: uid, mic_enabled: mic, camera_enabled: camera})}
  end

  # Agent activity for the quickmeet's People pane (task 01a05b14 stage
  # 6). ONE fold, not two: the transition semantics live in
  # `AgentActivity.put/4` and this clause is the same three-line shape
  # `MeetingLive.handle_info/2` uses, deliberately not a reimplementation.
  #
  # `{:cont, …}`, and the guard is what makes that safe. `MeetingLive`
  # mounts THIS module's hooks and keeps its own top-level clause for
  # the same message; the guard below fires only when
  # `:quickmeet_meeting_id` is set, which `join_call_shell/2` does only
  # on a socket with no `:meeting` assign — i.e. never on `/meetings`.
  # So exactly one fold runs per surface, and continuing lets
  # `MeetingLive`'s clause see the message it has always seen.
  defp handle_info(
         {:agent_activity,
          %{meeting_id: meeting_id, agent_id: agent_id, signal: signal, active?: active?}},
         socket
       ) do
    {:cont,
     apply_agent_activity(socket, %{
       meeting_id: meeting_id,
       agent_id: agent_id,
       signal: signal,
       active?: active?
     })}
  end

  # `/meetings` folds this message in `MeetingLive.handle_info/2` against its
  # own `:meeting` assign, so re-deriving here would be a second identical
  # roster read on every roster change. Same discriminator as
  # `hold_roster_topic/2` and `join_call_shell/2`.
  defp handle_info({:roster_changed, _space_id}, %{assigns: %{meeting: %{}}} = socket) do
    {:cont, socket}
  end

  # An agent was added to, removed from, or promoted on a space's roster
  # (task 01a0691d stage 3). `ShellLive` no longer handles the message at
  # all (its roster meter went in task 01a1557a-8f80), so it reaches every
  # view on the pid and needs no opt-in flag.
  #
  # `maybe_refresh_roster/2` is the same fold the live-presence path uses, and
  # it carries the guard for real here: it re-derives only when this viewer is
  # in a call AND the message names the space that call is on. `{:cont, …}`
  # because `ChatLive` has a `handle_info/2` catch-all and `MeetingLive` keeps
  # its own clause for this message.
  defp handle_info({:roster_changed, space_id}, socket) when is_binary(space_id) do
    {:cont, maybe_refresh_roster(socket, space_id)}
  end

  # DISPLAY-ONLY re-render beat for `<.participant_rail>`'s ages and delay
  # clauses (task 01a06e07 stage 3, correction 1 — see `join_call_shell/2`
  # for why this is armed only for a real quickmeet, and
  # `MeetingLive`'s own arming for why `/meetings` reaches this same
  # clause too: this hook is attached there via `attach/2`).
  #
  # Updates and reschedules unconditionally — never guarded on
  # `:quickmeet_meeting_id` or `:meeting`, unlike the agent-activity FOLD
  # above. That guard exists because two surfaces could otherwise fold the
  # same broadcast twice; there is no such collision here; each socket
  # renders at most one rail, and `DateTime.utc_now/0` is the same honest
  # answer regardless of which one it is. `{:cont, …}` so a message this
  # clause consumes still reaches `MeetingLive`'s OWN `handle_info/2` —
  # which has no clause for this atom, so it falls through to whatever
  # catch-all it has, exactly like every other `{:cont, …}` here.
  #
  # `AgentActivity.resolve_at/2` and `resolve_for_render/2` are PURE
  # reads — this handler writes nothing to `:agent_activity` itself, only
  # to the clock the next render caps and ages against. That is the
  # "never mutate state" half of the stage's tick contract; the other
  # half ("every state must still be correct if a tick is missed") is
  # `resolve_at/2`'s own, already proven in `agent_activity_test.exs`.
  defp handle_info(:agent_activity_tick, socket) do
    schedule_agent_activity_tick()
    {:cont, assign(socket, :agent_activity_now, DateTime.utc_now())}
  end

  # The caller's decline / missed toast in a DM call (task 01a2391c stage 3,
  # ADR 0067), the chat-side twin of MeetingLive's ring-report clause:
  # `Ringing` reports a declined or missed ring on the DM call's meeting
  # topic, which `hold_dm_call_topic/2` holds for the length of the call.
  # Only the INVITER is told. The callee is named as this space names them
  # (`DmCall.member_name/2`), never through the stored `meeting.name`.
  #
  # Every other message on that topic falls through to ChatLive's own
  # catch-all `handle_info/2`, so nothing published there can crash the view.
  defp handle_info({event, %{meeting_id: meeting_id, user_id: callee_id} = report}, socket)
       when event in [:ring_declined, :ring_missed] and is_binary(meeting_id) and
              is_binary(callee_id) do
    if meeting_id == socket.assigns[:dm_call_meeting_id] do
      inviter = Map.get(report, :inviter_user_id)

      if is_binary(inviter) and inviter == socket.assigns[:user_id] do
        name = dm_call_member_name(socket, callee_id, report)

        toast =
          if event == :ring_declined, do: "#{name} declined", else: "#{name} missed the call"

        {:halt, put_flash(socket, :info, toast)}
      else
        {:halt, socket}
      end
    else
      {:cont, socket}
    end
  end

  # The call state came back (`Meetings.restore_call_state/2`, task
  # 01a2bd9f): ChatLive re-evaluates its tab's refused report. MeetingLive
  # has its own clause (its restore starts a scheduled meeting first).
  defp handle_info({:call_state_restored, _payload}, %{view: PlatformWeb.ChatLive} = socket) do
    case socket.assigns[:held_tab_report] do
      %{} = report -> {:halt, restore_tab(socket, report)}
      _ -> {:halt, socket}
    end
  end

  defp handle_info(_msg, socket), do: {:cont, socket}

  defp dm_call_member_name(socket, callee_id, report) do
    case socket.assigns[:call_space_id] do
      space_id when is_binary(space_id) ->
        space_id |> Chat.list_participants() |> DmCall.member_name(callee_id)

      _ ->
        Map.get(report, :display_name) || "Someone"
    end
  end

  @doc """
  Arm one `:agent_activity_tick` beat, `AgentActivity.tick_interval_ms/0`
  from now.

  Public so `MeetingLive`'s authenticated `/meetings` join can arm the
  FIRST beat itself (task 01a06e07 stage 3) — `join_call_shell/2` above is
  the quickmeet's own first-arm and is never reached from `/meetings` (its
  `%{meeting: %{}}}` clause no-ops there). Once armed, `handle_info/2`'s
  `:agent_activity_tick` clause re-arms itself every tick for BOTH
  surfaces, since the hook that clause lives on is attached on both — so
  this function is only ever called at the two joins, never in a loop.
  """
  @spec schedule_agent_activity_tick() :: reference()
  def schedule_agent_activity_tick,
    do: Process.send_after(self(), :agent_activity_tick, AgentActivity.tick_interval_ms())

  @doc """
  Fold an `active_speakers` push from the `MeetingRoom` JS hook into
  `:speaking_identities`.

  VIEWER-LOCAL presentation state: each connected client runs its own
  LiveKit room and reports what IT hears, so this is never persisted and
  never broadcast. The payload is `%{"identities" => ["user:…", "agent:…"]}`;
  anything else — a missing key, a non-list, non-binary members — is
  tolerated rather than crashed on, because a malformed push must not
  take the LiveView down (the hook debounces, but a crash-remount loop
  loses every transient assign the surface holds). Identical for
  `/meetings` (`MeetingLive` delegates here) and the quickmeet.
  """
  @spec apply_active_speakers(Phoenix.LiveView.Socket.t(), term()) ::
          Phoenix.LiveView.Socket.t()
  def apply_active_speakers(socket, %{"identities" => ids}) when is_list(ids) do
    next = ids |> Enum.filter(&is_binary/1) |> MapSet.new()
    current = socket.assigns[:speaking_identities] || MapSet.new()

    if MapSet.equal?(next, current) do
      socket
    else
      assign(socket, :speaking_identities, next)
    end
  end

  def apply_active_speakers(socket, _params), do: socket

  @doc """
  Fold a `media_states` push from the `MeetingClient` JS hook into
  `:muted_identities` and `:camera_off_identities`.

  NOT `apply_media_state/2` (singular), which is a different thing living
  a few hundred lines below: that one folds the `"meeting:state:<user_id>"`
  broadcast for the viewer's OWN mic/camera and guards on
  `uid == socket.assigns[:user_id]`. This one is per-identity state for
  OTHER people, and there is deliberately no broadcast behind it.

  VIEWER-LOCAL presentation state, exactly like `:speaking_identities`:
  each connected client runs its own LiveKit room and reports what IT
  observes, so this is never persisted and never broadcast. The payload
  is `%{"muted" => ["user:…"], "camera_off" => ["agent:…"]}`; a missing
  key, a non-list, or non-binary members are tolerated rather than
  crashed on, because a malformed push must not take the LiveView down
  (the hook dedupes, but a crash-remount loop loses every transient
  assign the surface holds).

  BOTH sets are read on the tile as of task 01a0740d stage 1, and the
  claim this paragraph used to make is now false in both halves. It said
  `:camera_off_identities` had no reader on the tile, and that a badge
  would restate what the full-frame avatar already says. What changed:
  the tile's two separate bottom overlays became ONE `[data-tile-name-bar]`
  carrying the name and both state slots on a shared ground, and inside
  that bar a camera-off slot costs no new overlay and no new pixels
  competing with the video — it sits beside the name, which the eye is
  already reading. The avatar fallback is unchanged, so the two together
  read as "this person has their camera down" rather than as a failed
  feed. The roster (`ParticipantRail`) still consumes both sets too.

  Both readers fold the VIEWER'S OWN state on top of these sets before
  rendering, via `MeetingLive.roster_off_set/3`. `room.remoteParticipants`
  excludes the local participant by construction, so neither set here can
  ever name the viewer — but both surfaces draw the viewer's own row and
  own tile, which is the one they look at most.
  """
  @spec apply_media_states(Phoenix.LiveView.Socket.t(), term()) ::
          Phoenix.LiveView.Socket.t()
  def apply_media_states(socket, params) when is_map(params) do
    socket
    |> fold_identity_set(:muted_identities, Map.get(params, "muted"))
    |> fold_identity_set(:camera_off_identities, Map.get(params, "camera_off"))
  end

  def apply_media_states(socket, _params), do: socket

  # Same no-op short-circuit as `apply_active_speakers/2`: an unchanged set
  # must not re-assign, or every LiveKit mute event repaints the gallery
  # grid for everyone. Anything that is not a list leaves the assign alone.
  defp fold_identity_set(socket, key, ids) when is_list(ids) do
    next = ids |> Enum.filter(&is_binary/1) |> MapSet.new()
    current = socket.assigns[key] || MapSet.new()

    if MapSet.equal?(next, current) do
      socket
    else
      assign(socket, key, next)
    end
  end

  defp fold_identity_set(socket, _key, _ids), do: socket

  @doc """
  Fold an `{:agent_activity, …}` payload into `:agent_activity`.

  Public for the same reason `apply_media_state/2` is: the
  `handle_info/2` clause above is hook plumbing, and the CONTRACT — the
  meeting guard plus the `AgentActivity.put/4` fold — is what a test
  should be able to name directly.

  The guard is on `:quickmeet_meeting_id`, which only
  `join_call_shell/2` sets and only on a socket with no `:meeting`
  assign. That is what keeps `/meetings` — which mounts this module's
  hooks AND keeps its own top-level clause for this message — from
  folding the same transition twice.
  """
  @spec apply_agent_activity(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def apply_agent_activity(socket, %{
        meeting_id: meeting_id,
        agent_id: agent_id,
        signal: signal,
        active?: active?
      }) do
    if socket.assigns[:quickmeet_meeting_id] == meeting_id do
      update(socket, :agent_activity, &AgentActivity.put(&1, signal, agent_id, active?))
    else
      socket
    end
  end

  @doc """
  Fold an `{:agent_typing, …}` broadcast into the quickmeet's
  `:agent_activity`.

  Task 01a05b14 stage 5, round 2. `MeetingLive` had this fold and the
  quickmeet did not, so the rail row for a replying agent read "Idle"
  on the chat surface while `/meetings` read "Writing" and the composer
  on the SAME page showed "X is thinking…" — three consumers of one
  broadcast, one of them unwired.

  Deliberately NOT a `handle_info/2` clause of this module. `ChatLive`
  attaches `PresenceHooks` BEFORE `MeetingHooks`, and `PresenceHooks`
  HALTS `{:agent_typing, …}` for the active space (it owns the
  composer's typing state), so a clause here would never run in exactly
  the case a quickmeet cares about. `PresenceHooks` calls this from its
  own clause instead, before it decides whether to halt.

  The guard is what makes that call safe on every socket: it fires only
  when `:quickmeet_meeting` is a meeting bound to the broadcast's space,
  which `join_call_shell/2` sets only on the quickmeet — never on
  `/meetings`, which keeps its own top-level clause — so exactly one
  fold runs per surface. Never raises: a payload that is not the
  canonical shape is returned untouched, and the participant bridge
  inside `AgentActivity.put_typing/3` leaves the value alone for a
  human or unknown id.
  """
  @spec apply_agent_typing(Phoenix.LiveView.Socket.t(), term()) :: Phoenix.LiveView.Socket.t()
  def apply_agent_typing(
        socket,
        %{space_id: space_id, participant_id: participant_id, typing: typing}
      ) do
    if quickmeet_bound_to_space?(socket, space_id) do
      update(socket, :agent_activity, &AgentActivity.put_typing(&1, participant_id, typing))
    else
      socket
    end
  end

  def apply_agent_typing(socket, _payload), do: socket

  defp quickmeet_bound_to_space?(
         %{assigns: %{quickmeet_meeting_id: id, quickmeet_meeting: %{chat_space_id: space_id}}},
         space_id
       )
       when is_binary(id) and is_binary(space_id),
       do: true

  defp quickmeet_bound_to_space?(_socket, _space_id), do: false

  @doc """
  Apply a `:meeting_media_state` payload to the socket assigns.

  Guarded on `user_id` matching `socket.assigns.user_id` so events meant
  for a different user (defensive — the subscription is per-user, but the
  guard makes the contract explicit) don't trample our state. The full
  `{mic_enabled, camera_enabled}` pair is always assigned together,
  matching the broadcast contract (`MeetingState.broadcast_media_state/2`)
  so consumers never stitch partial updates.

  Public so the bar→chat lockstep contract can be unit-tested directly.
  """
  @spec apply_media_state(Phoenix.LiveView.Socket.t(), %{
          required(:user_id) => binary(),
          required(:mic_enabled) => boolean(),
          required(:camera_enabled) => boolean()
        }) :: Phoenix.LiveView.Socket.t()
  def apply_media_state(socket, %{user_id: uid, mic_enabled: mic, camera_enabled: camera})
      when is_binary(uid) and is_boolean(mic) and is_boolean(camera) do
    if uid == socket.assigns[:user_id] do
      # A change made on another surface (the shell bar) is a choice for now,
      # not a seed from an earlier call: the join keeps it.
      socket
      |> assign(:mic_enabled, mic)
      |> assign(:camera_enabled, camera)
      |> assign(:media_intent_seeded_at, nil)
    else
      socket
    end
  end

  # ── Internals ────────────────────────────────────────────────────────

  # v4 case-2 fix: an EXPLICIT user-initiated leave (`meeting_leave` button
  # OR `meeting_left` from RoomEvent.Disconnected) must STAMP the durable
  # `meeting_participants` row's `left_at` server-side — not merely broadcast
  # a presence COUNT signal. This is the symmetric gap to the join fix: join
  # inserts the row via `upsert_live_participant/2` instead of relying on the
  # LiveKit `participant_joined` webhook, so leave must stamp `left_at`
  # instead of relying on the `participant_left` webhook — which (a) cannot
  # reach the ephemeral dev container and (b) is fragile for clean leaves in
  # prod. Without this, `active_participants_for_space/1` (which filters
  # `left_at IS NULL`) keeps returning the leaver and the roster never
  # decrements on other clients.
  #
  # The `participant_left` webhook stays as the idempotent backup for hard
  # disconnects: stamping an already-left row resolves no active row and
  # returns `{:error, :not_found}`, a safe no-op.
  #
  # CRITICAL asymmetry with `on_terminate/1`: a LiveView process dying (a
  # transient 1006 socket blip) is NOT an explicit leave and must NOT stamp
  # `left_at` — the v3/v4 reconnect design depends on the participant row
  # surviving the remount so `maybe_restore_on_reconnect/2` can find it and
  # restore `:in_meeting`. So ONLY this explicit-leave path stamps; the
  # process-death path (`on_terminate/1`) remains a deliberate no-op.
  #
  # Public so the explicit-leave decrement contract can be unit-tested
  # directly (the `handle_event/3` leave callbacks are private hook plumbing).
  #
  # Task 019ee06b stage 1 (pure refactor): the cleanup body now lives on
  # `Platform.Meetings.leave_for_user/2` so the same decrement is
  # reachable from surfaces that aren't a chat LV (notably the persistent
  # meeting mini-bar in `ShellLive` — stage 2 wires that). We keep this
  # socket-facing shim so the existing `handle_event/3` plumbing and the
  # `meeting_hooks_test.exs` v4-case-2 regressions stay byte-for-byte
  # identical: pull `space_id` + `user_id` from assigns, hand off.
  @doc false
  @spec stamp_local_left(Phoenix.LiveView.Socket.t(), keyword()) :: :ok
  def stamp_local_left(socket, opts \\ []) do
    # The CALL's space first: `:active_space` moves when the person opens
    # another chat during the call, and stamping that space left the call's
    # own row open (task 01a2ba9f stage 4 review). A view that did not join
    # (a fresh ChatLive after a hop) knows the call only from `MeetingState`.
    with user_id when is_binary(user_id) <- socket.assigns[:user_id],
         space_id when is_binary(space_id) <- left_space_id(socket, user_id) do
      Meetings.leave_for_user(space_id, user_id, opts)
    end

    :ok
  end

  defp left_space_id(%{assigns: %{call_space_id: id}}, _user_id) when is_binary(id), do: id

  defp left_space_id(socket, user_id) do
    case MeetingState.get_for_user(user_id) do
      %{space_id: id} when is_binary(id) ->
        id

      _ ->
        case socket.assigns[:active_space] do
          %{id: id} -> id
          _ -> nil
        end
    end
  end

  # A Disconnected report (`meeting_left`) closes only the call this view was
  # in: the one it joined (`:call_space_id`), else the one the person held
  # when it mounted, whose Room the hook adopts (`:mounted_call_space_id`).
  # Never the CURRENT `MeetingState` entry: by the time a late leave lands
  # it can name a call the person has since moved to, and stamping or
  # deleting that would take them out of it. The state entry is deleted only
  # while it still names this call; a view that knows no call of its own
  # ends its display and writes nothing.
  @doc false
  @spec left_own_call(Phoenix.LiveView.Socket.t(), keyword()) :: :ok
  #
  # `opts[:room_name]` (task 01a2bd9f, Moore's must (a)) is the Room the page
  # says it left. It is used ONLY to compare with this view's own call: a
  # leave naming another room (a tab that mounted after a move-over, so its
  # own call is call 2, but adopted call 1's still-open Room) writes nothing.
  # It never selects which call to close. No room name is the old behaviour.
  def left_own_call(socket, opts \\ []) do
    user_id = socket.assigns[:user_id]
    own = socket.assigns[:call_space_id] || socket.assigns[:mounted_call_space_id]
    {room_name, opts} = Keyword.pop(opts, :room_name)

    if is_binary(user_id) and is_binary(own) and left_this_call?(room_name, own) do
      Meetings.leave_for_user(own, user_id, opts)

      case MeetingState.get_for_user(user_id) do
        %{space_id: ^own} -> MeetingState.broadcast_left(user_id)
        nil -> MeetingState.broadcast_left(user_id)
        _another_call -> :ok
      end
    end

    :ok
  end

  defp left_reason(%{"reason" => reason}) when is_binary(reason), do: reason
  defp left_reason(_params), do: nil

  defp left_room(%{"room_name" => name}) when is_binary(name), do: name
  defp left_room(_params), do: nil

  defp left_this_call?(nil, _own), do: true
  defp left_this_call?(room_name, own), do: Meetings.space_id_for_room_name(room_name) == own

  # v4 stage 3: build the server-presence roster for the /chat quick-meet
  # rail. Delegates to `MeetingLive.build_meeting_participants/1` (the
  # verified-working presence builder) so BOTH surfaces source the rail from
  # ONE place: `Meetings.active_participants_for_space/1` (LiveKit-webhook-fed,
  # `left_at`-filtered, identity-resolved). Returns the same view-model maps
  # (`:id`, `:participant_id`, `:participant_type`, `:display_name`,
  # `:avatar_url`) the rail renders — never the literal "User".
  defp meeting_participants(space_id) when is_binary(space_id) do
    PlatformWeb.MeetingLive.build_meeting_participants(space_id)
  end

  defp meeting_participants(_), do: []

  @doc """
  v4 stage 3: when a `:meeting_presence_update` arrives for the space whose
  quick-meet panel this viewer is in, re-pull the server-presence roster so
  the rail live-updates as a 2nd user (or a webhook-driven participant) joins
  or leaves. This is what makes the rail SERVER-presence-sourced — the
  `_ensureTile` client tiles only know the LiveKit participants THIS browser
  has subscribed, so a webhook-written row would otherwise never appear in
  another viewer's rail (the v3 e2e gap). A no-op when the viewer is not in a
  meeting or the update is for a different space.

  Public so the presence-refresh contract can be unit-tested directly
  (the `handle_info/2` hook itself is private hook-callback plumbing).
  """
  @spec maybe_refresh_roster(Phoenix.LiveView.Socket.t(), binary()) ::
          Phoenix.LiveView.Socket.t()
  def maybe_refresh_roster(socket, space_id) do
    if socket.assigns[:in_meeting] and active_space_id(socket) == space_id do
      assign_roster(socket, space_id)
    else
      socket
    end
  end

  # The rail's roster assigns move together (task 01a0691d stage 2), as
  # `MeetingLive.assign_invite_rows/3` moves them on `/meetings`: the
  # participants, the invite rows built from them, and the clickable
  # projection `invite_agent_into_call/3` resolves a click against. One
  # roster read per refresh, and the button list can never disagree with
  # the row list about the same agent.
  defp assign_roster(socket, space_id) do
    participants = meeting_participants(space_id)
    rows = PlatformWeb.MeetingLive.invite_rows(space_id, participants)

    socket
    |> assign(:meeting_participants, participants)
    |> assign(:invite_rows, rows)
    |> assign(:invitable_agents, PlatformWeb.MeetingLive.invitable_agents_from_rows(rows))
  end

  defp active_space_id(socket) do
    case socket.assigns[:active_space] do
      %{id: id} -> id
      _ -> nil
    end
  end

  @doc """
  The `"meeting_invite_agent"` body, shared by `PlatformWeb.MeetingLive` and
  the quickmeet panel (task 01a0691d stage 1; moved here verbatim from
  `MeetingLive.invite_agent_into_call/2`, where task 01a04c2f wrote it).

  Every failure ends in a flash rather than a raise: this control lives on a
  page that is open for the whole call, so an agent can leave the roster or
  the call can end between the render and the click. Those are real runtime
  outcomes, not caller bugs.

  Two assigns are read, and both surfaces carry them:

    * `:invitable_agents` — the server-built CLICKABLE list this socket just
      rendered. The agent id is resolved against it rather than against the
      `agents` table, so a forged or stale `agent-id` is a miss (the
      catch-all flash), never a cross-space reach. An agent that
      `MeetingLive.invite_rows/2` lists as `:incapable` or `:in_call` is not
      in this list, which is what makes "not offered" hold on the server and
      not only in the markup.
    * `:current_user_record` — the viewer, seeded by `ShellLive`'s on_mount
      on both views; `Meetings.invite_agent/3` authorizes it.

  `space_id` is the meeting's chat space. The caller owns what happens to
  its roster afterwards: `MeetingLive` runs `refresh_participants/1`, which
  reads its own `:meeting` assign and so cannot live here.

  Since task 01a05553 stage 2 the click also ADDS the agent to that space
  when it is not already a member — see `ensure_agent_in_space/3` for the
  ordering and the authorization it is gated on. An agent that is already a
  member takes the identical path it took before.

  ## A failed invite that DID add the agent says so (task 01a06e39)

  The space write and `Meetings.invite_agent/3` are sequenced, not wrapped in
  a transaction, so a `chat_participants` row written by the step above
  survives an invite that then fails its own voice pre-flight — the common
  case being `:voice_runtime_offline`, since a voice-capable-but-disconnected
  agent is `join_capability/1` `:capable` and therefore still gets a button.
  The operator saw only an error and could not know the agent had just
  joined the space's chat, where it now has presence, attention routing and
  message visibility.

  **The membership is kept and disclosed, not rolled back.** Three reasons,
  in order of weight:

    1. `Chat.add_space_agent/3` emits `[:platform, :chat,
       :agent_roster_changed]` telemetry and TWO PubSub broadcasts from
       inside itself. `Ecto` can roll back the row; it cannot roll back a
       broadcast every open shell has already acted on, nor an audit-shaped
       telemetry event. A transaction here would trade a visible surprise
       for an invisible one — subscribers left showing a member that no
       longer exists — which is the same defect one layer down.
    2. Chat membership is not voice-gated anywhere else in the system.
       `Federation.auto_roster_federated_agent/1` adds a linked agent to
       every channel space with no capability check at all, and
       `ControlCenterLive` does the same on operator action. Making THIS
       path voice-gated would make it the only one, and would contradict
       task 01a06686's finding that the brain can be online and answering
       chat while the mouth is down.
    3. The membership read comes first, so a retry after the worker is up
       reaches the right end state with no duplicate row. Rolling back
       would delete that property and make the second click re-do work the
       first click already did correctly.

  So the remedy is copy, and the copy is CONDITIONAL on this click having
  actually written the row: `membership_note/1` is appended only for
  `:added`, never for `:unchanged`. An unconditional note would be a fresh
  false statement for the already-a-member case, i.e. the same class of
  defect in a new place.

  Because an `else` clause cannot see the bindings of its own `with`, the
  chain below stops at resolution and hands off to
  `invite_resolved_agent/3`, which keeps `agent` and the membership outcome
  in scope for the flash.

  The success flash says "Invited", not "is joining" (task 01a0554f). A
  successful return from `invite_agent/3` means the join was BROADCAST, and
  `Phoenix.Endpoint.broadcast/3` returns `:ok` into a topic with no
  subscriber just as readily as into a live one — the hazard
  `Meetings.invite_agent/3` documents at length. Arrival is reported by the
  `{:agent_join_failed, _}` path and by the participant rail when the worker
  actually publishes.
  """
  @spec invite_agent_into_call(Phoenix.LiveView.Socket.t(), binary() | nil, binary()) ::
          Phoenix.LiveView.Socket.t()
  def invite_agent_into_call(socket, space_id, agent_id) do
    # Resolution only. Every step here fails as `nil` or a non-binary, so the
    # single `else` is the catch-all it always was; the reason-specific
    # flashes moved to `invite_error_flash/2` with the mutations that can
    # produce them.
    with space_id when is_binary(space_id) <- space_id,
         %Agent{} = agent <-
           Enum.find(socket.assigns[:invitable_agents] || [], &(&1.id == agent_id)),
         %Room{} = room <- Meetings.get_active_room(space_id) do
      invite_resolved_agent(socket, room, agent)
    else
      _ -> put_flash(socket, :error, not_invitable_flash(socket, agent_id))
    end
  end

  # A stale client can still post an invite for a row the rail now draws
  # disabled. For a chat-only agent (task 01a23353) say why; anything else
  # keeps the catch-all.
  defp not_invitable_flash(socket, agent_id) do
    case Enum.find(socket.assigns[:invite_rows] || [], &(&1.agent.id == agent_id)) do
      %{reason: :chat_only, agent: agent} -> invite_error_flash(agent, {:error, :chat_only})
      _ -> "That agent could not be invited."
    end
  end

  # The two mutating steps, in the order `ensure_agent_in_space/3` documents,
  # with the membership outcome carried forward so a failure can report what
  # the click already did. `agent` stays in scope, which is why the flash no
  # longer has to re-find it in `:invitable_agents`.
  defp invite_resolved_agent(socket, %Room{} = room, %Agent{} = agent) do
    actor = socket.assigns[:current_user_record]

    case ensure_agent_in_space(room, agent, actor) do
      {:ok, membership} ->
        options =
          Platform.Meetings.CohostProfile.invitation_options(
            socket.assigns[:show_cohost?],
            socket.assigns[:cohost_profile]
          )

        case Meetings.invite_agent(room, agent, actor, options) do
          {:ok, _participant} ->
            put_flash(socket, :info, invite_flash(agent, room, socket.assigns[:user_id]))

          error ->
            put_flash(
              socket,
              :error,
              invite_error_flash(agent, error) <> membership_note(membership)
            )
        end

      # The space write itself failed, so nothing was written and there is
      # nothing to disclose — `:unchanged`, not a bare `""`, so a future
      # third outcome cannot silently default to silence.
      error ->
        put_flash(socket, :error, invite_error_flash(agent, error) <> membership_note(:unchanged))
    end
  end

  defp invite_error_flash(%Agent{}, {:error, :forbidden}),
    do: "You do not have permission to invite an agent here."

  # Task 01a23353: refused by `AgentCapabilities.can_join_call/2` before any
  # roster row or dispatch.
  defp invite_error_flash(%Agent{} = agent, {:error, :chat_only}),
    do: "#{agent.name || agent.slug} is text only and can't join calls."

  defp invite_error_flash(%Agent{} = agent, {:error, :sender_only}),
    do: "#{agent.name || agent.slug} only sends meeting invites and can't join calls."

  # Distinguished from the catch-all because it is the one failure a human can
  # act on: the agent is real and on the roster, but no runtime is connected
  # to it, so nothing could receive the join. Before task 01a04f31 this case
  # returned `{:ok, participant}` and flashed success.
  defp invite_error_flash(%Agent{}, {:error, :no_runtime}),
    do: "That agent has no connected runtime, so it cannot join the meeting."

  # Task 01a06686: the agent's voice worker has its own runtime row, and it is
  # that row — not the brain — that is not connected. Named apart from
  # `:no_runtime` because the remedy differs: the brain may be online and
  # answering chat while the mouth is down.
  defp invite_error_flash(%Agent{} = agent, {:error, :voice_runtime_offline}),
    do: "#{agent_label(agent)}'s voice worker is offline, so it cannot join the meeting."

  defp invite_error_flash(%Agent{}, _other), do: "That agent could not be invited."

  # Task 01a06e39. Appended ONLY when this click wrote the row; see the
  # moduledoc of `invite_agent_into_call/3` for why the row is kept rather
  # than rolled back, and why an unconditional note would be its own defect.
  defp membership_note(:added) do
    " It was added to the meeting chat space, so once that is fixed one more click is all it needs."
  end

  defp membership_note(:unchanged), do: ""

  # Task 01a05553 stage 2: the click is the whole intention. Before this, an
  # agent the list offered but that held no `chat_participants` row on the
  # meeting's space could not be invited at all —
  # `Meetings.invite_agent/3` resolves the agent through that space, so the
  # click died in the catch-all flash and the human was sent off to add the
  # agent by hand. Stage 1 made those agents VISIBLE (`:in_space?` on the
  # row); this makes the button finish the job.
  #
  # ORDER IS LOAD-BEARING and cannot be reversed: the space row must exist
  # before `invite_agent/3` runs, because that is what it resolves against.
  #
  # AUTHORIZATION. `Chat.add_space_agent/3` authorizes NOTHING — it is a
  # bare idempotent insert (`Platform.Chat`, `add_space_agent/3`). Adding an agent
  # to a space is a real mutation, so it is gated HERE on
  # `SpaceAccess.authorize_writer/2` — the exact check, on the exact space,
  # that `Meetings.invite_agent/3` itself runs as the first step of its own
  # `with`. A viewer who may not invite therefore may not add either, and
  # `{:error, :forbidden}` reaches the same permission flash it always did.
  # The check runs BEFORE the insert; swapping those two lines is a
  # privilege escalation, not a refactor.
  #
  # A membership read first, so an agent that is already in the space takes
  # exactly the path it took before this task: no insert, no
  # `broadcast_roster_changed/3`, no extra authorization round-trip.
  #
  # Task 01a06e39 turned the `:ok` into `{:ok, :added | :unchanged}`. The
  # caller needs to distinguish them because a later failure has to say
  # whether THIS click granted the membership, and "is a member now" cannot
  # answer that — it is true in both branches by the time the invite fails.
  @spec ensure_agent_in_space(Room.t(), Agent.t(), SpaceAccess.actor()) ::
          {:ok, :added | :unchanged} | {:error, term()}
  defp ensure_agent_in_space(%Room{} = room, %Agent{} = agent, actor) do
    if Chat.get_agent_participant(room.space_id, agent.id) do
      {:ok, :unchanged}
    else
      with {:ok, _writer} <- SpaceAccess.authorize_writer(room.space_id, actor),
           {:ok, _entry} <- Chat.add_space_agent(room.space_id, agent.id) do
        {:ok, :added}
      end
    end
  end

  # Task 01a06925 stage 3, moved here verbatim by task 01a0691d stage 1 when
  # the invite body left `MeetingLive`. Runs only AFTER `invite_agent/3` has
  # delivered the join, and can only ever lengthen the success flash: the
  # roster row that makes the page show the inviter as present is written
  # server-side before the browser connects, so this asks LiveKit who is
  # actually in the media room and says so — the one fact the 21:16Z incident
  # could not be diagnosed from the page without. `:unavailable` keeps the
  # copy as it was; a diagnostic never turns a delivered invite into an error.
  defp invite_flash(agent, room, user_id) do
    base = "Invited #{agent.name} — waiting for it to join."
    presence = Meetings.media_room_presence(room.livekit_room_name, "user:#{user_id}")

    Logger.info(
      "[Meetings] invite agent=#{agent.slug} room=#{room.livekit_room_name} " <>
        "sfu=#{sfu_summary(presence, "user:#{user_id}")}"
    )

    case presence do
      :unavailable ->
        base

      %{viewer_present?: true, others: others} ->
        base <> " LiveKit sees you and #{length(others)} other(s) in the media room."

      %{viewer_present?: false} ->
        base <>
          " LiveKit does not see you in the media room yet; the agent will be speaking to nobody. Check your call connection."
    end
  end

  defp sfu_summary(:unavailable, _viewer), do: "unavailable"

  defp sfu_summary(%{viewer_present?: present?, others: others}, viewer) do
    case if(present?, do: [viewer | others], else: others) do
      [] -> "(nobody)"
      identities -> Enum.join(identities, ",")
    end
  end

  # How an agent is named in a flash. A blank name would otherwise produce
  # "'s voice worker is offline"; the fallback is the same wording the
  # catch-all uses, so the sentence reads as one voice either way. Task
  # 01a06e39 replaced the previous `voice_offline_agent_name/2`, which had to
  # re-find the agent in `:invitable_agents` because the old `else` clause
  # could not see the `with` bindings.
  defp agent_label(%Agent{name: name}) when is_binary(name) and name != "", do: name
  defp agent_label(%Agent{}), do: "That agent"

  defp do_join(socket), do: socket |> attempt_join() |> elem(1)

  # `{:refused, socket}` when the join gate (or a missing input) stopped it
  # before any write: the socket is byte-identical. `{:attempted, socket}` for a
  # join that reached `Meetings.join_for_user/3`, which may already have
  # written when it errors.
  defp attempt_join(socket) do
    # Stage 4 (task 019e2d1a) bugfix: the participant-row check used to
    # gate this `with`, which meant a fresh user — one who has never
    # touched the meeting's bound chat space and therefore has no
    # `:current_participant` assign — silently no-op'd here. The
    # Membership bridge then never ran, the LiveKit join never fired,
    # and the e2e reviewer saw `data-gallery-tile-count='0'`.
    #
    # The fix inverts the guard: we require `user_id` (always present
    # for authenticated mounts) + `:active_space`, then call
    # `Membership.ensure_chat_space_participant/3` FIRST. That call is
    # the canonical insert path AND a find-or-insert, so it doubles as
    # the participant resolver — its return value becomes the
    # `:current_participant` assign for the rest of the lifecycle.
    # Only after that do we mint the LiveKit token and push to the JS
    # hook.
    #
    # The sequence itself (gate, participant row, room, activation, live
    # participant row, token) is `Meetings.join_for_user/3`, shared with the
    # native app's join (task 01a10db7). This function keeps only what is
    # LiveView-specific: assigns, the `join-meeting` push, the call shell
    # and the `MeetingState` broadcasts.
    with space when not is_nil(space) <- socket.assigns[:active_space],
         user_id when is_binary(user_id) <- socket.assigns[:user_id],
         nil <- call_elsewhere(user_id, space.id),
         display_name = resolve_display_name(socket),
         # Who holds the call, kept on the live participant row so a
         # LiveKit reconnect after the release restores the same kind
         # (task 01a2bd9f): the web, unless this join keeps the phone's.
         holder = if(socket.assigns[:join_keeps_native] == true, do: :native, else: :web),
         {:ok, %{token: token, room: room, participant: participant}} <-
           Meetings.join_for_user(space.id, user_id, display_name, holder: holder) do
      # ONE lookup, three consumers. The mini-bar's Return-to-call deep
      # link needs the slug; the call shell needs the whole row (its id
      # is the PubSub topic and the key to every rail-facing query); and
      # the native app's hand-off needs the id (task 01a10db7 stage 3).
      # Two `get_live_meeting_for_space/1` calls a few lines apart could
      # also return two DIFFERENT rows if a meeting flipped live between
      # them, which is how a rail ends up hydrated for a meeting the
      # slug does not point at.
      live_meeting = Meetings.get_live_meeting_for_space(space.id)

      # The native hand-off id only (task 01a2391c stage 2): a DM or group-DM
      # call is a `dm_call` row (ADR 0067) that `live_meeting` never is. The
      # call shell and the deep-link slug below keep `live_meeting` (nil in a
      # DM), because a dm_call has no /meetings page.
      call_meeting = live_meeting || Meetings.get_live_dm_call_for_space(space.id)

      # Before the pipeline below: its `join-meeting` payload reads the
      # pair from `socket`.
      socket = drop_stale_seeded_intent(socket, call_meeting)

      socket =
        socket
        |> assign(:current_participant, participant)
        |> assign(:in_meeting, true)
        # A join (explicit, a reconnect restore, or a banner tap that
        # restored a held call) shows the call view. Minimizing closes it;
        # see `set_call_view/2`.
        |> set_call_view(true)
        # The call view's title: the channel, or the DM's other person.
        |> assign(:call_name, call_name(space, user_id))
        # The space and room this call was joined in. `:active_space` can
        # move during the call; a rejoin token must follow the call.
        |> assign(:call_space_id, space.id)
        |> assign(:call_room_name, room.livekit_room_name)
        |> assign_roster(space.id)
        |> hold_roster_topic(space.id)
        |> push_event("join-meeting", %{
          token: token,
          url: Meetings.livekit_url(),
          room_name: room.livekit_room_name,
          space_slug: space.slug,
          # The state to ENTER the room with (task 01a07410 stage 4): the
          # same assigns the top-bar toggles flip, read at push time, so a
          # mic muted before Join stays muted through the connect.
          mic_enabled: socket.assigns.mic_enabled,
          camera_enabled: socket.assigns.camera_enabled,
          # The live meeting this space is holding (a DM call included), or
          # nil for a chat quick-meet with no meeting row. Inside the Burrow iOS app,
          # `meeting_client.js` hands a non-nil id to the native call
          # (`SuiteMeetings.join`) instead of opening its own Room; nil keeps
          # the web path. Only a LIVE meeting is offered: the native join
          # refuses an ended one.
          meeting_id: call_meeting && call_meeting.id
        })

      # The call kind and its meeting slug (task 01a2ba9f stage 1). Only a
      # live `meetings` row has a slug; a channel quick call and a DM call
      # have none, and the CHANNEL slug is not one (it sent the banner to
      # `/meetings/general`, "Meeting not found.").
      {call_kind, meeting_slug} =
        case live_meeting do
          %{slug: slug} when is_binary(slug) -> {:meeting, slug}
          _ -> {chat_call_kind(space), nil}
        end

      socket =
        socket
        |> assign(:held_tab_report, nil)
        |> join_call_shell(live_meeting)
        |> hold_dm_call_topic(if(is_nil(live_meeting), do: call_meeting))
        |> PlatformWeb.ChatLive.MeetingServiceHooks.enter(room)

      MeetingState.broadcast_joined(
        user_id,
        space.id,
        call_name(space, user_id),
        space.slug,
        meeting_slug,
        call_kind,
        native: socket.assigns[:join_keeps_native] == true
      )

      # A fresh bar mount that just adopted us on `:meeting_joined` has no
      # mic/camera signal yet — emit the initial truth (both enabled per
      # `reset_meeting_state/1` on a first join; the committed pair
      # `seed_media_intent/1` restored on a reconnect join) so consumers
      # don't render a stale snapshot. This also re-caches the pair onto
      # the row `broadcast_joined/5` just rewrote.
      # `:meeting_left` on leave already drives consumers to reset, so we
      # do NOT emit a media_state event from `reset_meeting_state/1`.
      MeetingState.broadcast_media_state(user_id, %{
        mic_enabled: socket.assigns.mic_enabled,
        camera_enabled: socket.assigns.camera_enabled
      })

      {:attempted, socket}
    else
      # Refusal, not failure. `Meetings.join_for_user/3`'s gate already emitted the
      # access_blocked telemetry; this arm exists so the refusal does not
      # land in the "meeting_join failed" warning stream below, and so the
      # socket comes back byte-identical to the one that went in — no
      # participant row, no room, no token, no push_event, no broadcast.
      # A partial join (row written, token withheld) would be worse than
      # none: the roster would show a person who is not in the call.
      {:error, :join_not_permitted} ->
        {:refused, socket}

      # The call toggle (task 01a1b8a5 stage 4): the meeting this space
      # backs has its call off. Nothing was written, so it is a refusal
      # (the write throttle takes no slot); say why.
      {:error, :call_disabled} ->
        {:refused,
         Phoenix.LiveView.put_flash(
           socket,
           :error,
           "The organizer turned the Burrow call off for this event."
         )}

      {:error, reason} ->
        Logger.warning("[ChatLive] meeting_join failed: #{inspect(reason)}")
        {:attempted, socket}

      nil ->
        {:refused, socket}

      # One call at a time: the person is still in a call in another space.
      # A second join would open a second Room and a second participant row,
      # and the first row would never close (task 01a2ba9f stage 4 review).
      # Nothing is written; the Call buttons that led here are hidden too.
      %{space_id: _} = held ->
        {:refused,
         socket
         |> assign(:call_elsewhere, true)
         |> assign(:call_elsewhere_held, held)
         |> Phoenix.LiveView.put_flash(:error, in_another_call_message(held))}

      _ ->
        {:refused, socket}
    end
  end

  # Pick the best available display name without depending on a
  # pre-existing participant row. Order of preference:
  #   1. existing `:current_participant.display_name` (set by MeetingLive
  #      mount when the viewer already had a row),
  #   2. `:current_user_display_name` if the host LV bothered to assign one,
  #   3. the real user's `name`, then `email`, looked up by `:user_id`,
  #   4. a neutral `"Guest"` default.
  #
  # This name is handed to LiveKit as the token `name` grant (do_join/1),
  # so the published video tile shows the real name in the sub-second
  # window BEFORE the `participant_joined` webhook lands and the rail
  # re-resolves from the DB row. Returning "User" here would leak that
  # literal onto the tile, which is exactly the bug v2 closes — so this
  # falls all the way through to the user's name/email first.
  defp resolve_display_name(socket) do
    cond do
      is_binary(name = participant_display_name(socket.assigns[:current_participant])) and
          name != "" ->
        name

      is_binary(name = socket.assigns[:current_user_display_name]) and name != "" ->
        name

      is_binary(name = user_name_or_email(socket.assigns[:user_id])) and name != "" ->
        name

      true ->
        "Guest"
    end
  end

  defp participant_display_name(%{display_name: name}), do: name
  defp participant_display_name(_), do: nil

  defp user_name_or_email(user_id) when is_binary(user_id) do
    case Accounts.get_user(user_id) do
      %{name: name} when is_binary(name) and name != "" -> name
      %{email: email} when is_binary(email) and email != "" -> email
      _ -> nil
    end
  end

  defp user_name_or_email(_), do: nil

  # ── Call shell (task 01a05b14 stage 6) ───────────────────────────────────
  #
  # The quickmeet panel renders `CallShell.call_rail/1`, the same rail
  # `/meetings` renders. The MARKUP was never the hard part — before
  # this stage `attach/2` assigned no meeting id, no agent activity, no
  # candidates and no tab, so there was simply nothing for a rail to
  # read. These helpers are that missing data plane.
  #
  # `assign_new/3` throughout, and that is load-bearing rather than
  # stylistic: `MeetingLive` assigns `:agent_activity`,
  # `:active_meeting_tab`, `:agents_by_id` and the candidate board
  # BEFORE it calls `attach/2`. Plain `assign/3` here would blank every
  # one of them on `/meetings` — a silent regression of stages 2-5 that
  # no quickmeet test would ever see.
  defp assign_call_shell_defaults(socket) do
    socket
    |> assign_new(:quickmeet_meeting_id, fn -> nil end)
    |> assign_new(:quickmeet_meeting, fn -> nil end)
    |> assign_new(:quickmeet_rail_open, fn -> false end)
    |> assign_new(:active_meeting_tab, fn -> "people" end)
    |> assign_new(:agent_activity, fn -> AgentActivity.new() end)
    # The clock `<.participant_rail>` ages against (task 01a06e07 stage 3).
    # `assign_new` so `/meetings` — which seeds this itself before calling
    # `attach/2` — is not overwritten, matching every other assign in this
    # function.
    |> assign_new(:agent_activity_now, fn -> DateTime.utc_now() end)
    |> assign_new(:agents_by_id, fn -> %{} end)
    |> assign_new(:meeting_candidates, fn -> [] end)
    |> assign_new(:meeting_candidates_closed, fn -> [] end)
    # Seeded HERE and not only in `MeetingLive` (task 01a07410 stage 2).
    # The quickmeet renders the same `CallShell.call_rail/1` from this
    # socket, so a `:soonest_candidate` that only existed on `/meetings`
    # would be a missing assign on the chat surface the moment anything
    # reads it. `assign_candidate_board/2` re-derives it on join.
    |> assign_new(:soonest_candidate, fn -> nil end)
    |> assign_new(:meeting_candidate_events, fn -> %{} end)
    |> assign_new(:candidate_error, fn -> nil end)
    |> assign_new(:candidate_order, fn -> nil end)
    |> assign_new(:speaking_identities, fn -> MapSet.new() end)
    |> assign_new(:muted_identities, fn -> MapSet.new() end)
    |> assign_new(:camera_off_identities, fn -> MapSet.new() end)
    |> MeetingHumanInvite.seed()
  end

  # Hydrate the rail for the meeting this socket just joined.
  #
  # NO-OP when `:meeting` is assigned. That assign is `MeetingLive`'s
  # and only `MeetingLive`'s, so it is the exact discriminator for "this
  # socket is /meetings, which already did all of this at
  # handle_params". Without the guard, `/meetings` auto-join (which runs
  # through `do_join/1`) would subscribe to `meeting_topic/1` a SECOND
  # time from the same pid — Phoenix.PubSub then delivers every message
  # on that topic twice, which is a far worse bug than a missing rail
  # and would show up as duplicated intent rows rather than as anything
  # named "double subscribe".
  #
  # DOCUMENTED LIMITATION, not an oversight: `AgentActivity.hydrate/1`
  # restores `:computing` from the live intent queue and CANNOT restore
  # `:typing`. `:typing` is a transient keystroke toggle broadcast on
  # `chat:space:<id>`; it is written to no row, so a socket joining
  # mid-meeting has nowhere to read it back from and starts with an
  # empty `:typing` set until the next `{:agent_activity, …}` arrives.
  # A joiner therefore may not see a `Writing` badge that a socket
  # present since the start is showing. Stated here rather than papered
  # over with a fabricated default.
  defp join_call_shell(%{assigns: %{meeting: %{}}} = socket, _live_meeting), do: socket

  defp join_call_shell(socket, %{id: meeting_id} = live_meeting) when is_binary(meeting_id) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Platform.PubSub, MeetingsPubSub.meeting_topic(meeting_id))

      # THE QUICKMEET'S HALF OF THE TWO-SURFACE TICK (task 01a06e07 stage
      # 3, correction 1). Without this the rail's markup still renders
      # `Thinking · Ns`, but `N` is computed once at this render and never
      # again — a frozen counter that LOOKS live and is not, and the 120s
      # ceiling never fires because nothing ever asks `resolve_at/2` again
      # either. `/meetings`'s half of this loop is armed in
      # `MeetingLive`'s own `:show`/guest join paths; this function is the
      # ONLY place a genuine quickmeet join runs (the `%{meeting: %{}}}`
      # clause above is `/meetings`, which never reaches here), so one
      # `Process.send_after/3` per real quickmeet join is correct, not a
      # duplicate of anything /meetings arms. `handle_info/2` below
      # re-arms itself every tick, so this is only ever the FIRST one.
      schedule_agent_activity_tick()
    end

    participants = socket.assigns[:meeting_participants] || []

    socket
    |> assign(:quickmeet_meeting_id, meeting_id)
    |> assign(:quickmeet_meeting, live_meeting)
    |> assign(:active_meeting_tab, socket.assigns[:active_meeting_tab] || "people")
    |> assign(:agent_activity, AgentActivity.hydrate(meeting_id))
    |> assign(:agents_by_id, PlatformWeb.MeetingLive.load_agents_by_id(participants))
    |> PlatformWeb.MeetingLive.assign_candidate_board(meeting_id)
  end

  # No live `meetings` row for this space — the room came up through raw
  # LiveKit. The panel still renders; the rail shows the server-presence
  # roster and empty Canvas/Transcript panes, which is the truth.
  defp join_call_shell(socket, _live_meeting), do: socket

  # Symmetric teardown. Unsubscribing matters: without it a user who
  # leaves and rejoins subscribes twice, and the third join thrice.
  # Guarded on our OWN assign, so a `/meetings` socket — which never set
  # it — cannot unsubscribe the topic `MeetingLive` still depends on.
  defp leave_call_shell(socket) do
    case socket.assigns[:quickmeet_meeting_id] do
      meeting_id when is_binary(meeting_id) ->
        if connected?(socket) do
          Phoenix.PubSub.unsubscribe(Platform.PubSub, MeetingsPubSub.meeting_topic(meeting_id))
        end

        socket
        |> assign(:quickmeet_meeting_id, nil)
        |> assign(:quickmeet_meeting, nil)
        |> assign(:quickmeet_rail_open, false)
        |> assign(:agent_activity, AgentActivity.new())
        |> assign(:agents_by_id, %{})
        |> assign(:meeting_candidates, [])
        |> assign(:meeting_candidates_closed, [])
        |> assign(:soonest_candidate, nil)
        |> assign(:meeting_candidate_events, %{})

      _ ->
        socket
    end
  end

  # The DM call's meeting topic (task 01a2391c stage 3), held for as long as
  # the CALL lasts so the caller's chat can toast a decline or a missed ring.
  # Only for a `dm_call` row (`live_meeting` is nil in a DM); a real meeting
  # already holds the topic through `join_call_shell/2`. A rejoin of the
  # same call does not subscribe twice; a different call drops the old one
  # first. Released by `release_dm_call_topic/1` on leave.
  defp hold_dm_call_topic(socket, %{id: meeting_id, kind: "dm_call"})
       when is_binary(meeting_id) do
    case socket.assigns[:dm_call_meeting_id] do
      ^meeting_id ->
        socket

      _ ->
        socket = release_dm_call_topic(socket)

        if connected?(socket),
          do: Phoenix.PubSub.subscribe(Platform.PubSub, MeetingsPubSub.meeting_topic(meeting_id))

        assign(socket, :dm_call_meeting_id, meeting_id)
    end
  end

  defp hold_dm_call_topic(socket, _meeting), do: socket

  defp release_dm_call_topic(socket) do
    case socket.assigns[:dm_call_meeting_id] do
      meeting_id when is_binary(meeting_id) ->
        if connected?(socket),
          do:
            Phoenix.PubSub.unsubscribe(Platform.PubSub, MeetingsPubSub.meeting_topic(meeting_id))

        assign(socket, :dm_call_meeting_id, nil)

      _ ->
        socket
    end
  end

  # The quickmeet's hold on `space_agents:<space_id>` — the topic
  # `Chat.broadcast_roster_changed/3` publishes `{:roster_changed, _}` on, and
  # what makes the People tab's invite rows live (task 01a0691d stage 3).
  #
  # TAKEN AT JOIN, NOT AT ATTACH, and that is the confidentiality fence rather
  # than a tidiness preference. `attach/2`'s `space_ids` is
  # `Enum.map(all_spaces, & &1.id)` (`chat_live.ex:721`) — an internal viewer's
  # rail is workspace-wide (`Chat.list_spaces/1` applies no membership
  # filter), so subscribing that set would hold a roster topic for channels
  # this viewer never joined, which is the 01a011e6 fence open.
  # `presence_subscribe_space_ids/2`, which the adjacent presence line uses,
  # would NOT have closed it either: it intersects only for EXTERNAL users and
  # returns its input unchanged for internal staff (`chat_live.ex:138-147`).
  #
  # `do_join/1` has already run `Meetings.join_for_user/3` (its join gate
  # and `ensure_chat_space_participant/3`) by the time this is called, so
  # participation in this one space is proven rather than assumed — and one
  # space is all the fold can use: `maybe_refresh_roster/2` acts only on the
  # space the viewer is in a call on.
  #
  # `:quickmeet`, not `:meeting`: `/meetings` auto-joins through `do_join/1`
  # too, and `MeetingLive` holds this topic as `:meeting` for as long as the
  # PAGE is open. One shared atom would make the release below — which fires
  # when the CALL ends — drop the hold that page still needs.
  #
  # NO-OP ON `/meetings`, on the same `:meeting`-assign discriminator
  # `join_call_shell/2` uses two functions down: that surface auto-joins
  # through `do_join/1` too, and it holds this topic for as long as the PAGE is
  # open rather than for as long as the CALL lasts — a viewer who leaves the
  # call but stays on `/meetings` still has a People tab that must follow the
  # roster. Without the guard the two holds overlap, and the overlap is not
  # merely redundant: it hid MeetingLive's own hold from this stage's mutation
  # run (dropping it left T3.1 green, because the quickmeet hold this function
  # took on the same pid was still delivering).
  defp hold_roster_topic(%{assigns: %{meeting: %{}}} = socket, _space_id), do: socket

  defp hold_roster_topic(socket, space_id) when is_binary(space_id) do
    if connected?(socket) do
      SpaceTopics.hold_agents(socket, space_id, :quickmeet)
    else
      socket
    end
  end

  # Symmetric teardown, by owner rather than by id. `release_all_agents/2`
  # because the space this socket joined on is not reliably in scope on every
  # leave path (`:active_space` can have moved), and a targeted release that
  # misses is a leak that still reads as "we release". Only `:quickmeet`'s own
  # holds are dropped, so on `/meetings` `MeetingLive`'s `:meeting` hold
  # survives.
  defp release_roster_topic(socket) do
    SpaceTopics.release_all_agents(socket, :quickmeet)
  end

  defp reset_meeting_state(socket) do
    socket
    |> leave_call_shell()
    |> release_dm_call_topic()
    |> release_roster_topic()
    |> PlatformWeb.ChatLive.MeetingServiceHooks.leave()
    |> assign(:in_meeting, false)
    |> set_call_view(false)
    |> assign(:call_space_id, nil)
    |> assign(:mounted_call_space_id, nil)
    |> assign(:call_room_name, nil)
    |> assign(:speaking_identities, MapSet.new())
    |> assign(:muted_identities, MapSet.new())
    |> assign(:camera_off_identities, MapSet.new())
    |> assign(:mic_enabled, true)
    |> assign(:camera_enabled, true)
    |> assign_native_call_defaults()
    |> assign_screen_share(false)
  end

  # ── The call view and its Return-to-call target (task 01a2ba9f stage 1) ──

  @doc """
  Open or minimize the in-chat call view (`:call_view_open`), and recompute
  the shell's `:in_call_room` so the banner hides exactly while the view
  is up in the call's own chat.
  """
  @spec set_call_view(Phoenix.LiveView.Socket.t(), boolean()) :: Phoenix.LiveView.Socket.t()
  def set_call_view(socket, open?) when is_boolean(open?) do
    socket
    |> assign(:call_view_open, open?)
    |> PlatformWeb.MeetingBarPresence.refresh_in_call_room()
  end

  @doc """
  Consume `?call=open`, the banner's target for a chat or DM call
  (`PlatformWeb.MeetingBarLive.return_to_call_path/1`). Pipe ChatLive's
  `handle_params/3` result through it.

  It opens the view of a call the viewer is ALREADY in, and never joins:

    * in this space's call already (same LiveView) — open the view;
    * not in a call in this LiveView, but holding a joined call in this
      space (a `MeetingState` row for it and a live participant row: the
      banner tap from another page, which mounted a fresh ChatLive) —
      restore it the way a reconnect does (`do_join/1`), which re-adopts the
      Room the client kept connected (`meeting_client.js` adopts a
      connected Room of the same name), then open the view. This is the
      chat twin of MeetingLive's `holds_joined_call?/2` restore;
    * anything else (no call here, or someone else's call) — nothing.

  Then the parameter is removed with a replace patch, so the URL never
  carries the open state: minimizing keeps the URL, and a reload or a
  history entry must not reopen the view.
  """
  @spec apply_call_param({:noreply, Phoenix.LiveView.Socket.t()}, map(), String.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  # Every chat route also re-reads `:call_elsewhere` for the space it opened.
  def apply_call_param({:noreply, socket}, params, url),
    do: open_call_param({:noreply, assign_call_elsewhere(socket)}, params, url)

  def apply_call_param(result, _params, _url), do: result

  # A route that already redirected (a denied space) keeps its redirect. The
  # dead render leaves the parameter alone: a patch there is an HTTP
  # redirect, which would drop it before the connected mount could read it.
  defp open_call_param({:noreply, %{redirected: nil} = socket}, %{"call" => "open"}, url)
       when is_binary(url) do
    if connected?(socket) do
      socket = open_held_call_view(socket)
      {:noreply, push_patch(socket, to: without_call_param(url), replace: true)}
    else
      {:noreply, socket}
    end
  end

  defp open_call_param(result, _params, _url), do: result

  defp open_held_call_view(socket) do
    space = socket.assigns[:active_space]
    user_id = socket.assigns[:user_id]

    cond do
      is_nil(space) ->
        socket

      socket.assigns[:in_meeting] == true ->
        if socket.assigns[:call_space_id] == space.id,
          do: set_call_view(socket, true),
          else: socket

      holds_joined_call?(user_id, space.id) ->
        do_join(socket)

      true ->
        socket
    end
  end

  defp holds_joined_call?(user_id, space_id) when is_binary(user_id) do
    with %{space_id: ^space_id} <- MeetingState.get_for_user(user_id),
         %{} <- Meetings.active_participant_for_user_in_space(space_id, user_id) do
      true
    else
      _ -> false
    end
  end

  defp holds_joined_call?(_user_id, _space_id), do: false

  defp without_call_param(url) do
    uri = URI.parse(url)

    query =
      (uri.query || "")
      |> URI.decode_query()
      |> Map.delete("call")

    if query == %{}, do: uri.path, else: uri.path <> "?" <> URI.encode_query(query)
  end

  # ── One call at a time (task 01a2ba9f stage 4 review) ──────────────────

  @doc """
  The call `user_id` holds in a space OTHER than `space_id`, as its
  `MeetingState` entry, or nil. "Holds" is the banner's own test plus a
  participant row still open there, so a state entry whose row was closed
  (the LiveKit webhook after a crash) never blocks a new call.

  A fresh ChatLive (a hop through Tasks) mounts with `:in_meeting` false, so
  `:in_meeting` alone let another chat's Call open a second Room and a second
  participant row beside the first. `attempt_join/1` refuses that join and
  `assign_call_elsewhere/1` hides those Call buttons. The banner (Return to
  call, Leave) is the way to the held call.
  """
  @spec call_elsewhere(binary() | nil, binary() | nil) :: map() | nil
  defdelegate call_elsewhere(user_id, space_id), to: Meetings

  @doc """
  Assign `:call_elsewhere` (a boolean) and `:call_elsewhere_held` (the held
  call's state map, or nil) for the open space (`call_elsewhere/2`).
  MeetingLive names the held call in place of its Join.
  """
  @spec assign_call_elsewhere(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def assign_call_elsewhere(socket) do
    space_id =
      case socket.assigns[:active_space] do
        %{id: id} -> id
        _ -> nil
      end

    held = call_elsewhere(socket.assigns[:user_id], space_id)

    socket
    |> assign(:call_elsewhere, held != nil)
    |> assign(:call_elsewhere_held, held)
  end

  @doc """
  `assign_call_elsewhere/1` on a view that carries `:call_elsewhere` (one
  these hooks are attached to); any other view is returned as it is.

  `ShellLive`'s on_mount hook consumes `:meeting_joined` / `:meeting_left`
  (it halts them, ahead of every view hook), so it calls this from both:
  a join or leave on any surface re-reads whether this chat's Call hides.
  """
  @spec refresh_call_elsewhere(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def refresh_call_elsewhere(%{assigns: %{call_elsewhere: _}} = socket),
    do: assign_call_elsewhere(socket)

  def refresh_call_elsewhere(socket), do: socket

  @doc false
  def in_another_call_message(held) do
    "You're in a call #{where_held(held)}. Leave it to start another."
  end

  @doc """
  The line a meeting page shows in place of Join while the person is in a
  call elsewhere: where that call is, and that they leave it first.
  """
  @spec call_elsewhere_line(map() | nil) :: String.t()
  def call_elsewhere_line(held), do: "Leave your call #{where_held(held)} to join this one."

  @doc """
  Where the held call is, for a line that names it: "with <name>" for a DM
  or group-DM call (the banner names the other person), "in <name>" for a
  channel or a meeting.
  """
  @spec where_held(map() | nil) :: String.t()
  def where_held(%{call_kind: :dm_call, space_name: name}) when is_binary(name) and name != "",
    do: "with " <> name

  def where_held(%{space_name: name}) when is_binary(name) and name != "", do: "in " <> name
  def where_held(_held), do: "in another chat"

  # A DM or group-DM call has no `meetings` row and no /meetings page
  # (ADR 0067); everything else without a live meeting is a channel call.
  defp chat_call_kind(%{kind: kind}) when kind in ["dm", "group"], do: :dm_call
  defp chat_call_kind(_space), do: :chat_call

  @doc """
  The name the banner shows for a call in `space`: a channel's name, and
  for a DM or group DM the other person or people, as the DM list names
  them (`Chat.display_name_for_space/3`), never "Meeting".
  """
  @spec call_name(map(), binary() | nil) :: String.t() | nil
  def call_name(%{kind: kind} = space, user_id) when kind in ["dm", "group"] do
    Chat.display_name_for_space(space, Chat.list_participants(space.id), user_id)
  end

  def call_name(space, _user_id), do: space.name
end
