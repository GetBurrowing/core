# Install Manifest (schema v1)

This document is the field-by-field reference for the **install manifest** defined by
[ADR 0053](../../docs/decisions/0053-install-manifest-and-renderers.md). It sits next to
[`platform-target-contract.md`](platform-target-contract.md), which it extends: that contract
names the runtime values core-platform needs, and the manifest is what now produces them.

One manifest describes **one Burrow install for one customer**. It covers infrastructure only:
domain, TLS, service set, model endpoints, auth, backup, size, GPU and images. Per-install
behaviour (orgs, agents, prompts, feature settings) stays in the admin panel.

- Format: TOML. `tomllib` parses it with the Python standard library, so no pip step is needed.
- Validator: `PYTHONPATH=deployment/installer python3 -m burrow_install validate <manifest>`
- Service set: `PYTHONPATH=deployment/installer python3 -m burrow_install services <manifest>`
- Examples: [`single-host.install.toml`](../examples/single-host.install.toml)
  (target `single-host`), [`mac.install.toml`](../examples/mac.install.toml) and
  [`mac-lite.install.toml`](../examples/mac-lite.install.toml) (target `mac`, meetings on and off)

Every key the manifest may contain is listed below. Any other key, at any depth, is an error
(`unknown_key`, or `unknown_service` under `[services]`). This means a misspelled knob fails
validation instead of silently keeping its default.

---

## Top level

| Key | Type | Required | Notes |
|---|---|---|---|
| `schema_version` | integer | yes | Must be `1`. Anything else, or a missing value, gives `unsupported_schema_version`, and nothing else is checked. |

## `[install]`

| Key | Type | Default | Notes |
|---|---|---|---|
| `name` | string | required | `[a-z][a-z0-9-]{0,62}`. Names the install; becomes `DEPLOY_TARGET`. |
| `size_tier` | `small` \| `medium` \| `large` | `small` | Picks the local embeddings profile, `registry.EMBEDDINGS_PROFILES` (core task 01a18f76), when `[embeddings] mode = "local"`. A provisioner writes `small` for an s-2vcpu-4gb droplet and `medium` for s-4vcpu-8gb. Only measured rows exist; a tier without one (today `medium` and `large`) renders the `small` row, never unmeasured flags. `small` sets: the Qwen3-Embedding-0.6B **Q8_0** model (same Hugging Face revision, sha256 `06507c7b…`, fetched by `bin/burrow-fetch-model`; `models/Qwen3-Embedding-0.6B-Q8_0.gguf` for `model_source = "operator"`); llama.cpp `-c 8192 -np 1 -b 1024 -ub 1024 -t 2` on a digest-pinned image with `mem_limit: 1974m`; memory-service `MEMORY_CHUNK_MAX_TOKENS` 200, `MEMORY_CHUNK_OVERLAP_TOKENS` 25, `MEMORY_EMBEDDING_MAX_BATCH_TOKENS` 200, `MEMORY_EMBEDDING_MAX_INPUT_TOKENS` 200 (600-char chunks and clamp, one chunk per request, sized to memory-service's fixed 30 s embedder timeout) and `MEMORY_EMBEDDING_MAX_CONCURRENCY` 1; core-platform `MEMORY_SERVICE_INGEST_TIMEOUT_MS` 2700000. Existing single-host manifests with `medium` therefore render this row too: less memory than the old reference flags, and a different model file. |
| `target` | `single-host` \| `mac` | `single-host` | Which renderer the manifest is for (task 01a0d6ab). The validator applies that target's rules; `render --target`, if given, must match (`target_mismatch`). |
| `hosted` | bool | `false` | An install we provision. Requires a backup target; see `[backup]`. |
| `org_name` | string | none | The root org's display name (core task 01a10315). Rendered into core-platform's env as `ROOT_ORG_NAME`, a plain env line (not a secret). core reads it only at FIRST migrate (`seed_root_orgs`), so it names the org of a fresh install; without it the root org is "Root Org". 1-80 printable characters, no newline, no leading or trailing space and none of `"`, `$` or a backtick, else `invalid_org_name`. |
| `modules` | array of strings | `[]` | Build-time modules ([ADR 0055](../../docs/decisions/0055-extension-contract-and-build-time-modules.md)). Each entry must be a known module (`unknown_module`), listed once (`invalid_value`). Known modules: `play`. The set picks the core image flavour: `[]` runs `<registry>/core:core`, `["play"]` runs `<registry>/core:play` (legacy `image_namespace`: `suite-core:core` / `suite-core:play`). A module is compiled into the core image, so this changes nothing else in the render. See [`install-modules.md`](install-modules.md). |

## `[domain]`

| Key | Type | Default | Notes |
|---|---|---|---|
| `primary` | string | required | Public FQDN of the install. Missing gives `missing_domain`. A value that is not a DNS name (IP literal, single label, trailing dot, bad label) gives `invalid_domain`. Auth is served at `auth.<primary>`. |
| `tls` | `acme` \| `internal` | `acme` | `acme` uses a public CA. `internal` uses a private root generated on the host, for throwaway or LAN installs. |
| `acme_email` | string | none | Required iff `tls = "acme"` (`acme_email_required`). Rejected with `tls = "internal"` (`field_not_applicable`). |
| `auth_host` | string | `auth.<primary>` | Where pocket-id is served. Must be a DNS name other than `primary`. Lets a non-apex primary use a flat name (Cloudflare Universal SSL covers one label below the zone). |
| `livekit_host` | string | `livekit.<primary>` | LiveKit signalling (meetings only). Same rules as `auth_host`. |

On `target = "mac"` TLS ends at the tunnel's or the tailnet's edge, so `tls` and `acme_email`
are `field_not_applicable` there and no `acme_email` is needed.

## `[host]`

| Key | Type | Default | Notes |
|---|---|---|---|
| `gpu` | bool | `false` | The host has an NVIDIA GPU usable by containers. |
| `ssh_authorized_key` | string | none | One OpenSSH public key, emitted as top-level cloud-config `ssh_authorized_keys: [<key>]` for the cloud image's default user (core task 01a10315): the customer's optional power-user path. Must match `^(ssh-ed25519\|ecdsa-sha2-nistp256) [A-Za-z0-9+/=]+( [^\n]*)?$` (one key, optional comment), else `invalid_ssh_authorized_key`. `target = "single-host"` only (`field_not_applicable` on `mac`, which has no cloud-init). With a key set, cloud-init also gets `chpasswd: {expire: false}` and `ssh_pwauth: false` (stage 6: otherwise the provider expires root's password and key login stops at "Password change required but no TTY"). |

## `[services]`

core-platform, postgres and the Caddy edge are implicit and cannot be turned off. The five keys
below are the whole vocabulary. Any other key gives `unknown_service`. Each target runs a subset:
`single-host` runs `files`, `memory`, `voice`, `embeddings`; `mac` runs `files`, `memory`,
`meetings`.

| Key | Type | Default | Container | Notes |
|---|---|---|---|---|
| `files` | bool | `false` | `files-service` | File storage and extraction. |
| `memory` | bool | `false` | `memory-service` | Needs `embeddings = true` (`memory_requires_embeddings`). |
| `voice` | bool | `false` | `speaches` | Speech-to-text and text-to-speech. See `[voice]`. |
| `embeddings` | bool | `false` | `embeddings` (only in `mode = "local"`) | The embeddings capability. See `[embeddings]`. On `mac`: `mac_local_embeddings_unsupported`. |
| `meetings` | bool | `false` | `livekit` (+ `meeting-transcriber` with `[meetings] transcription`) | `mac` and `single-host` (single-host since task 01a19505: `media_reach = "public"` only). See `[meetings]`. |

On `mac`, `voice = true` is `mac_voice_unsupported` (no local speech model), and memory needs a
hosted embeddings endpoint (`hosted_embeddings_required`) instead of `services.embeddings`.

A table for a service that is off (`[voice]` while `voice = false`) is allowed and ignored. Its
internal consistency is still checked, so turning the service on later is a one-field change.

## `[voice]`

| Key | Type | Default | Notes |
|---|---|---|---|
| `accelerator` | `cpu` \| `cuda` | `cpu` | `cuda` with `services.voice = true` needs `host.gpu = true` (`gpu_required`). |

## `[embeddings]`

| Key | Type | Default | Notes |
|---|---|---|---|
| `mode` | `local` \| `endpoint` | `local` | `local` runs the embeddings container. `endpoint` uses a remote OpenAI-compatible embeddings API and runs no container. |
| `base_url` | string | none | http(s) URL. Required iff `mode = "endpoint"` (`embeddings_endpoint_required`). Otherwise `field_not_applicable`. |
| `api_key_ref` | string | none | Secret ref (see below). Only with `mode = "endpoint"`. Rendered as a 0600 file `secrets/<REF>` mounted into memory-service alone (`MEMORY_EMBEDDING_API_KEY_FILE`, memory-service 2ef3312f). |
| `model` | string | none | Only with `mode = "endpoint"`. `MEMORY_EMBEDDING_MODEL`; unset keeps the literal `embeddings`. Required on `mac`. |
| `query_prefix` | string | none | Only with `mode = "endpoint"`. Unset keeps memory-service's BGE query prefix; `""` sends queries unprefixed (hosted OpenAI). |
| `model_source` | `operator` \| `download` | `operator` | Where the local model file comes from (core task 01a10315 stage 6). `operator`: the operator places the size tier's model file (see `size_tier`; `models/Qwen3-Embedding-0.6B-Q8_0.gguf` for every tier today) before the stack starts. `download`: the host fetches it at first boot with `bin/burrow-fetch-model` (mode 0755) from `burrow-model.service`, a oneshot ordered `Before=burrow-stack.service` that the stack `Requires=`. The source is pinned: Hugging Face `Qwen/Qwen3-Embedding-0.6B-GGUF` at revision `370f27d7550e0def9b39c1f16d3fbaa13aa67728`, sha256 `421a27e58d165478cc7acb984a688c2aa41404968b0203e7cd743ece44c54340` (`registry.EMBEDDINGS_MODEL_SOURCE`); a file whose sha256 differs is never moved into place, and the stack's `test -s` gate stays. Adds `curl` and `coreutils` to the cloud-init packages. `target = "single-host"` and `mode = "local"` only (`field_not_applicable` otherwise). |

`base_url` for memory-service has no `/v1` suffix: memory-service appends `/v1/embeddings`.

## `[[models.endpoints]]`

An install has **no model endpoint unless its owner declares one**. There is no default endpoint
of ours. `local`, `hosted` and `byo` are equally first-class. Agent runtimes are not configured
here; they federate in through the admin panel and runtime registration.

| Key | Type | Required | Notes |
|---|---|---|---|
| `name` | string | yes | `[a-z][a-z0-9-]{0,62}`, unique across endpoints (`duplicate_endpoint_name`). |
| `kind` | `local` \| `hosted` \| `byo` | yes | `local`: runs on the customer's hardware. `hosted`: a provider API. `byo`: any endpoint the customer brings. |
| `base_url` | string | yes | http(s) URL. |
| `api_key_ref` | string | no | Secret ref. |

## `[auth]`

| Key | Type | Default | Notes |
|---|---|---|---|
| `mode` | `bundled-pocket-id` \| `external-oidc` | `bundled-pocket-id` | Bundled mode runs the `pocket-id` container at `auth.<primary>`. |
| `issuer` | string | none | https URL. For external mode. |
| `client_id` | string | none | For external mode. |
| `client_secret_ref` | string | none | Secret ref. For external mode. |

External mode needs all three of `issuer`, `client_id` and `client_secret_ref`. If any is missing, the result is one `external_oidc_incomplete` error listing them. In bundled mode, all three are `field_not_applicable`.

## `[backup]`

| Key | Type | Default | Notes |
|---|---|---|---|
| `target` | `none` \| `local-path` \| `s3-compatible` | `none` | |
| `path` | string | none | Absolute path. Required for `local-path`. |
| `bucket`, `endpoint`, `access_key_ref`, `secret_key_ref` | string | none | Required for `s3-compatible`. `endpoint` is an http(s) URL. |
| `region` | string | none | Optional, `s3-compatible` only. |
| `keep` | int | `14` | Retention: the newest `keep` nightly snapshots survive. |
| `hosted_opt_out` | bool | `false` | Hosted installs only: run without backups on purpose. Contradicts any target but `none`. |

A target other than `none` makes the single-host renderer emit a nightly systemd timer (`burrow-backup.timer`) that runs `bin/burrow-backup`: a `pg_dump -Fc` of every database in `core-postgres`, a tar snapshot of each data volume (`core-data`, and `agent-homes` or the host `/home` when native agents run), and retention. `bin/burrow-restore-drill <backup dir>` restores the newest snapshot into a throwaway postgres and a temp dir and prints `restored <db> <rows>`. `s3-compatible` credentials are secret refs read from `customer-secrets.env`; no rendered file other than that one holds a value. The job writes `backup-status.json` (last success time, size) into the `core-data` volume for `admin_health`.

`install.hosted = true` marks an install we provision. With no `[backup] target` it defaults to `local-path` at `/var/backups/burrow`, and `target = "none"` is `backup_required_hosted` unless `hosted_opt_out = true`.

A missing required field gives one `backup_incomplete` error. A field the target does not use gives `field_not_applicable`.

## `[images]`

| Key | Type | Default | Notes |
|---|---|---|---|
| `registry` | string | **required** (or the legacy `image_namespace`), no default | The registry path the Burrow images come from, e.g. `ghcr.io/<owner>`: `<registry>/core` (tag = flavour, `core` or `play`), `<registry>/files-service:latest`, `<registry>/memory-service:latest`, `<registry>/meeting-transcriber:latest` and `<registry>/burrow-agent-host:latest`. A registry host (with a dot, or `localhost`; optional port) and at least one lowercase path component, no scheme, tag or trailing `/`, else `invalid_value`. A default would name one publisher. Set exactly one of `registry` and `image_namespace`: neither is `missing_required` at `images.registry`, both is `invalid_value` at `images.image_namespace`. **meeting-transcriber has no published build under a registry yet** (measured 2026-10-18: it publishes only on a `v*` tag and has no GHCR package), so a `registry` manifest that runs it (`services.meetings` with `[meetings] transcription = true`) must pin `refs.meeting-transcriber` (`missing_required` otherwise), or use the legacy key. A private registry needs a credential (`--registry-auth`, an `auths["ghcr.io"]` entry for GHCR) unless `public = true`. |
| `image_namespace` | string | LEGACY, deprecated | The Docker Hub namespace of the images every install used before task 01a14dd8, rendered unchanged: `docker.io/<image_namespace>/suite-core`, `suite-files-service`, `suite-memory-service`, `suite-meeting-transcriber` and `suite-agent-host`. Still accepted; `validate` (and every command that reads a manifest) prints `warning deprecated at images.image_namespace: ...` on stderr. One that is not a Docker Hub namespace is `invalid_value`. Its credential is `auths["https://index.docker.io/v1/"]`. |
| `source` | `registry` \| `preloaded` | `registry` | `preloaded`: images are loaded onto the host out of band, and nothing is pulled. |
| `public` | bool | `false` | The default images can be pulled anonymously (core task 01a10315; the `ghcr.io/getburrowing` images are public since 2026-10-30). With `source = "registry"`, `true` renders without `--registry-auth` and writes no `/root/.docker/config.json`; `false` keeps the `registry_auth_required` refusal for a private default image. |
| `refs.<container>` | string | registry default | Per-container image override. The keys are container names: `caddy`, `cloudflared`, `core-platform`, `core-postgres`, `embeddings`, `files-service`, `livekit`, `meeting-transcriber`, `memory-service`, `pocket-id`, `speaches`, `agent-host`, `tailscale-auth`, `tailscale-livekit`, `tailscale-primary`. The `core-platform` default is the flavour `install.modules` selects; an override replaces it, so a pinned ref must be a build of the same flavour (for example `core:play-<sha>` with `modules = ["play"]`). |

## `[access]` (target `mac` only)

| Key | Type | Default | Notes |
|---|---|---|---|
| `mode` | `cloudflare-tunnel` \| `tailscale` | `cloudflare-tunnel` | How the public hostnames reach the Mac. TLS ends at that edge, whose certificate chains to a public root. |
| `tunnel_token_ref` | string | none | Secret ref of the remotely-managed tunnel's token (`TUNNEL_TOKEN` for `cloudflared`). Required with `cloudflare-tunnel` (`tunnel_token_ref_missing`). |
| `tailscale_authkey_ref` | string | none | Secret ref of a reusable Tailscale auth key, shared by the per-hostname sidecars. Required with `tailscale` (`tailscale_authkey_ref_missing`). With tailscale, `primary`, `auth_host` and `livekit_host` are ts.net names; each sidecar's `TS_HOSTNAME` is the first label. |

On `single-host` any `[access]` key is `field_not_applicable`.

## `[meetings]` (`services.meetings = true` only)

Ignored while `services.meetings` is off, so flipping meetings back off is a one-field change.
The exception is the `intent_*` keys: each is `field_not_applicable` while meetings are off, since
an intent model there would read as configured and render nothing.

| Key | Type | Default | Notes |
|---|---|---|---|
| `media_reach` | `lan` \| `tailnet` \| `public` | none | Required (`meetings_media_reach_required`). Where LiveKit's single-port media listeners (7881/tcp, 7882/udp, the only host ports the `mac` target publishes) are reachable from. `lan`: `rtc.node_ip` is the machine's LAN address. `tailnet`: the host's Tailscale address. `public`: `use_external_ip` (STUN at boot; needs a router forward of both ports on a Mac). On `single-host` only `public` is accepted (`lan`/`tailnet` are `field_not_applicable`): the server's own public IPv4 takes both ports, published next to Caddy's 80/443, and signalling stays behind Caddy on `livekit_host`. |
| `node_ip` | string | detected | IPv4. Pins `rtc.node_ip` for `lan`/`tailnet`; detected at render time when unset (a failed detection is `media_ip_undetected`, never a silent fall-back to public). `field_not_applicable` with `public`, and on `single-host`. |
| `media_host` | string | none | `public` only, optional. A DNS-only (grey-cloud) A record, e.g. `media.example.com`, that the setup CLI's `ddns` job (task 01a0d6ab stage 4) keeps pointed at this machine's public IP. LiveKit itself needs no hostname for media (ICE uses the STUN-learned IP). |
| `transcription` | bool | schema `false`; a NEW manifest from `setup init` writes `true` | Turns meeting transcription on. Adds `meeting-transcriber` when a server route exists (below). An explicit `false` is the owner's choice and renders `MEETINGS_TRANSCRIPTION=off` with `MEETINGS_TRANSCRIPTION_OFF_REASON=disabled_by_owner`, so the meeting says so. |
| `stt_endpoint` | string | none | The primary: the `name` of a `[[models.endpoints]]` entry speaking the `/audio/transcriptions` protocol (`stt_endpoint_unknown` when it names none). Its `base_url` ends at `/v1`. Unset, on `single-host` with `services.voice`, the local speech server (`http://speaches:8000/v1`, model `Systran/faster-whisper-base.en` on a tier where it fits, else `Systran/faster-whisper-tiny.en`, always named explicitly and run with `WHISPER__COMPUTE_TYPE=int8`, downloaded by the `speaches` healthcheck the transcriber waits for) is the primary. Unset with no local server, there is no server route: transcription renders `MEETINGS_TRANSCRIPTION=device` (each participant's device transcribes, reduced) with a `MEETINGS_TRANSCRIPTION_REDUCED_REASON`, never off, and `validate` prints `warning stt_endpoint_required` naming the fix. |
| `stt_model` | string | `whisper-1` | The transcriber's `STT_MODEL` for a declared endpoint. |
| `stt_fallback_endpoint` | string | none | The backup: a second `[[models.endpoints]]` name (`stt_endpoint_unknown` when it names none, `invalid_value` when it is `stt_endpoint`). Rendered into the transcriber as `STT_FALLBACK_BASE_URL`, `STT_FALLBACK_MODEL` and, from its `api_key_ref` only, `STT_FALLBACK_API_KEY` in `secrets.env`. Unset, with a declared primary and the local speech server running, the local server is the implicit backup. The transcriber reads these names once its fallback adapter ships. |
| `stt_fallback_model` | string | `whisper-1` | `STT_FALLBACK_MODEL` for a declared backup endpoint. |
| `stt_endpoint = "install-relay"` | reserved name | | Core task 01a22918. A hosted install only (`install.hosted = true`, `target = "single-host"`; `invalid_value` otherwise, so a self-hosted, team or mac install never has a relay hop). Names no `[[models.endpoints]]` entry (an entry named `install-relay` is `invalid_value`) and needs no customer key: the transcriber's `STT_BASE_URL` is core's relay through the internal Caddy listener (`http://caddy:4080/api/meetings/stt/v1`) and its `STT_API_KEY` is the host-generated `MEETING_AGENT_TOKEN` it already holds as `PERSIST_TOKEN`. Core then decides per request where the audio goes: the Burrow Cloud usage gateway while the install's AI credits are on, the install's own key (`stt_own_endpoint`) while they are off, else no server route (each participant's device transcribes). Renders `MEETINGS_STT_PRIMARY=relay`. `stt_fallback_endpoint` is `field_not_applicable` with it. |
| `stt_own_endpoint` | string | none | With `stt_endpoint = "install-relay"` only (`field_not_applicable` otherwise): the `name` of the install's own `[[models.endpoints]]` STT entry (`stt_endpoint_unknown` when it names none). Rendered into core-platform, never the transcriber: its `base_url` as `MEETINGS_STT_CUSTOMER_BASE_URL`, its `api_key_ref` as `MEETINGS_STT_CUSTOMER_API_KEY` in `secrets.env`. Core uses it while Burrow Cloud credits are off, including while Burrow Cloud is unreachable. |
| `intent_provider` | `anthropic` \| `openai` \| `ollama` | none | The install-level model for core's meeting intent classifier (core task 01a1e5da). Rendered into core-platform's env as `MEETINGS_INTENT_PROVIDER`. Unset renders none of the `MEETINGS_INTENT_*` variables: meeting intent is then off unless the `meetings.intent_classify` agent brings its own `base_url` and model, and the meeting top bar shows an "Intent off" chip saying so. Needs `intent_endpoint` (`intent_endpoint_required`). |
| `intent_endpoint` | string | none | With `intent_provider`: the `name` of a `[[models.endpoints]]` entry (`intent_endpoint_unknown` otherwise; `field_not_applicable` without `intent_provider`). There is no default endpoint: an install has no model endpoint unless its owner declares one. Its `api_key_ref`, when set, is rendered as `MEETINGS_INTENT_API_KEY` into core-platform's `secrets.env` (never `compose.yaml`) and never printed. Its `base_url` is rendered as `MEETINGS_INTENT_BASE_URL` for `ollama` only: the `anthropic` and `openai` adapters call their fixed API hosts and ignore it. |
| `intent_model` | string | adapter default | Optional, with `intent_provider` only. Rendered as `MEETINGS_INTENT_MODEL`; unset leaves the adapter's default model. |

TURN/TLS on 443 is not rendered (it needs its own hostname, certificate and a direct inbound 443).
On `single-host`, `livekit.yaml` says why TURN is off: direct UDP 7882 with ICE-TCP 7881 as the
fallback already reaches every network embedded TURN on UDP would; only 443-only egress needs
TURN/TLS on 443 shared with Caddy by SNI, a named follow-up.
Agent voice in meetings (burrow-voice-worker) is not part of either target in v1.

**Pre-set on a new install (core task 01a223a2 stage 2).** `setup init` creating a NEW install
writes `services.meetings = true`, `[meetings] transcription = true` and a default `media_reach`
(`public` on `single-host`, `lan` on `mac`) for every key the `--from` manifest leaves unset. On
`single-host` it also writes `services.voice`, `true` only where the size tier's measured memory
budget fits the local speech server (`registry.local_speech_fits`; measured 2026-11-28, no tier
fits yet, see `registry.SPEACHES_PEAK_MB`). An explicit value, `--meetings off`, and any existing
install's manifest are kept as they are.

**What core is told.** With meetings on, core-platform's env carries non-secret names only, read
by core's `config/runtime.exs` into its meetings readiness check: `MEETINGS_ENABLED=true` (core's
meetings switch, stated explicitly next to `LIVEKIT_URL`; core task 01a28642), `MEETINGS_TRANSCRIPTION`
(`on` | `device` | `off`), `MEETINGS_STT_PRIMARY` and `MEETINGS_STT_BACKUP` (`hosted` | `local`
| `none`), `MEETINGS_STT_PRIMARY_BASE_URL` / `MEETINGS_STT_BACKUP_BASE_URL` for a declared
endpoint, `MEETINGS_TRANSCRIPTION_OFF_REASON` or `MEETINGS_TRANSCRIPTION_REDUCED_REASON`
(`stt_endpoint_required` on `mac`, `local_speech_tier_too_small` or `local_speech_off` on
`single-host`), and `MEETINGS_TURN=off`. A relay install adds `MEETINGS_STT_PRIMARY=relay` and,
with `stt_own_endpoint`, `MEETINGS_STT_CUSTOMER_BASE_URL`. A manifest with meetings off renders none of them.

## `[hosting]` (Burrow Cloud link, hosted installs only)

Core task 01a22918. Both keys or neither (`missing_required` names the absent one); either key
on an install without `install.hosted = true` is `field_not_applicable`. A manifest without the
table renders nothing, so every self-hosted install is unchanged.

| Key | Type | Default | Notes |
|---|---|---|---|
| `cloud_url` | string | none | An `https://` URL (`invalid_value` otherwise). Rendered into core-platform's env as `BURROW_CLOUD_URL`. Core's `Platform.Hosting.CloudLink` polls `GET <cloud_url>/api/installs/v1/link` for the install's credit state and the usage gateway token, and caches the last answer so a restart with Burrow Cloud down keeps it. |
| `link_token_ref` | secret ref | none | The install's link token, from `--customer-secrets`. Rendered into core-platform's `secrets.env` as `BURROW_CLOUD_LINK_TOKEN`, never `compose.yaml`. |

## `[day2]`

`upgrade_channel` is acted on (core task 01a1b7b6): it becomes `CHANNEL` in the host updater's
`/etc/burrow-updater/updater.env`, and the updater follows `<core repo>:<flavour>-<channel>`. Two
inputs force `pinned` whatever the key says, with a comment in updater.env: a set
`images.refs.core-platform` (an operator pin) and `images.source = "preloaded"` (nothing is
pulled). `phone_home` is still reserved: validated, not acted on. The updater, its channels and
the bootstrap command for an existing install are described in `docs/burrow/installs.md`
("Updates").

| Key | Type | Default |
|---|---|---|
| `upgrade_channel` | `stable` \| `edge` \| `candidate` \| `pinned` | `stable` |
| `phone_home` | bool | `false` |

`candidate` is a vendor-only rehearsal channel for delayed release batches. It holds the automatically cut batch while `edge` follows main. Customers stay on `stable`; see [delayed stable batches](../release/BATCHES.md).

## `[agents]` (native agents; target `single-host`, and `contained` on target `mac`)

The capability profile of the install's native agents (core task 01a10322). It is install
config, realised by packaging: core never branches on it, and only displays the profile the
agent host reports.

| Key | Type | Default | Notes |
|---|---|---|---|
| `profile` | `full_machine` \| `contained` \| `off` | `full_machine` when the table is present, `off` when it is absent | A manifest without `[agents]` renders exactly as it did before the table existed. On `target = "mac"` only `contained` and `off` are accepted (core task 01a2c931): `full_machine`, and an `[agents]` table without `profile`, are `field_not_applicable`. `setup init` writes `profile = "contained"` into a NEW mac manifest whose `--from` has no `[agents]` table. |
| `login` | `api_key` \| `operator` | `api_key` | How native agents log in to Claude (core task 01a17b10). Rendered into core-platform's env as `NATIVE_AGENT_LOGIN` whenever the profile is not `off`. `operator`: core sends no API key and a person attaches to the agent's pane to log in to Claude Code there (services/agent-host/README.md, "Operator login"). |
| `full_root` | bool | `false` | Lets the `admin_restart`, `admin_deploy` and `admin_rollback` tools act (core task 01a17b10). Off: nothing is mounted and those tools return `requires_full_root` naming `agents.full_root`. On, `contained`: exactly one mount, the container runtime socket, into the agent-host container, plus `AGENT_HOST_FULL_ROOT=true`. On, `full_machine`: no mount (the host is already root); the host env file gets `AGENT_HOST_FULL_ROOT=true`. The host advertises `full_root` in its hello. Ignored when `profile = "off"`. `field_not_applicable` on `target = "mac"`: the socket mount has not been measured on any Mac runtime. Note: `admin_rpc` evaluates code in the running core release and is NOT gated by this key. |
| `starter_api_key_ref` | secret ref | none | Optional. The name of an Anthropic API key in `--customer-secrets`, like `auth.client_secret_ref`. Rendered into core-platform's `secrets.env` (never `compose.yaml`) as `STARTER_ANTHROPIC_API_KEY`, and never printed. With it, core creates Burrow on the owner's first hand-over sign-in and lands them in the Getting started conversation instead of the subscription picker, until the owner connects their own plan or key, which retires the starter key for that install. `field_not_applicable` when `profile = "off"`. **The spend cap is NOT enforced by Burrow or this renderer.** Create the key as a dedicated key with a monthly spend limit in the Anthropic console; that limit is the only cap. |

- **`full_machine`** (the default for a VM we provision): the agent host is a root systemd
  service on the HOST. The render adds to `user-data` the tools (tmux, git, curl, cron; node,
  bun, Claude Code, Codex and suite-cli at the versions pinned in
  `services/agent-host/versions.env`; chromium as a snap), `burrow-agent-host.service`, the
  `burrow-agent@.service` template, a first-boot setup unit (`burrow-agent-host-setup.service`,
  `bin/burrow-agent-host-setup`) that copies the daemon out of the agent-host image,
  `/etc/burrow-agent-host.env` (0600 root) and `/etc/sudoers.d/burrow-agents`
  (`%burrow-agents ALL=(ALL) NOPASSWD:ALL`, mode 0440). Agents reach core at the install's public
  URL through Caddy; with `tls = "internal"` the install root is added to the system trust store.
- **`contained`** (shared hosts, and the only profile on a Mac): the agent host is the `agent-host` container
  (`<registry>/burrow-agent-host`, systemd as PID 1) on a dedicated `agents` network.
  `core-platform` is the only service on both networks, so the agent host reaches core and the
  internet and not Postgres or any other service. It reads its own `agent-host.env` (0600, only
  `AGENT_HOST_TOKEN`), not `secrets.env`. Under DOCKER (this renderer) the container needs the
  host cgroup namespace for systemd, so it is network and filesystem containment, not a privilege
  boundary; under rootless podman (test-host, see core-ops) container root is not host root.
- Both: `AGENT_HOST_TOKEN` is generated and given to core-platform through `secrets.env`.

**Isolation limit (option A).** An install is one trust group. Per-agent OS users stop
accidental crossing, not malicious crossing. On `full_machine` an agent with sudo is root over
the whole install: other agents' homes, env files and tokens, and core-platform's `secrets.env`
and Postgres through docker. On `contained` an agent is root over the agent container (every
agent's home), not over the host or Postgres.

## `[feedback]` (external feedback)

Burrow's feedback (an agent's `feedback_submit` tool and a signed-in person's Send feedback
form, filed as GitHub issues on the core repository) is OPT-IN in core: it is off unless
core's environment sets `FEEDBACK_POLICY` (core task 01a1a6a5). This table is the opt-in.

| Key | Type | Default | Notes |
|---|---|---|---|
| `enabled` | bool | none: follows `install.hosted` | `true` renders exactly one line, `FEEDBACK_POLICY: "quarantined"`, into core-platform's environment in `compose.yaml` (not `secrets.env`: it is not a secret). `false` renders nothing. Unset: a hosted install (`install.hosted = true`) renders the line and a self-hosted one renders nothing. |

- A self-hosted manifest without `[feedback]` renders byte-identically to one rendered before
  the table existed. A hosted one gains exactly the one line.
- A hosted install opts out with `enabled = false`.
- Nothing else is rendered. The broker URL and the repository come from core's defaults, and
  an install never holds a GitHub or broker credential: no `FEEDBACK_GITHUB_APP_*`,
  `FEEDBACK_BROKER_SERVER` or broker URL is ever written to an install.
- **Without the installer:** a self-hoster who runs core some other way opts in by setting
  `FEEDBACK_POLICY=quarantined` in core's environment. See `docs/runbooks/feedback-broker.md`.

## `[plugins]` (runtime plugins, optional)

Runtime plugins (core ADR 0065) are ON by default in core's prod release: with
`PLATFORM_PLUGINS_DIR` unset or empty, core loads plugins from `/data/platform/plugins` on its
data volume, which starts empty. This table is the off switch.

| Key | Type | Default | Notes |
|---|---|---|---|
| `enabled` | bool | none: core's default (on) | `false` renders exactly one line, `PLATFORM_PLUGINS_DIR: "off"`, into core-platform's environment in `compose.yaml` (not `secrets.env`: it is not a secret). No other service gets it. `true` and an absent table render nothing. |

```toml
[plugins]
enabled = false
```

- A manifest without `[plugins]`, or with `enabled = true`, renders byte-identically to one
  rendered before the table existed.
- To switch plugins off on a running install, set `enabled = false`, re-render, and apply the
  new `compose.yaml` (a core recreate). Switching back on is removing the line or setting `true`.
- A non-boolean value (for example `"off"`) is refused by `validate`.
- The installer never installs or copies a plugin; the folder starts empty.
- **Without the installer:** set `PLATFORM_PLUGINS_DIR=off` in core's environment. An empty or
  unset value means on, not off.

## `[system_mail]` (install-wide sender, optional)

The install's own transactional sender (core `Platform.Mail.System`): invite emails, and later
sign-in mail. It is separate from agent mail accounts and is off until `smtp_host` is set. Absent
table: nothing is rendered and a manifest renders byte-identically to before.

| Key | Type | Default | Notes |
|---|---|---|---|
| `smtp_host` | string | none | Switches the sender on. Renders `SYSTEM_SMTP_HOST` into core-platform's environment in `compose.yaml`. |
| `from` | string | none | Required with `smtp_host`, e.g. `Burrow <noreply@example.com>`. Renders `SYSTEM_MAIL_FROM`. |
| `smtp_port` | int | `465` for `tls`, `587` for `starttls`, `25` for `none` (core's default) | Renders `SYSTEM_SMTP_PORT`. |
| `smtp_username` | string | none | Renders `SYSTEM_SMTP_USERNAME`. |
| `smtp_password_ref` | secret ref | none | Needs `smtp_username`. The NAME of a customer secret supplied with `--customer-secrets`. The value is rendered as `SYSTEM_SMTP_PASSWORD` in the 0600 `secrets.env` (core reads it as an env var), never in `compose.yaml`. |
| `smtp_tls` | `tls` \| `starttls` \| `none` | `starttls` | Renders `SYSTEM_SMTP_TLS`; the same vocabulary as a core mail account's `smtp_tls`. |

Any key without `smtp_host` gives `field_not_applicable`.

## `[push]` (Web Push)

| Key | Type | Default | Notes |
|---|---|---|---|
| `vapid` | `off` \| `generate-on-host` | `off` | `off` renders nothing. `generate-on-host` (core task 01a10315) adds `bin/burrow-vapid` (mode 0755) and an `ExecStartPre=/opt/burrow/bin/burrow-vapid` line to `burrow-stack.service`, before compose up, and adds `openssl` to the cloud-init packages. `target = "single-host"` only (`vapid_requires_single_host` on `mac`). |

`bin/burrow-vapid` is idempotent: if `secrets.env` already has a `VAPID_PUBLIC_KEY=` line it
exits 0. Otherwise it generates a P-256 key with `openssl ecparam -name prime256v1 -genkey
-noout` and appends `VAPID_PUBLIC_KEY=` (the 65-byte uncompressed point, leading `0x04`) and
`VAPID_PRIVATE_KEY=` (the 32-byte raw scalar), both base64url without padding, to `secrets.env`,
which stays mode 0600. core-platform reads both from its env (`Platform.Push`). The keys are made
on the host because Python's standard library cannot generate EC keys, and a key made there never
passes through whoever rendered the install: no render, golden or provisioner holds it.

---

## `[support]` (vendor support access, ADR 0059)

Optional. The vendor's support system passes this block for a hosted install (core task
01a1b362 stage 3); nothing in the installer renders it by default. **Absent, nothing below is
rendered** (a manifest without it renders byte-identical to before the block existed), and core
refuses every support grant (no vendor key: the grant route is a 404).

| Key | Type | Default | Notes |
|---|---|---|---|
| `access_default` | `on` \| `off` | `off` | Core's `SUPPORT_ACCESS_DEFAULT`, read once, by the migration that seeds the owner's switch. |
| `vendor_name` | string | none | Core's `SUPPORT_VENDOR_NAME`, display only. Same character rules as `install.org_name`. |
| `[[support.vendor_grant_keys]]` | `kid` (`[A-Za-z0-9._-]{1,64}`, unique), `public_key` (32-byte Ed25519 public key, base64 or base64url) | none | Rendered as core's `SUPPORT_VENDOR_KEYS`, `kid:base64` pairs joined by commas. PUBLIC halves only. More than one for rotation. |
| `ssh_user_ca` | string | none | The vendor SSH user CA's PUBLIC key: one `ssh-ed25519 <base64> [comment]` line, or two newline-separated lines during a CA rollover. Any other key type is `invalid_ssh_user_ca`. `target = "single-host"` only. |
| `install_id` | string (`[A-Za-z0-9._-]{1,64}`) | `install.name` | Core's `INSTALL_ID`, the install's id as the vendor knows it; the repair principal is `support-<INSTALL_ID>`. |

With the block present, core-platform's env gets `INSTALL_ID`, `SUPPORT_ACCESS_DEFAULT` and, when
set, `SUPPORT_VENDOR_KEYS` and `SUPPORT_VENDOR_NAME` (none is a secret, so none is in
`secrets.env`). With `ssh_user_ca` also set, the host gets:

- `/etc/ssh/burrow-support-ca.pub` (0644), the CA public line(s) only;
- `/opt/burrow/support/60-burrow-support.conf`, installed as
  `/etc/ssh/sshd_config.d/60-burrow-support.conf` only after `sshd -t` passes. Every directive,
  `TrustedUserCAKeys` included, is inside `Match User burrow-support`: trusted globally, the CA
  would admit a certificate naming any other user (root included) as a principal, past the
  principals command and the owner's switch;
- `bin/burrow-support-principals` (the `AuthorizedPrincipalsCommand`, run as
  `burrow-support-check`), which prints `support-<INSTALL_ID>` only while core's
  `/var/lib/burrow-support/state.json` has `version` 1, `enabled` true, and a repair session whose
  `id` is the certificate key id and whose `not_after` is in the future; otherwise nothing (fail
  closed);
- `bin/burrow-support-shell` (the `ForceCommand`): the shell events JSONL core ingests, a
  `script` transcript under `/var/log/burrow-support/` (root, 0600), and a 15 s re-check that
  ends the shell once its session is gone. Tamper-evident, not tamper-proof against root;
- `bin/burrow-support-setup`, run by cloud-init before the stack starts: the `burrow-support`
  user (bash, NOPASSWD sudo in `/etc/sudoers.d/60-burrow-support`, `visudo -c` checked), the
  `burrow-support-check` user (no login), `/var/lib/burrow-support` (uid/gid 1000, core's app
  user, 0755; `events.jsonl` root:1000 0640), and the drop-in, then
  `systemctl try-reload-or-restart ssh.service`;
- `/var/lib/burrow-support` bind-mounted read-write into core-platform at the same path.

The three scripts are written `encoding: gz+b64` in `user-data`, so a hosted install with
backups and support access stays under DigitalOcean's 64 KiB `user_data` cap. No vendor key ever
goes into `ssh_authorized_keys`, and `host.ssh_authorized_key` is unaffected.

An install that already runs gets the same pieces with
`python3 -m burrow_install support enable-host --manifest <m> --reuse-secrets /opt/burrow/secrets.env`
(as root on the host; `--dry-run` prints the changes). It writes only the files above and
core-platform's support env lines and mount in the live `compose.yaml`, runs
`bin/burrow-support-setup`, then `docker compose up -d --no-deps core-platform`. It never reruns
cloud-init and is idempotent.

## Secret refs

A field ending in `_ref` holds the **name** of a secret, never its value. The name is
`UPPER_SNAKE_CASE`, and a string that is not a name gives `invalid_value`. Customer-supplied values
are provided at render time, never in the manifest. Secrets the install generates itself
(`SECRET_KEY_BASE`, database password, service tokens) have no manifest field at all.

## Error codes

The CLI prints `error <code> at <toml.path>: <message>`, one line per problem, and exits `2`.
A valid manifest prints `ok` and exits `0`.

| Code | Raised when |
|---|---|
| `unsupported_schema_version` | `schema_version` is missing or not `1` |
| `unknown_key` | a key outside this schema, at any depth |
| `unknown_service` | a `[services]` key other than `files`, `memory`, `voice`, `embeddings` or `meetings` |
| `unknown_module` | an `install.modules` entry other than `play` |
| `invalid_type` | a value of the wrong TOML type |
| `invalid_enum` | an enum value outside its allowed set |
| `invalid_value` | a malformed name, URL, email, path, secret ref or empty image ref, or a module listed twice |
| `missing_required` | `install.name` or an endpoint's `name`/`kind`/`base_url` is missing |
| `missing_domain` | `domain.primary` is missing |
| `invalid_domain` | `domain.primary`, `auth_host` or `livekit_host` is not a DNS name |
| `acme_email_required` | `tls = "acme"` without `acme_email` |
| `field_not_applicable` | a field that the selected mode or target does not use |
| `gpu_required` | voice on with `accelerator = "cuda"` and `host.gpu = false` |
| `memory_requires_embeddings` | `services.memory = true` with `services.embeddings = false` |
| `embeddings_endpoint_required` | `embeddings.mode = "endpoint"` without `base_url` |
| `external_oidc_incomplete` | `auth.mode = "external-oidc"` missing issuer, client_id or client_secret_ref |
| `backup_incomplete` | the backup target is missing a field it requires |
| `backup_required_hosted` | `install.hosted` with `backup.target = "none"` and no `hosted_opt_out` |
| `duplicate_endpoint_name` | two `[[models.endpoints]]` entries share a `name` |
| `mac_voice_unsupported` | `target = "mac"` with `services.voice = true` |
| `mac_local_embeddings_unsupported` | `target = "mac"` with `services.embeddings = true`, or an explicit `embeddings.mode = "local"` |
| `hosted_embeddings_required` | `target = "mac"`, memory on, without `[embeddings] mode = "endpoint"` carrying `model` and `api_key_ref` |
| `tunnel_token_ref_missing` | `target = "mac"`, `access.mode = "cloudflare-tunnel"` without `tunnel_token_ref` |
| `tailscale_authkey_ref_missing` | `target = "mac"`, `access.mode = "tailscale"` without `tailscale_authkey_ref` |
| `meetings_media_reach_required` | meetings on without `meetings.media_reach` |
| `invalid_org_name` | `install.org_name` is empty, longer than 80, not printable, padded, or has `"`, `$` or a backtick |
| `invalid_ssh_authorized_key` | `host.ssh_authorized_key` is not one `ssh-ed25519` / `ecdsa-sha2-nistp256` public key |
| `invalid_ssh_user_ca` | `support.ssh_user_ca` is not one or two distinct `ssh-ed25519` public key lines |
| `invalid_support_key` | a `support.vendor_grant_keys[]` `kid` is malformed or repeated, or its `public_key` is not a 32-byte Ed25519 key in base64 / base64url |
| `vapid_requires_single_host` | `push.vapid = "generate-on-host"` with `target = "mac"` |
| `stt_endpoint_unknown` | transcription on and a SET `meetings.stt_endpoint` or `meetings.stt_fallback_endpoint` names no `[[models.endpoints]]` entry (an unset `stt_endpoint` is valid: see `[meetings]`) |
| `intent_endpoint_unknown` | meetings on and `meetings.intent_endpoint` names no `[[models.endpoints]]` entry |
| `intent_endpoint_required` | meetings on and `meetings.intent_provider` set without `meetings.intent_endpoint` |
| `invalid_toml` | the file does not parse as TOML (loader) |
| `unreadable_manifest` | the file cannot be read (loader) |

A value that fails a type or enum check is treated as absent by the cross-field rules, and it
does not raise a second error. So one wrong field produces exactly one error line.

---

## Mapping from the platform target contract (ADR 0003)

| ADR 0003 contract field | Produced from |
|---|---|
| `PHX_SERVER` | Constant `true` (renderer). |
| `PHX_HOST` | `domain.primary` |
| `PORT` | Constant `4000` (renderer; internal only). |
| `DNS_CLUSTER_QUERY` | Blank: a single-host install is one node. |
| `SECRET_KEY_BASE` | Generated at render time; no manifest field. |
| `DEPLOY_TARGET` | `install.name` |
| `PUBLIC_FQDN` | `domain.primary` |
| `PUBLIC_SCHEME` | Constant `https`; both `tls` modes terminate TLS at Caddy. |
| `UPSTREAM_SERVICE` | Constant `core-platform` (registry). |
| `UPSTREAM_PORT` | Constant `4000`. |
| `HEALTHCHECK_URL` | `https://<domain.primary>/health` |
| `PLATFORM_IMAGE` | `images.refs.core-platform`, else the flavour of `install.modules` (`<registry>/core:core` or `<registry>/core:play`). |
| `PROMOTION_CHANNEL` | `day2.upgrade_channel`, acted on by the host updater (see `[day2]`). |
| `PROMOTION_REF` | Not produced: promotion state is private instance state (ADR 0003 §4). |

The manifest also produces values that ADR 0003 predates, and that the renderer (stage 2 of task
01a0d69d) records against their consumers:

- `MEMORY_SERVICE_URL` and `FILES_SERVICE_URL`. Core treats an unset value as the feature being
  off: `apps/platform/config/runtime.exs`, around the `System.get_env("MEMORY_SERVICE_URL")` and
  `System.get_env("FILES_SERVICE_URL")` reads.
- The `OIDC_*` values.

## Rendering

`python3 -m burrow_install render <manifest> --out <dir>` writes one install. Run it with
`PYTHONPATH=deployment/installer`. The target is the manifest's `install.target`; `--target`, if
given, must match it (`target_mismatch`). The service semantics live in
`burrow_install/registry.py`, and each target adds its own output layer (`templates.py` for
`single-host`, `mac.py` for `mac`).

`single-host` writes these files to `--out`:

| File | Mode | Notes |
|---|---|---|
| `compose.yaml` | 0644 | No secret literal. Containers that need secrets read `secrets.env` through `env_file`. |
| `Caddyfile` | 0644 | One site per route. `tls = "internal"` signs with a root that the host generates at first boot. |
| `secrets.env` | 0600 | Holds the generated secrets and the customer secrets that a container reads. |
| `customer-secrets.env` | 0600 | Written only when a customer secret is supplied that no container reads yet. |
| `services.txt` | 0644 | Same as `burrow_install services`. |
| `postgres-init/*.sql` | 0644 | Init SQL declared by the enabled services. |
| `models.json` | 0644 | Written only when `[[models.endpoints]]` is declared. |
| `agent-host.env` | 0600 | `[agents] profile = "contained"` only: the agent-host container's `AGENT_HOST_TOKEN`, and nothing else. |
| `user-data` | 0600 | `#cloud-config` for Ubuntu 24.04. Carries every file above plus `burrow-stack.service` (the install lives under `/opt/burrow`), and with `[agents] profile = "full_machine"` the agent host's units, setup script, env file and sudoers file. |
| `meta-data` | 0644 | NoCloud instance id. |
| `registry-auth.json` | 0600 | Written only with `--registry-auth`. |

Options:

- `--reuse-secrets <secrets.env>` keeps the values an earlier render generated, and drops the
  secrets of services that are now off.
- `--customer-secrets <file>` supplies each `*_ref` value, one `NAME=value` per line.
- `--registry-auth <config.json>` is required when `images.source = "registry"` pulls a private
  default image.

`mac` writes `compose.yaml`, `Caddyfile` (`auto_https off`, one `http://<host>` site per
route, `trusted_proxies static private_ranges`, a 404 for any other Host, and with meetings an
internal-only `:4080` listener that sets `X-Forwarded-Proto: https`, because core's `force_ssl`
redirects a plain internal POST from LiveKit's webhook or the transcriber), `secrets.env`, `customer-secrets.env`,
`services.txt`, `postgres-init/*.sql`, `models.json` and `registry-auth.json` as above, plus
`livekit.yaml` (meetings; no secret, the key pair arrives as `LIVEKIT_KEYS`), `tailscale/*.json`
(tailscale serve configs), `secrets/<REF>` (0600 key files mounted into one container) and,
with `[agents] profile = "contained"`, `agent-host.env` (0600, `AGENT_HOST_TOKEN` only) with
the same `agents` network layout as `single-host`. It
writes no `user-data`/`meta-data`, publishes no port on Caddy, and renders no auth-host alias and
no CA-bundle mount: core reaches `https://<auth_host>` through public DNS and the edge. pocket-id
runs on the bundled postgres (`20-pocket-id.sql`, `DB_CONNECTION_STRING`) with a generated
`STATIC_API_KEY` for first-run bootstrap.

The renderer refuses in these cases:

- `--out` is inside a git work tree (`output_inside_git_worktree`);
- `--out` is not empty (`output_not_empty`);
- a customer secret is missing (`customer_secret_missing`) or shadows a generated name
  (`customer_secret_conflict`);
- `--target` differs from `install.target` (`target_mismatch`);
- `media_reach` `lan`/`tailnet` without `node_ip` and the address cannot be detected
  (`media_ip_undetected`).

To compare two renders without printing a secret, run `burrow_install redact <dir> --out <dir>` on
each and diff the copies. Do not diff the raw directories: `user-data` carries `secrets.env`.

## First admin: `bootstrap-admin`

```
python3 -m burrow_install bootstrap-admin --base https://<auth host> \
  --api-key-file <0600 file holding STATIC_API_KEY> --email <addr> [--username <u>] \
  --link-file <path> [--primary <host> --oidc-secret-file <0600 file>]
```

The non-interactive pocket-id bootstrap for an install provisioned by someone else (a droplet),
where the Mac `setup` CLI does not apply (core task 01a10315; `burrow_install/bootstrap.py`). It
finds or creates the first admin (`setup/pocketid.py` `ensure_admin`), mints a one-time sign-in
code valid for `LOGIN_TTL` (30 minutes), and writes
`https://<auth host>/lc/<code>?redirect=%2Fsettings%2Faccount` to `--link-file` with mode 0600.
stdout is one JSON document, `{"ok": true, "admin": "created"|"exists", "link_file": ...}`; the
link and the API key are never printed. A re-run mints a fresh link. Exit codes: `0` ok, `1`
pocket-id unreachable or erroring (`{"ok": false, "error": ..., "kind": ...}`, `kind` being the
connection class such as `connection_refused`, or `http`), `2` usage (including an API key file
readable by anyone but its owner). With `--primary` and `--oidc-secret-file` (both or neither) it also
registers core's OIDC client (`suite-core`, callback `https://<primary>/auth/oidc/callback`,
PKCE) and the render's `OIDC_CLIENT_SECRET` as its only secret, as the Mac setup CLI's pocket-id
step does: nothing else registers the client on a `single-host` install. The JSON then carries
`"oidc_client": "created"|"exists"`; a re-run registers nothing new.

With `--primary` and `--durable-link-file <path> [--core-base <url>]` it also asks core
(`POST /api/install/handover-link`, bearer `STATIC_API_KEY`, body `{email, sub}`) for the owner's
durable sign-in URL (`https://<primary>/auth/link?token=...`, valid 14 days, usable more than
once) and writes it to that file with mode 0600, for the "ready" email. Core creates the owner's
Burrow user from `sub` if it does not exist yet. A core that is not answering is not fatal: the
JSON reports `"durable_link": "unavailable"` with `durable_link_error`, and the one-time link
is still written.


### Learned default shapes sharing

`[sharing].learned_default_shapes` seeds `LEARNED_DEFAULT_SHAPES` on first boot.
New setup-generated manifests write `true` explicitly under the new-install sharing policy.
Absent/false values remain off; existing singleton rows are never re-enabled
by manifest changes. This shares only five-person-or-larger anonymous aggregate
buckets, through the existing usage broker request, and also requires
`usage_counts`. Raw habit signals and identities never leave the install.
Hosted renderers consume this same manifest/env key, not another channel.
