# ADR 0064: Support Agent Sessions, and Every Vendor Session by Invitation

- **Status:** Proposed (Question A is pending the product owner; see below)
- **Date:** 2026-12-03
- **Owners:** Team
- **Task:** 01a232d8-79a9-7000-8d00-82b308978aea (stage 3: core; stage 4: the
  installer's host side)
- **Extends:** `0059-vendor-support-access-on-hosted-installs.md` (the owner's
  switch, signed grants, sessions, the hash-chained `support.*` audit trail,
  host principals and the state file) and ADR 0056 (untrusted inbound
  sources, A.8).

## Context

ADR 0059 lets vendor support open a time-boxed `admin` or `repair` session
on a hosted install while the owner's switch is on. Its consent model is
standing: with the switch on, a validly signed grant is enough.

Vendor support now also offers a paid support visit by an AI agent that
works on the install unattended, with full access for that visit. The rule
for it (the "plumber rule"): consent is the owner's invitation, per visit;
once inside, the agent has full access with no further prompts; nobody on
the vendor side starts or watches it. The invitation must work when the
install is broken, so it is given OUTSIDE the install, on the vendor's
status page, with a code mailed to the owner.

## Decision

### One consent rule for every vendor session

A vendor session starts only from the owner's invitation for that visit.

- The signed grant body gains `invitation: {id, owner_email, invited_at}`
  (`invited_at` ISO 8601). `Platform.SupportAccess.Grant.verify/3` adds the
  refusal `invitation_required` (403) as step 8, after
  `support_access_off`; ADR 0059's steps 1-7 keep their order.
- The invitation is stored on the session (`invitation_id`,
  `invited_by_email`, `invited_at`), written into `support.grant_issued`, and
  shown on the Support card and in its history as "Invited by <owner> at
  <time>". A vendor key alone can no longer open a session.
- The switch stays and keeps "off means off": off refuses even a signed,
  invited grant. Its meaning changes from standing access to "accept support
  visits I invite". `SUPPORT_ACCESS_DEFAULT=on` still seeds new hosted
  installs on, which now means invitations work, not that the vendor may
  enter. The toggle and its audit are unchanged.
- The owner-facing sentences (`PlatformWeb.SupportAccessCopy`) are rewritten
  for invitations. They need a human's approval before they ship.

### Question A: admin and repair (pending the product owner)

ADR 0059's sessions were designed for an operator to sign in or open a
repair shell without a per-visit invitation. Under one invitation rule those
paths need an invitation too, raised from the same status-page button.

- The `agent` kind needs an invitation unconditionally.
- For `admin` and `repair` the requirement sits behind ONE switch,
  `Platform.SupportAccess.Config.operator_sessions_need_invitation?/0`
  (`config :platform, :support_access, operator_sessions_need_invitation:`),
  read only by `Grant`. Default `true`: the planner's recommendation, one
  rule for every kind.
- Answer: **pending**. If the product owner rules that operator sessions
  keep standing access, set the key to `false`; nothing else changes. This
  section records the ruling when it arrives.

### The `agent` kind

1. `support_sessions.kind` gains `agent`, with a nullable `runtime_id` (FK
   `agent_runtimes`, nilified on delete). `not_after` is the hard end; ADR
   0059's 14400 s cap applies, with no second cap.
2. An agent grant, in ONE transaction: the session's support user (as for
   `admin`, an install admin only while it has a live session), an agent and
   its runtime through `Federation.provision_agent_runtime/3` (which
   registers the runtime with `register_runtime/2`), and the session row. The
   response is `session_id`, `runtime_id`, `runtime_token` (raw, once; core
   keeps its hash), `principal` (`support-agent-<INSTALL_ID>`, the host
   principal for the agent's server user) and `not_after`.
3. Full install admin in the app (the plumber rule), EXCEPT the tools whose
   effect would outlive the session: creating runtimes or agents, creating
   API keys or tokens, changing roles and grants, and `admin_rpc` (arbitrary
   code, so any of those). `Platform.SupportAccess.AgentTools` names them,
   by an explicit list plus a noun-and-verb rule so a later tool in one of
   those families is withheld without an edit; `Access.Tools` drops them
   for a support runtime, so they are neither listed nor callable.
4. Expiry and revocation happen outside the agent. Every runtime auth path
   (the runtime socket, the MCP bearer plug, the attachment plug,
   `Federation.get_runtime_by_token/1`) and every tool authorization refuse a
   support runtime whose session has ended or passed `not_after`, checked
   against the database on each call, so expiry holds before the sweeper
   runs. Ending a session (expiry, the owner, the switch, the vendor's
   signed end) revokes the runtime (`Federation.revoke_runtime/1`), archives
   its agent, retires the support user, drops the runtime's socket and
   rewrites the state file, whose `agent_sessions` list is what the host
   principal command reads.
5. The vendor's signed `end` (`POST /api/support-access/v1/sessions/end`,
   prefix `burrow-support-end/1\n`) ends the session with reason
   `ended_by_vendor`, keeps the vendor's own reason in the audit row, and
   answers the revoke confirmation (`runtime_revoked`, `principal_removed`,
   `revoke_confirmed`); it is idempotent. The signed `record`
   (`.../sessions/record`, prefix `burrow-support-record/1\n`) returns the
   session, its invitation, its `support.*` rows (grant, tool calls, app
   actions, shell events) with whether the chain verifies, and the latest
   drift result. One prefix per action, so no signature is valid for
   another. Neither checks the switch: ending and reading must work while
   access is off. Both pass ADR 0059's refusals 1-5 (signature, install,
   window, nonce) plus `unknown_session` (404).
6. `support_inbound`: every message the support agent posts is stamped
   `metadata.source = support_inbound` in `Platform.Chat`'s post paths,
   AFTER the caller's metadata, so the runtime cannot override it. It joins
   `AttentionRouter`'s untrusted sources (ADR 0056 A.8): text from the
   session never dispatches a customer agent or fires a chat responsibility.
7. Audit through ADR 0059's path: `support.tool_call` via
   `SupportAccess.audit/2` for every tool call, ok, error or denied, written
   before the call returns: the tool name, the sha256 of its arguments and
   the outcome. Never argument values or responses.
8. UI through the existing banner and Support card. The copy names an AI
   agent. End now is on the card and, for the owner and any install admin,
   in the banner; it asks once. No consent screen inside the install: the
   invitation happened outside it.

## Consequences

- An ADR 0059 operator session without an invitation is refused while the
  Question A switch is on (the default). Its operator dashboard flows need
  the same invitation as an agent visit before they can be used.
- The state file grows two keys (`agent_principal`, `agent_sessions`) and
  stays version 1, so the repair principals reader is unaffected.
- The host side of the agent is the installer's (stage 4 of the same task,
  `deployment/installer/support/`):
  - user `burrow-support-agent`, admitted by the same principals command only
    for a live session in `agent_sessions` (never a repair session's id), with
    NOPASSWD sudo (full access: the owner invited the visit, so nothing on the
    server asks again);
  - at a session's first login, before any prompt, the shell digests the
    host's access-granting state (`support.drift_baseline`), then silently
    runs the install's `burrow-backup` (`support.backup_completed` with its
    stamp). A failed or unconfigured backup (`support.backup_failed`) refuses
    the shell. Question E was decided for `burrow-backup` because every
    hosted install has it and `bin/burrow-restore-drill` restores it; a
    provider snapshot could replace it later;
  - when core's end path rewrites the state file (and every minute), a
    systemd unit finishes each agent session that is no longer live: it kills
    what is left of it, reverts authorized_keys lines, sshd and sudoers files
    and the users and groups the session added or changed to their opening
    state (a user that cannot log in is kept and reported, so a package's
    system user survives), reports crontab, unit, login-script and container
    changes without reverting them, and writes one `support.drift` line that
    the signed record request returns. `--end-check --dry-run` prints the
    same report and changes nothing.
- The host record is tamper-evident only against root. The authoritative
  record of what the agent did on the server is captured on the vendor side,
  where the agent cannot reach it.
