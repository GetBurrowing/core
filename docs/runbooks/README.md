# Runbooks

Ops-facing procedures for platform components. Each runbook is a
self-contained "how do I do X in production" doc — prereqs, commands,
rollback, verification.

## Index

- [`livekit_webhook_lan_whitelist.md`](livekit_webhook_lan_whitelist.md)
  — Traefik LAN allowlist middleware for `/api/webhooks/livekit`
  (defence-in-depth atop the JWT signature plug).
- [`livekit_key_rotation.md`](livekit_key_rotation.md)
  — Rotate `LIVEKIT_API_KEY` / `LIVEKIT_API_SECRET` in production
  without a webhook-auth outage (flag-off interim path).
- [`github_webhook_secret.md`](github_webhook_secret.md)
  — Cutover, verification, and zero-gap rotation of the HMAC secret behind
  `/api/webhooks/github` (fail-closed as of task `019f9b11`).
- [`external_users.md`](external_users.md)
  — Onboard, recover, and offboard scoped external (Globex) chat users
  (Pocket-ID OIDC + pre-staged grants, admin recovery queue, archival).
- [`onboard_tenant_org.md`](onboard_tenant_org.md)
  — Add a new client org: the `/admin/orgs` form for the row, memberships,
  and the code change its scope-rail chip and colour ramp still need
  (task `019ffe9d`). Notes that the branch creates **no** org itself.
- [`claude-channel-bridge-rollout.md`](claude-channel-bridge-rollout.md)
  — Roll the `system_event` envelope fix onto a `claude_channel` bridge, and
  read `mix platform.runtime_wake_report` (`proven` / `unproven` / `revoked`)
  without mistaking `unproven` for a defect count.
- [`code-mode-experiment-rollout.md`](code-mode-experiment-rollout.md)
  — After the task `01a114a8` deploy: grant `code_mode`, create and start the
  `dispatch.code_mode` experiment for five agents, install the usage hook per
  host, the dsh and Oddjob follow-ups, and how to read `code_mode_report`.
- [`codex-leaving-credits.md`](codex-leaving-credits.md)
  — Get a Codex agent out by hand when it still has its Burrow credits login:
  the agent host refused to start it (`credits_login_left`), or the host is
  older than task `01a2a006`.
- [`burrow-rename-deferred.md`](burrow-rename-deferred.md)
  — The ledger of `suite`-named identifiers the Burrow rename (task
  `01a14ba9`) keeps on purpose, each with its reason and removal condition.
- [`federation-two-install-rig.md`](federation-two-install-rig.md)
  — Two dev installs on the test-rig host pair, share a channel, exchange messages both
  ways, catch up after one goes offline and stop after a unilateral revoke
  (ADR 0054, task `01a199b2`). States where the catch-up cursor lives.
- [`installer-postgres-image-upgrade.md`](installer-postgres-image-upgrade.md)
  — Move an installer-rendered install's `core-postgres` to a new pg16 digest
  on purpose: registry-read digest, backup and restore drill, C library and
  collation-version check, `REINDEX` and `REFRESH COLLATION VERSION`
  (task `01a2557e`). Why the image is pinned, and why an existing install
  keeps its running database image (with one notice) until this is done.
- [`installer-updater-refresh.md`](installer-updater-refresh.md)
  — Move an existing install onto a current host updater once: fetch
  `bootstrap.sh` at a named core commit and check its sha256 (never pull the
  image for it), dry run, apply, read `updater.version` and `last_prune`
  (task `01a25c59`). How the render's updater stub and self-update interact
  with it, and what to do on a 100% full disk.
- [`installer-chat-uploads.md`](installer-chat-uploads.md)
  — Chat uploads on an installer install: the `uploads` MANIFEST line and
  restore drill check, restoring uploads into the `core-data` volume by hand
  (uid 1000 kept), installs that bind a host folder at the uploads path, and
  the boot check's `chown` fix (task `01a15070`).
