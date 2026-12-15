# Refreshing the host updater on an existing install

The host updater (`/opt/burrow/bin/burrow-update`, run as root by
`burrow-updater.service`) is written by the render, and on an older install
by `updater/bootstrap.sh`. Before core task `01a25c59` nothing ever replaced
it: an install kept the updater it was created with, whatever core it ran.
Since that task the updater replaces itself from the channel release
(`self_update`, `UPDATER_VERSION` 2 and later), but an install still running
an older updater cannot do that. This runbook is the one-time root action that
moves such an install onto a current updater. It changes the server: run it
only on an install you operate, with the owner's agreement.

## When an install needs it

- Its `/health` `update` object has no `updater_version`, or its
  `/var/lib/burrow-updater/outbox/status.json` has no `updater` key. That is an
  updater older than version 2. (A core older than this change drops the key
  too, so read `status.json` on the host when in doubt.)
- Its disk is filling with core images. Updaters before task `01a25c59` kept
  every image a holding install pulled.

An install whose `updater.version` is already the merged `UPDATER_VERSION` (or
higher) does not need it: it keeps itself current.

## How the stub and self-update interact with a refresh

- **The stub.** A render that keeps its host scripts in user-data (a
  self-hosted render, or one whose images are preloaded) writes
  `bin/burrow-update` as a small stub when it knows a published core commit.
  The stub's first run downloads the full updater from that commit, checks its
  sha256, installs it and runs it. While it cannot (no network to the source),
  `status.json` shows `updater.version` 0 and `error` starting
  `updater_fetch_failed`. A refresh replaces the stub with the full updater
  directly: `bootstrap.sh` carries it embedded, so it needs no download.
- **Self-update.** From version 2 on, every run that resolves the channel tag
  reads the release's `burrow.updater.sha256` label and installs a strictly
  newer updater from the release's source commit. It runs while an install is
  holding a release and whether or not automatic updates are on; it never runs
  on the `pinned` channel and never downgrades. So after one refresh, later
  updater fixes arrive on their own.
- **A re-render** writes the render's updater (or stub) back. Its next run
  self-updates again; no refresh is needed.

## Fetch bootstrap.sh (never pull the image for it)

Take the core commit that carries the updater you want (the merge commit of
the change, or any later commit on `main`) and the sha256 of `bootstrap.sh`
at that commit, read from a trusted checkout:

```sh
git show <commit>:deployment/installer/updater/bootstrap.sh | sha256sum
```

On the server, as root, fetch exactly that file and check it:

```sh
COMMIT=<40-hex core commit>
SHA256=<the sha256 above>
curl -fsSL --proto '=https' --tlsv1.2 -o /root/burrow-bootstrap.sh \
  "https://raw.githubusercontent.com/getburrowing/core/$COMMIT/deployment/installer/updater/bootstrap.sh"
echo "$SHA256  /root/burrow-bootstrap.sh" | sha256sum -c -
```

Stop if the check fails. Do not pull the core image to `cat` the script out of
it: that is about a gigabyte on a disk that may already be full.

## Dry run, then apply

```sh
sh /root/burrow-bootstrap.sh --dry-run
```

It lists what it would write and ends with the channel it would keep, for
example `dry run: 2 change(s), nothing written; channel stable (kept)`. On an
install the updater already manages, a re-run without `--channel` keeps the
channel in `/etc/burrow-updater/updater.env` (and its optional
`DISK_FLOOR_BYTES` and `UPDATER_SOURCE_URL` lines), and without
`--auto-update` it leaves the auto-update setting alone. Pass `--channel` only
to change the channel on purpose. Confirm the channel is the one the install
should be on, then apply:

```sh
sh /root/burrow-bootstrap.sh
```

It refuses while a meeting is live (exit 3, nothing written; run it again when
the meeting ends). After it writes anything it runs
`/opt/burrow/bin/burrow-update --prune-only` once: every core image except the
running one and the rollback target (`state/previous_digest`) is removed, by
image ID, with no registry read and no pull. A dry run never prunes.

## Check the result

```sh
python3 -c 'import json; s = json.load(open("/var/lib/burrow-updater/outbox/status.json")); print(s.get("updater"), s.get("last_prune"), s.get("disk"))'
```

- `updater.version` reads the merged `UPDATER_VERSION` (2 for the change that
  introduced it).
- `last_prune` is `{"removed": N, "kept": M, "error": null}`. An `error` that
  says core-platform could not be inspected means nothing was removed (it
  fails closed); start the stack and run
  `/opt/burrow/bin/burrow-update --prune-only` again.
- `disk` has `free_bytes` against `floor_bytes`. Below the floor the updater
  will not pull (`last_result` `low_disk`). The floor defaults to 4 GiB; on a
  small disk an operator may lower it by adding `DISK_FLOOR_BYTES=<bytes>`
  (512 MiB to 1 TiB) to `/etc/burrow-updater/updater.env`.

## The agent host on a full_machine install (`UPDATER_VERSION` 3)

On an install whose agent host runs from files on the server
(`/opt/burrow/agent-host` plus `burrow-agent-host.service`, the full_machine
profile), updater version 3 and later also moves the agent host. Before it,
those files stayed as they were on install day whatever core ran.

- **What it moves.** Each core release carries the label
  `burrow.agent-host.tree`, the git tree id of `services/agent-host` it was
  built beside. After a successful switch, and on every `up_to_date` run, the
  updater compares it with `/opt/burrow/agent-host/BUILD_TREE` (absent counts
  as stale). When they differ it pulls the agent-host image tagged
  `tree-<tree>`, copies it in with the same routine the boot setup script runs
  (`/opt/burrow/bin/burrow-agent-host-install`), keeps the old copy as
  `agent-host.previous`, and restarts `burrow-agent-host.service` in the same
  run. If the service does not come back, the previous copy is swapped back
  (`rolled_back`). It writes the tree to `/etc/burrow-agent-host/tree`, so a
  reboot reinstalls that tree, not the image's floating tag. Contained or
  agent-less installs are untouched. A failure here never changes core's
  `last_result`.
- **Agent restarts.** Running agents keep the old runner code until they
  restart. Timer runs restart every active `burrow-agent@` unit once per new
  tree, inside the window `[AGENT_RESTART_HOUR, AGENT_RESTART_HOUR + 3)` in
  host local time, and only while no meeting is live. `AGENT_RESTART_HOUR`
  (0-23, default 4) is an optional line in
  `/etc/burrow-updater/updater.env`; the render does not write it. An admin
  "Update now" never restarts agents outside the window.
- **Reading it from `/health`.** With an agent-host token configured the body
  carries `agent_host: {expected, running, in_sync}`: the tree this core was
  built beside, the tree the connected host reported (`"unknown"` from a host
  built before it reported one, `null` with no host connected), and whether
  they match (`null` when no host is connected or `expected` is `"unknown"`).
  `in_sync: false` means the host runs code other than its core's; the status
  stays 200 and `"ok"` either way. The updater's own view is
  `update.agent_host`: `result` (`current`, `refreshed`, `image_missing`,
  `rolled_back`, ...), `tree`, `refreshed_at`, `setup_rewritten` (false: the
  boot setup script still installs the floating tag, so a reboot would
  reinstall other code until the next hourly run), `agents_restart_pending`
  (a tree whose agent restarts are still due), `agents_restarted_at` and
  `agents_restart_failed_count` (how many agent units failed to restart; the
  unit names stay in `status.json` on the host, since `/health` needs no key).

## A disk that is already 100% full

Nothing can be written, so neither the bootstrap nor the updater can run.

1. Reboot the server. In the incident behind this runbook a reboot freed about
   300 MB (logs and temporary files), enough to proceed.
2. Run the bootstrap as above. It removes the superseded images itself
   (`--prune-only`) once the new updater is in place.
3. On an install that already has a current updater, `--prune-only` alone is
   enough: `/opt/burrow/bin/burrow-update --prune-only`. An updater older than
   version 2 does not have that flag.
