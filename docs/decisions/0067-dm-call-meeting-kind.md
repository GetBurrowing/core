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
