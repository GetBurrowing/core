# ADR 0067: A DM Call Is a `meetings` Row of Kind `dm_call`

- **Status:** Accepted
- **Date:** 2026-12-15
- **Owners:** Team
- **Task:** 01a2391c-2db0-7000-8bb9-473bca403945

## Context

A call from a DM or group DM runs in the web view and never rings the other member. The native
iOS call path already exists for meetings: `Platform.Mobile.NativeCall.join/2`, the
`meeting_rings` table (`meeting_id` is a NOT NULL foreign key) and the VoIP push payload are all
keyed on a meeting id. A DM has no meeting row, so the chat call shell pushes `join-meeting` with
`meeting_id: nil`, the iOS app keeps the web path, and `Platform.Meetings.Ringing.ring_for_start/1`
is never reached (its only caller is `MeetingNotifier`, on a project topic's `:meeting_started`).

Two facts stop a DM call from simply being an ordinary meeting:

1. `meetings.project_id` was NOT NULL and `Meeting.changeset/2` requires it. DM and group-DM
   spaces are cross-org by design (`org_id` nil) and belong to no project.
2. Binding a DM call to some project would either hide it from a cross-org callee (the internal
   listing rule joins projects by the viewer's orgs) or leak it into that org's meeting lists,
   calendar, archive and scribe.

## Decision

A DM or group-DM call is an ad-hoc `meetings` row with a new column value `kind = "dm_call"`,
bound to the EXISTING DM chat space (no new chat space) with `project_id` NULL.

- **Migration** `20261215180000_add_kind_to_meetings`: `kind text NOT NULL DEFAULT 'meeting'`
  with CHECK `kind IN ('meeting', 'dm_call')`; `project_id` drops NOT NULL; CHECK
  `meetings_project_required_for_meeting` (`kind = 'dm_call' OR project_id IS NOT NULL`) keeps the
  old invariant in the database for every real meeting; CHECK `meetings_dm_call_has_no_project`
  (`kind <> 'dm_call' OR project_id IS NULL`) means a DM call can never gain a project, so no
  project-scoped read and no project move can pick one up; partial unique index
  `meetings_live_dm_call_per_space_index` on `(chat_space_id) WHERE kind = 'dm_call' AND
  status = 'live'` is the race guard for two members pressing call at once.
- **Schema:** `Meeting` gains `field :kind` (default `"meeting"`) and `dm_call_changeset/2`, which
  forces `kind = "dm_call"` and `project_id = nil` and never casts either. The slug is the row's
  own id, the rule `create_meeting/1` follows for every new meeting since core #342; it is minted
  in the changeset and never cast. `changeset/2` is unchanged, so every other create path still
  requires a project.
- **One predicate:** `Meeting.only_meetings/1` (`where m.kind == "meeting"`) is the single named
  filter every meeting surface composes. A new `from(m in Meeting)` that feeds anything a person
  reads as a meeting must pipe through it. Where the meeting is a joined binding rather than the
  root, the same predicate is written into the join's `on`.
- **One visibility clause:** `Meetings.get_meeting_for_user/2` finds a DM call for a user iff they
  are a user participant of its DM space and `Meetings.join_permitted?/2` admits them. Root admins
  and same-org non-members get the same `not_found` as a missing id. This is what lets the
  callee's native join resolve the id the ring carried.
- **Lifecycle:** `start_meeting/2`, `resume_meeting/2`, `end_meeting/1` and `cancel_meeting/2`
  broadcast nothing on a project topic for a DM call (it has no project; MeetingNotifier never
  hears of it, so no "started a meeting" push and no inbox row). `end_meeting/1` skips
  `Completion.resume/1`, and `Completion.resume/1` itself refuses a DM call: no scribe, triage,
  brief synthesis or briefing canvas.
- **New reader:** `Meetings.get_live_dm_call_for_space/1`, the same query as
  `get_live_meeting_for_space/1` for the other kind, for the callers that want the DM call
  (task stage 2).

Sibling task 01a04e9e (ad-hoc meetings in channels) is not built here; channels are untouched. The
`kind` column is the seam it extends: whoever lands second adds a kind value rather than
re-altering `project_id`.

## Every read of `Meeting` in `apps/platform/lib`, audited

Found with `git grep -n "from(m in Meeting\|from m in Meeting\|Repo.get(Meeting\|Repo.get!(Meeting\|Repo.get_by(Meeting\|Repo.one(Meeting\|join: m in Meeting\|join: m in assoc\|get_live_meeting_for_space\|meeting_id_for_space" -- apps/platform/lib`
plus every `Meetings.get_meeting(` caller, on main at 7e2bec8b3 (after core #342 and #343).
"Excluded" means the kind predicate now applies; "safe" means unchanged, with the reason.

### `Platform.Meetings` (meetings.ex)

| Site | Feeds | Verdict |
| --- | --- | --- |
| `viewer_listing_base/1`, root-admin branch | `/meetings`, calendar, `GET /api/app/meetings`, `list_meetings_in_range_for_user/4`, `get_meeting_for_user/2`, `load_meeting_for_viewer/3` (edit, cancel, delete, move) | Excluded. No join, so nothing else would drop a NULL-project row. |
| `viewer_listing_base/1`, external branch | same | Excluded. Keyed on invites, and a DM call's callees will hold invite rows (stage 2). |
| `viewer_listing_base/1`, internal branch | same | Excluded. The inner join on projects already drops it; the predicate says so. |
| `viewer_meeting_base_query/2`, both branches | `fetch_meeting_for_user/2` (the `/meetings/<slug>` route and its id fallback) | Excluded. The root-admin branch has no join; a DM call's slug is its id, so the id fallback would otherwise find it. |
| `get_meeting_for_user/2` | native app by-id reads (`NativeCall.join/2`, `leave/2`) | Listing rule excludes; one extra membership clause (above). |
| `get_live_meeting_for_space/1` | MeetingHooks join payload and call shell, `canvas_hooks.ex` meeting scope, `maybe_dismiss_meeting_inbox`, `livekit_webhook_controller.ex` room_finished, `meeting_presence_events.ex` | Excluded, so every caller is byte-identical in a DM. |
| `meeting_id_for_space/2` | transcript `meeting_id` stamping, `SpeakingWindow` | Excluded: a DM transcript keeps `meeting_id` nil, so no candidate cards, intents or summaries change. |
| `transcript_meeting_at/2` | transcript-to-meeting ownership | Excluded, same reason. |
| `list_participants_between/3`, `participants_for_transcript/1` (left joins on `chat_space_id`) | digests and transcript attendee lists with `meeting_id` / `meeting_name` | Excluded in the join `on`, so a DM participant keeps nil meeting fields. |
| `list_all_meetings_unscoped/0` | legacy unscoped index | Excluded. |
| `list_meetings_in_range/3` | unscoped calendar range | Excluded (also has no intended time by construction). |
| `list_missed_meetings/1` | missed-meeting sweep | Excluded (also never `scheduled` by construction). |
| `list_meetings_for_project/1`, `get_meeting_by_slug/2` | project pages, move collision check | Safe: keyed on `project_id`, NULL for a DM call. |
| `start_meeting/2`, `resume_meeting/2`, `end_meeting/1`, `cancel_meeting/2` broadcasts | project lifecycle topic, MeetingNotifier, meetings index | No broadcast for a DM call; `end_meeting/1` opens no completion run. |
| `can_move_meeting?/2`, `move_targets_for_user/2`, `move_meeting_for_user/3`, `commit_move/2` (core #343) | moving a meeting between projects | Refused: `can_move_meeting?/2` matches `kind: "meeting"` only; targets need a binary `project_id`; the load goes through the viewer rule; `commit_move/2` refuses a `dm_call` before any write and its UPDATE is narrowed to `kind == "meeting"`; the database refuses a DM call a project. |
| `mark_notified/1`, `mark_cancellation_notified/1`, `do_reschedule/2`, `write_edit/3`, `soft_delete/2`, `record_rsvp/3` | by-id writes | Safe: reached only with a row already loaded through the viewer rule or the notifier. |
| `meeting_live?/1`, `meeting_exists?/1`, `get_meeting/1`, `get_whiteboard/1`, intent-mute read | by-id reads | Safe: by id; inbox rows, intents and whiteboards never carry a DM call's id. |
| `call_disabled_for_space?/1` | call toggle fence | Safe: a DM call is always `call_enabled = true` (default, never cast by `dm_call_changeset/2`). |
| `active_invite_query/1`, `do_resolve_guest_short_code/1` (join on invite) | invite liveness, guest links | Safe: DM-call invites are written with no guest token or short code (stage 2); external listing is filtered above. |
| `meeting_tasks_query/1` | tasks a meeting filed | Safe: by id; a DM call files no tasks. |

### Other modules

| Site | Verdict |
| --- | --- |
| `Platform.Meetings.Completion`: `resume/1` | Refuses a DM call (`kind: "meeting"` match). |
| `Completion.transcript_changed/1` space branch, `capture_finished_for_space/1`, `input_changed/2` space branch, `sweep/0` | Excluded. |
| `Completion` by-id reads (`scribe_complete`, `triage_complete`, locks) | Safe: need a completion run, which a DM call never gets. |
| `Platform.Meetings.Archive.scoped_query/2` (meeting search and archive) | Excluded; the project join already dropped it. |
| `Archive.type_vector(:action_items)` | Safe: correlated on the outer, already-filtered row. |
| `MeetingBriefings.refresh_for_transcript/1` | Excluded. |
| `MeetingBriefings` by-id reads, `inbox_row_stale?/2` | Safe: keyed on a briefing, which a DM call never gets. |
| `Triage.meeting_ids_for_canvas/1` | Excluded, so a canvas in a DM resolves to `[]` as before. |
| `Synthesis.Context` (org join), `DemoSeed.ensure_meeting/3` (project join) | Safe: inner join on projects. |
| `Synthesis`, `SynthesisFindings`, `Synthesis.Visibility`, `IntentDispatcher`, `IntentContext`, `AssistantFallback`, `Candidates`, `ContextProviders`, `OpenQuestionClassifier` (by id) | Safe: their ids come from transcripts, intents or completion runs, none of which a DM call produces. |
| `Federation.ToolSurface.meeting_completion_access/2` | Refuses a DM call explicitly (`kind: "meeting"` match) instead of raising on `Repo.get(Project, nil)`. |
| `Federation.ToolSurface.activity_push_meeting/1` | Safe: by id, and an agent learns meeting ids from `meeting_join` payloads; a DM call's id is not offered to agents by anything in this stage. Revisit if stage 2 seats agents in DM calls. |
| `Ringing` (`get_meeting/1`) | Intended: the ring path is what stage 2 drives. |
| `MeetingCalendarController.show/2` | Safe: needs a signed `CalendarLink` token for that meeting id; nothing mints one for a DM call (no invite email, no calendar event). |
| `MeetingLive.MoveMeeting.live_now?/2` | Safe: reached only from a meeting page, which a DM call does not have. |
| `Platform.Inbox` title lookup and `restrict_space_sources/2` | Safe: keyed on existing `meeting` inbox rows; a DM call creates none (no MeetingNotifier, no InviteDelivery). Not edited. |

## Consequences

- Real meetings are unchanged: same required fields, same NOT NULL invariant (now a CHECK), same
  listings, same lifecycle broadcasts.
- The exclusion is opt-out: a future `from(m in Meeting)` that forgets `only_meetings/1` will show
  DM calls. The table above is the audit to extend; the stage-1 tests and mutation probes guard
  the root-admin listing, the space bridge, the CHECK, the membership clause and the move.
- A code rollback past this migration after DM calls exist would let the old code list them for
  root admins (it has no kind predicate). The migration itself is old-code-compatible; the data
  it allows is not visible-safe to old code.

## Addendum (task stage 2): starting, ringing and ending a DM call

Written against main 7d23285c5 merged into the task branch.

- **Start.** `Meetings.ensure_dm_call/2` (implemented in `Platform.Meetings.DmCall`) runs inside
  `Meetings.join_for_user/3`, after `activate_room_on_join/1` and before
  `upsert_live_participant/2`, so every surface that joins (web, Mac app, native app) goes
  through it. It is a no-op for any space kind but `dm` and `group`, and with meetings disabled.
  A live DM call whose room has an un-left `meeting_participants` row is reused; one whose room
  is empty is ended and replaced; otherwise a row is created with `dm_call_changeset/2`. The
  slug is the row's own id, as above: the plan's `call-<uuid>` slug predates core #342 and is
  not used. A unique-index race loser adopts the winner's row.
- **Invites.** In the same transaction, one `meeting_invites` row per other user participant
  of the space (agents and the caller excluded), written directly rather than through
  `invite_user/3`, which would run `InviteDelivery` (inbox row, alert push, invitation email)
  and the live-invite ring. Each row carries `delivered_at` and `delivery_carrier =
  "dm_call_ring"` (no CHECK constrains that column), so no delivery path claims it.
- **Ring.** Only a join that created the call rings, and only after its token step succeeded:
  `ring_for_start/1` through the existing `:ringing_module` seam. R1, R2, R4 and the busy-callee
  alert are reused unchanged. Before this stage `ring_for_start/1`'s only caller was
  `MeetingNotifier` on a project topic's `:meeting_started`; a DM call never reaches that topic.
- **Hand-off id.** `MeetingHooks.attempt_join/1` sends the DM call's id as `join-meeting`'s
  `meeting_id`; the call shell and the deep-link slug still use `get_live_meeting_for_space/1`
  (nil in a DM), because a DM call has no `/meetings` page.
- **End.** `room_finished` ends the live meeting or, failing that, the live DM call of the
  room's space. Because that webhook can be lost (and never arrives in dev), the meeting sweep
  tick (`Platform.Meetings.CompletionSweeper`, every 30 s, the scheduler that already retries
  completion runs) also calls `Meetings.end_stale_dm_calls/1`. It ends a live DM call that
  started more than `DmCall.stale_grace_seconds/0` (120 s) ago and whose space's room has no
  participant row that is un-left or left within that window.

### Decision: the installer's updater keeps holding during a live DM call

`deployment/installer/updater/burrow_update.py` `live_meetings_args/1` (and the
same query embedded in `deployment/installer/updater/bootstrap.sh`) count every `meetings` row with `status = 'live'` started within
`MEETING_STALE_HOURS` and postpone a core update while that count is non-zero. It has no kind
filter, so a live DM call holds the update as a meeting does. That is kept on purpose:

- restarting core mid-call drops the call's signalling (LiveView, ring decline/answer
  endpoints, the native join), which is the same harm the hold prevents for meetings;
- the updater is being rewritten by another task's open change, so editing the query now would
  conflict with it;
- the stale sweep above bounds how long a stuck DM call row can hold an update to the grace
  period plus one sweep tick, rather than `MEETING_STALE_HOURS`.

## Addendum (task stage 3): what a person reads about a DM call

A DM call row's stored `name` ("Call with Bob Lee") is built from the CALLER's view of the space
and is shared by everyone in the call, so a callee reading it would see their own name. No
person-facing string reads it. Every name is built for the person reading it from the space's
participants, in one place: `Platform.Meetings.DmCall.name_for_viewer/2,3`.

- **DM**: the other member as the reader's sidebar names them (`Chat.display_name_for_space/3`,
  i.e. their participant `display_name`); when that is the `"DM"` fallback, the other user's
  account name, else `"Someone"`.
- **Group DM**: the group's `name` when it is not blank, else the title the reader's sidebar
  shows (other members, comma-joined, truncated at 40 characters with `...`). CallKit has no
  subtitle, so a named group does not show who is calling.

The strings, exact (kind `dm_call` only; real meetings keep every existing string):

| Surface | Reader | Text |
| --- | --- | --- |
| VoIP `caller_name` (CallKit name, Recents) | callee | `name_for_viewer`, e.g. `Alice Park`, `Alice Park, Carol Diaz`, `Design Crew` |
| Busy alert `meeting_ring_waiting` | callee | title the same name, body `Calling you`, url `/chat/<Chat.space_path_segment(space)>` (the id for a DM) |
| Missed or declined `meeting_ring_missed` | callee | DM title `Missed call from Alice Park`, group title `Missed call in <group name>`; body `Alice Park called at 9:41 PM UTC. The call is still going. Tap to join.` while live, `Alice Park called at 9:41 PM UTC.` once ended; same url |
| `NativeCall.join/2` `meeting.name` (caller's own CallKit call, call screen, Recents, Siri donation) | joining user | `name_for_viewer` for that user, e.g. `Bob Lee` for the caller |
| Decline / missed toast in the DM chat (web, Mac) | caller only | `Bob Lee declined` / `Bob Lee missed the call` |

The caller in a notice body and the callee in the toast are named by `DmCall.member_name/2`: their
participant `display_name` in the space, else their account name.

The toast: `MeetingHooks` holds the DM call's `meeting_topic` from the join that resolved it until
the leave (`hold_dm_call_topic/2`, released in `reset_meeting_state/1`), and flashes only when the
report's `inviter_user_id` is the viewer. A report for any other meeting, and any other message on
that topic, falls through to ChatLive's catch-all `handle_info/2`.

Meeting surfaces: `test/platform/meetings/dm_call_surfaces_test.exs` renders the meetings index and
archive (meet host), the calendar week, `GET /api/app/meetings`, the inbox rows and the transcript
bridge for a live and an ended DM call, for both members, with a real meeting as the positive
control on each. No surface shows a DM call, so no surface needed the viewer-relative
`Call with <name>` fallback.

## Addendum (task stage 6): one person, two connections

The task-level review found the call ringing its own caller. A joined the DM call natively from the
iOS app and from a browser. Both connections join LiveKit as `user:<A id>`, and LiveKit allows one
participant per identity per room, so the second to arrive replaces the first with the disconnect
reason `DUPLICATE_IDENTITY`. The replaced client then reported its leave. `meeting_participants`
holds one row per (room, user), so that leave stamped `left_at` on A's only row while A's other
connection was still talking. B's join then found no active participant, `DmCall.ensure/2` ended the
call as stale, created a new one with B as caller and rang A.

### Decision: a leave that says `DUPLICATE_IDENTITY` stamps nothing

`Meetings.mark_live_participant_left/2` answers `{:error, :superseded}` and writes nothing when the
leave carries `:disconnect_reason` `DUPLICATE_IDENTITY` (`Meetings.replaced_connection?/1` accepts
`"duplicate_identity"`, `"DUPLICATE_IDENTITY"` and the wire value `2`). Every reporter passes it:

- the web client: `meeting_client.js` pushes `meeting_left` with `reason: "duplicate_identity"` for
  that Disconnected reason (`leftPayload/1`), and `MeetingHooks` hands it to
  `Meetings.leave_for_user/3`. The tab's own call UI still ends;
- the iOS app: `MeetingSession.endReason(for:)` maps LiveKit's `.duplicateIdentity` to
  `CallEndReason.replaced`, and `CallController` posts it as `disconnect_reason` on
  `POST /api/app/meetings/:id/leave` (`NativeCall.leave/3`);
- the `participant_left` webhook: its `disconnectReason`, alongside the existing sid check.

Why this over the alternatives:

- The reason is LiveKit's own statement that a newer connection with this identity is in the room.
  It needs no ordering between the two joins, the two leaves or the webhooks. The review's run shows
  why ordering is unreliable: the web tab minted its token last but connected first, so the replaced
  connection was the latest `join_for_user/3`, and "ignore a leave older than the latest join" would
  have stamped the wrong row.
- A per-connection sid would need every client to report its sid on connect (it is unknown when the
  token is minted, and dev gets no webhooks). That would be a new endpoint, and the leave would still
  depend on which report arrived first.
- Asking LiveKit for room membership in `ensure/2` (option b) only masks the bad row. The 120 s
  sweep (`end_stale_dm_calls/1`) would still end the call under A, the roster would drop A, and the
  LiveKit call would be needed on every stale decision.
- A per-row connection counter breaks on the web client's network-loss rejoin, which joins again
  without leaving, so the row would never close.

A genuinely empty call is unchanged: an ordinary leave (no reason, or any other reason) stamps
`left_at` as before, so the stale guard and the sweep still end it, and the next press creates a
fresh row and rings.

### Scope: shared code, every call kind

The collision is not DM-specific. Any call where the same user holds two connections (a channel quick
call from two tabs, a meeting joined from the app and the web) had one row closed under a live
connection: the roster dropped the person, and for a DM call the stale guard rang them. The fix is in
the shared leave path, so it covers all of these. Nothing else about meetings or channels changes:
their leaves without the reason behave exactly as before.

### Residual

An app build without this change still posts a reasonless leave when the browser replaces its
connection, so that direction stays exposed until the next app build ships. The web direction, which
is the one the review reproduced, is fixed by the server deploy alone.
