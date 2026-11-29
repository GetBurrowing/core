# Meetings dependencies

## What it is

The inventory of every piece a meeting depends on (media, transcription and its backups, spoken replies, the meeting assistant and the intent model), and whether each install type gets it **pre-set** (works on a fresh install with no hand step), **manual** (works only after an operator edits the manifest or runs a step by hand) or **missing** (no path exists today).

This page lives outside `docs/burrow/` on purpose: that directory is the product docs corpus every install serves to its agents, with a fixed topic list and an index token budget, and this is an operator inventory. It was planned as `docs/burrow/meetings-dependencies.md`; the stage 5 proof reads it here.

Measured from core f6f89c99, burrow-cloud ef1c0a3 and meeting-transcriber 604ca2f on 2026-11-28 (task 01a223a2 stage 1). Nothing on a customer or production install was read except through public `/health`.

Columns:

- `team`: the team install, set up and maintained by hand.
- `client`: client installs made by the installer (single-host or mac target).
- `self_host`: a fresh `setup init` with no flags beyond the required inputs.
- `hosted`: a hosted install rendered by burrow-cloud.

The `piece` column is the `Platform.Meetings.Readiness` piece the row maps to. A `-` cell means the item does not apply.

<!-- inventory:begin -->
| item | piece | team | client | self_host | hosted |
| --- | --- | --- | --- | --- | --- |
| media server and its key pair | livekit | pre-set | manual | manual | pre-set |
| media reach for 443-only networks (TURN/TLS on 443) | media_reach | pre-set | missing | missing | missing |
| transcriber container and image | transcription_primary | pre-set | manual | manual | pre-set |
| speech-to-text key or endpoint | transcription_primary | pre-set | manual | manual | missing |
| re-mint for existing hosted installs left pending_key | transcription_primary | - | - | - | missing |
| second speech-to-text provider | transcription_backup | missing | missing | missing | missing |
| on-device transcription in a meeting | transcription_device | missing | missing | missing | missing |
| local speech server | transcription_backup | pre-set | manual | manual | missing |
| meeting voice agent runtime | assistant_runtime | manual | missing | missing | missing |
| spoken replies in meetings | spoken_replies | manual | missing | missing | missing |
| text backup for the meeting assistant | assistant_backup | missing | missing | missing | missing |
| meeting-assistant agent row | assistant_runtime | pre-set | pre-set | pre-set | pre-set |
| meeting intent model | intent_model | pre-set | manual | manual | missing |
<!-- inventory:end -->

### Evidence per row

- **Media server and its key pair.** `services.meetings` defaults to false
  (`deployment/installer/burrow_install/manifest.py`, the `services` table is
  `_bool(False)` for every optional service) and is set only by
  `setup init --meetings on` (`setup/cli.py:365`). Hosted renders
  `meetings = true` (burrow-cloud `lib/burrow_cloud/installs/render.ex:155`).
  Core reads `LIVEKIT_API_KEY` and `LIVEKIT_API_SECRET` and is inert unless
  both are set (`apps/platform/config/runtime.exs`).
- **Media reach.** On single-host the media server renders `turn: enabled:
  false` with `registry.TURN_OFF_REASON` (`registry.py:1321`): direct UDP 7882
  and ICE-TCP 7881 work, but a network that allows only 443 gets no media. The
  team install runs its own TURN relay. Task 01a2257c-9ce4-7000-b6e1-f54387e6f4b6 adds TURN/TLS on 443.
- **Transcriber container and image.** `meetings.transcription` defaults to
  false (`manifest.py`, `_bool(False)`), and `meeting-transcriber` is in
  `UNPUBLISHED_IN_REGISTRY` (`registry.py:140`), so a self-host needs a hand
  image pin (task 01a2257c-968c-7000-be11-8baf9b75e81e publishes it). Hosted pins `meeting-transcriber:0.1.1` by default (burrow-cloud
  `config/config.exs:72`, overridable by `BURROW_CLOUD_MEETING_TRANSCRIBER_IMAGE`)
  but renders the container only when a key mints (`render.ex:117`).
- **Speech-to-text key or endpoint.** Self-host declares a
  `[[models.endpoints]]` entry and `meetings.stt_endpoint` by hand. Hosted is
  missing: the key minter finds no operator speech-key secret (named in task 01a22279), so
  `mint_stt_key/1` (`runner.ex:381`) records `transcription: pending_key` and
  renders `transcription = false`. This is task 01a22279. A presence check on
  production confirmed the secret is absent.
- **Re-mint for existing hosted installs.** The only mint is `mint_stt_key/1`,
  called once inside `Runner.create_droplet/1` (`runner.ex:348`) before the
  host's first render. Nothing revisits a reserve step left `pending_key`, and
  burrow-cloud holds no root credential for a customer host, so adding the
  secret fixes only NEW installs. Task 01a22279 carries the re-mint step.
- **Server speech-to-text tier: by decision only.** A fresh install
  transcribes on the device by design. No local speech model fits any
  measured tier: the small model needs 4319 MiB against the 3524 MiB line,
  and the tiny English int8 model (about 617 MB) has unproven quality. The
  operator pays for no hosted speech key (the operator speech-key secret stays
  unset and the 01a22279 re-mint stays on hold). The product owner has been
  asked whether browser transcription is acceptable as the default. If the
  answer is no, a server
  speech-to-text tier is added as its own task; task 01a223a2 builds nothing
  for it, and the proof script reports it as `DECISION_PENDING transcription_primary`.
- **Second speech-to-text provider.** The transcriber reads one
  `STT_BASE_URL` (meeting-transcriber `src/meeting_transcriber/config.py:66`).
  Task 01a2257c-9b21-7000-b39c-a8b12577b9d2 adds a fallback adapter reading `STT_FALLBACK_*` and
  reporting `metadata.stt_source` per segment.
- **On-device transcription in a meeting.** Exists only on the iPhone Voice
  tab (`OnDeviceVoice`); no meeting client uses it.
- **Local speech server.** The `voice` knob renders it. Hosted renders
  `voice = false` (`render.ex:154`); self-host must turn it on; the mac target
  does not support it (`mac_voice_unsupported`).
- **Meeting voice agent runtime** (`services/meeting-voice-agent`). Only the
  team install runs it, set up by hand. `deployment/schema/install-manifest.md:185`
  says agent voice in meetings is not part of either target in v1, and
  `deployment/installer/tests/test_droplet.py:401`
  (`test_no_voice_worker_or_speaches_rendered`) pins its absence. Task
  01a2257c-94bc-7000-a1af-d9b71936d973 packages it (image publish plus a registry Service).
- **Spoken replies.** Synthesis happens only inside that runtime, so it is
  missing wherever the runtime is; there is no system-voice fallback in
  meetings yet.
- **Text backup for the meeting assistant.** No meeting path hands an
  addressed turn to a text agent when the voice runtime is offline (stage 3).
- **meeting-assistant agent row.** Seeded on every install's next deploy by
  migration `20261128210000_ensure_front_door_agent` (task 01a2239d, PR #302):
  an insert-only row, so `Readiness.assistant_presence/0` now reads
  `missing voice_runtime_missing` on installer targets (row present, no voice
  runtime). An install that has not deployed that migration yet still reads
  `missing assistant_not_seeded`.
- **Meeting intent model.** Hosted is missing (task 01a1e65e-58a1-7000-9e68-5927f5ff6822); self-host
  declares `[meetings] intent_*` by hand.

### Client installs

The client installs' target type (single-host or mac) cannot be read from here
without a shell on them, which is not allowed. They are recorded as
**unverified** until their public `/health` carries the `meetings` object this
stage adds; the `client` column shows what the installer gives either target.

## When to use it

- Before telling anyone that meetings work on an install type: read its row, then read the install's own `/health`.
- When a meeting is missing transcription, a voice or the assistant: the row says whether that install type ever had the piece.
- When changing the installer, hosted provisioning or a meeting fallback: update the row in the same change, so the stage 5 proof keeps matching.

## How agents use it

Every install reports its own state. Public `GET /health` carries `meetings: {status, pieces}`, each piece one of `ok`, `switched`, `reduced`, `down` or `missing`, with no reason codes. The install's admin agent gets the same pieces with reason codes from `admin_health` (`meetings_readiness`), and `GET /health?deep=meetings` with the install's sign-in API key as a bearer runs the active check (the media server lists rooms, each speech endpoint lists models, each within 3 s). At boot core logs one `[meetings] <piece> <state> <reason>` line per piece that is not ok.

The proof script `deployment/installer/proof/meetings.sh` reads the table between the `inventory:begin` and `inventory:end` markers. Keep it one row per item, six pipe-separated cells, and only `pre-set`, `manual`, `missing` or `-` in the four install columns.

## Common mistakes

- Reading `meetings.status` as the core's health: `status` at the top of `/health` stays `ok` and the response stays 200 whatever the meetings state, so a status-only probe never restarts a working core.
- Treating a not-yet-built fallback as a fault in the install. These pieces read below ok on every install until the work that builds them ships, so no install reads `meetings.status: ok` before then:
  - `transcription_device` reads ok since stage 4 of task 01a223a2 (each participant's browser recognizer; a browser without one is reported per room).
  - `assistant_backup` reads ok only when the install's own agent can answer, missing (`backup_not_answerable`) when it exists but cannot (no model connected, or its runtime offline), and missing (`no_backup`) when there is none: a fresh install has none until its owner connects an AI. The backup answers in the meeting chat; if it was asked and no reply lands within 20 s, the room's assistant reads down (`backup_failed`).
  - `transcription_backup` reads missing (`transcriber_backup_unsupported`) until the transcriber's fallback ships (task 01a2257c-9b21-7000-b39c-a8b12577b9d2) and core sets `:meetings_transcriber_backup_supported`.
  - `media_reach` reads reduced (`turn_not_rendered` or `turn_off`) until TURN/TLS on 443 ships (task 01a2257c-9ce4-7000-b6e1-f54387e6f4b6) and the installer renders `MEETINGS_TURN`.
  - `assistant_runtime` and `spoken_replies` read missing with `voice_runtime_missing` on installer targets until the meeting voice agent is packaged (task 01a2257c-94bc-7000-a1af-d9b71936d973). The `meeting-assistant` row itself is seeded on every install since task 01a2239d.
- Reading `assistant_not_seeded` as the normal fresh-install state: since migration `20261128210000_ensure_front_door_agent` it means the install has not deployed that migration yet (or the row was renamed away), not that the voice agent is missing.
- Assuming adding the hosted speech-key secret fixes existing hosted installs: it fixes only new ones until the re-mint step in task 01a22279 ships.
