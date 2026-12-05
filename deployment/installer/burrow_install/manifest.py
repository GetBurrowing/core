"""Install manifest schema v1: shape, defaults and loading.

The schema is data (``SCHEMA``) so that the validator's unknown-key check and
the reference in ``deployment/schema/install-manifest.md`` describe the same
set of keys. Cross-field rules live in ``validate.py``.
"""

import tomllib

from . import registry


class Field:
    """A leaf key: its TOML type, allowed values and default."""

    def __init__(self, kind, default=None, choices=None):
        self.kind = kind  # "str" | "bool" | "int" | "enum" | "set"
        self.default = default
        self.choices = choices


class ArrayOf:
    """An array of tables (``[[models.endpoints]]``)."""

    def __init__(self, item):
        self.item = item


def _str():
    return Field("str")


def _bool(default=False):
    return Field("bool", default=default)


def _enum(choices, default=None):
    return Field("enum", default=default, choices=tuple(choices))


def _set(choices):
    """An array of distinct strings, each one of ``choices``; default empty."""
    return Field("set", default=(), choices=tuple(choices))


SIZE_TIERS = ("small", "medium", "large")
TLS_MODES = ("acme", "internal")
ACCELERATORS = ("cpu", "cuda")
EMBEDDINGS_MODES = ("local", "endpoint")
ENDPOINT_KINDS = ("local", "hosted", "byo")
AUTH_MODES = tuple(registry.AUTH_CONTAINERS)
BACKUP_TARGETS = ("none", "local-path", "s3-compatible")
IMAGE_SOURCES = ("registry", "preloaded")
UPGRADE_CHANNELS = ("stable", "edge", "candidate", "pinned")
# Render targets (task 01a0d6ab). ``single-host`` is ADR 0053's VM target and
# the default, so a manifest without ``install.target`` renders unchanged.
TARGETS = ("single-host", "mac")
ACCESS_MODES = ("cloudflare-tunnel", "tailscale")
MEDIA_REACH = ("lan", "tailnet", "public")
# Native agents (core task 01a10322 stage 3). A manifest WITHOUT an [agents]
# table is "off" (validate.validate sets it), so every manifest written before
# this table existed renders byte-unchanged; a table that omits `profile` gets
# "full_machine", the profile for a VM we provision.
AGENT_PROFILES = ("full_machine", "contained", "off")
# How native agents log in to Claude (core task 01a17b10): "api_key" (the
# shipped default) or "operator" (no API key; a human attaches to the agent's
# pane and logs in to Claude Code there). Rendered into core's env as
# NATIVE_AGENT_LOGIN.
AGENT_LOGINS = ("api_key", "operator")
# Web Push keys (core task 01a10315 stage 1). "off" renders nothing (every
# manifest written before the [push] table renders byte-unchanged);
# "generate-on-host" makes the host generate a VAPID key pair at first start
# (bin/burrow-vapid), so the private key never exists anywhere but the box.
VAPID_MODES = ("off", "generate-on-host")
# TLS vocabulary of core's mail accounts (`smtp_tls`) and of
# Platform.Mail.System (SYSTEM_SMTP_TLS).
SMTP_TLS_MODES = ("tls", "starttls", "none")
# [sharing] keys (core task 01a1b678): Platform.Sharing.registry/0, in order.
# `setup init` writes each as explicit true into a NEW manifest.
SHARING_KEYS = ("feedback", "usage_counts", "friction_reports", "help_channel_reports", "instruction_updates", "learned_default_shapes")
# Where the local embeddings model comes from (core task 01a10315 stage 6).
# "operator" (the default, every manifest written before this knob): the
# operator places models/<file> on the host before the stack starts.
# "download": the host fetches it at first boot from a pinned URL and checks
# its sha256 (bin/burrow-fetch-model, registry.EMBEDDINGS_MODEL_SOURCE).
MODEL_SOURCES = ("operator", "download")
# [support] access_default (core task 01a1b362 stage 3): core's
# SUPPORT_ACCESS_DEFAULT, where exactly "on" seeds the switch on.
SUPPORT_ACCESS_DEFAULTS = ("on", "off")
# The meeting intent classifier's install-level model (core task 01a1e5da
# stage 4): core's Platform.Meetings.IntentModel providers. No default: unset
# leaves meeting intent off unless the classifier's agent brings its own model.
INTENT_PROVIDERS = ("anthropic", "openai", "ollama")

# Every key the manifest may contain, at every depth. A key outside this tree
# is `unknown_key` (or `unknown_service` under [services]), so a typo can never
# silently leave a knob at its default.
SCHEMA = {
    "schema_version": Field("int"),
    "install": {
        "name": _str(),
        "size_tier": _enum(SIZE_TIERS, "small"),
        "target": _enum(TARGETS, "single-host"),
        # Build-time modules (ADR 0055): selects the core image flavour.
        "modules": _set(registry.MODULES),
        # An install we provision and run for a customer (core task 01a17b10
        # stage 5). A hosted install must have a backup target: the validator
        # refuses `[backup] target = "none"` unless `backup.hosted_opt_out`.
        "hosted": _bool(False),
        # The root org's display name (core task 01a10315). Rendered into
        # core-platform's env as ROOT_ORG_NAME, which core reads at FIRST
        # migrate only (migration 20260519143620_seed_root_orgs).
        "org_name": _str(),
    },
    "domain": {
        "primary": _str(),
        "tls": _enum(TLS_MODES, "acme"),
        "acme_email": _str(),
        # Defaults: auth.<primary> and livekit.<primary>. Overridable so a
        # non-apex primary can use flat names (one label below the zone).
        "auth_host": _str(),
        "livekit_host": _str(),
    },
    "host": {
        "gpu": _bool(False),
        # One OpenSSH public key for the cloud image's default user
        # (cloud-config ssh_authorized_keys; target single-host only).
        "ssh_authorized_key": _str(),
    },
    "services": {knob: _bool(False) for knob in registry.OPTIONAL_SERVICES},
    "voice": {
        "accelerator": _enum(ACCELERATORS, "cpu"),
    },
    "embeddings": {
        "mode": _enum(EMBEDDINGS_MODES, "local"),
        "base_url": _str(),
        "api_key_ref": _str(),
        # mode = "endpoint" only. Unset model keeps the literal "embeddings"
        # (the llama.cpp alias); unset query_prefix keeps memory-service's
        # BGE prefix, and "" sends queries unprefixed (hosted OpenAI).
        "model": _str(),
        "query_prefix": _str(),
        "model_source": _enum(MODEL_SOURCES, "operator"),
    },
    "models": {
        "endpoints": ArrayOf(
            {
                "name": _str(),
                "kind": _enum(ENDPOINT_KINDS),
                "base_url": _str(),
                "api_key_ref": _str(),
            }
        ),
    },
    "auth": {
        "mode": _enum(AUTH_MODES, "bundled-pocket-id"),
        "issuer": _str(),
        "client_id": _str(),
        "client_secret_ref": _str(),
    },
    "backup": {
        "target": _enum(BACKUP_TARGETS, "none"),
        "path": _str(),
        "bucket": _str(),
        "endpoint": _str(),
        "region": _str(),
        "access_key_ref": _str(),
        "secret_key_ref": _str(),
        # Nightly retention: the newest `keep` snapshots survive.
        "keep": Field("int", default=14),
        # hosted installs only: the explicit "no backups, on purpose".
        "hosted_opt_out": _bool(False),
    },
    "images": {
        # Exactly ONE of the two, no default (a default would name one
        # publisher): `registry` is the path the Burrow images are pulled
        # from (<registry>/core, task 01a14dd8); `image_namespace` is the
        # LEGACY Docker Hub namespace (task 01a14b9e), still accepted with a
        # deprecation warning. See registry.image_repo.
        "registry": _str(),
        "image_namespace": _str(),
        "source": _enum(IMAGE_SOURCES, "registry"),
        # The default images are public (core task 01a10315 stage 2: the
        # ghcr.io/getburrowing images went public 2026-10-30), so source =
        # "registry" needs no pull credential. Default false keeps every
        # earlier manifest's behaviour: a private default image then needs
        # --registry-auth.
        "public": _bool(False),
        "refs": {container: _str() for container in registry.ALL_CONTAINERS},
    },
    # target = "mac" only: how the public hostnames reach this machine.
    "access": {
        "mode": _enum(ACCESS_MODES, "cloudflare-tunnel"),
        "tunnel_token_ref": _str(),
        "tailscale_authkey_ref": _str(),
    },
    # services.meetings = true only; ignored while it is off, so flipping the
    # knob back is a one-field change.
    "meetings": {
        "media_reach": _enum(MEDIA_REACH),
        "node_ip": _str(),
        # media_reach = "public" only: an optional DNS-only (grey-cloud) A
        # record the setup CLI's ddns job keeps pointed at the public IP.
        "media_host": _str(),
        "transcription": _bool(False),
        "stt_endpoint": _str(),
        "stt_model": _str(),
        # Core task 01a223a2 stage 2: a second [[models.endpoints]] entry the
        # transcriber falls back to (STT_FALLBACK_*). Unset, with a declared
        # primary and the local speech server running, the local server is
        # the implicit backup. Unset stt_endpoint with the local server
        # running makes the local server the primary.
        "stt_fallback_endpoint": _str(),
        "stt_fallback_model": _str(),
        # Core task 01a22918 stage 1: with stt_endpoint = "install-relay" (a
        # hosted install), the install's OWN [[models.endpoints]] STT entry,
        # which core's relay uses while Burrow Cloud credits are off. Rendered
        # into core-platform only (MEETINGS_STT_CUSTOMER_*), never the
        # transcriber, which talks to core alone on a relay install.
        "stt_own_endpoint": _str(),
        # Meeting intent model (core task 01a1e5da stage 4): rendered into
        # core-platform's env as MEETINGS_INTENT_* (registry.meetings_intent_env).
        # intent_endpoint names a [[models.endpoints]] entry, like stt_endpoint.
        "intent_provider": _enum(INTENT_PROVIDERS),
        "intent_endpoint": _str(),
        "intent_model": _str(),
    },
    # Burrow Cloud link (core task 01a22918 stage 1), hosted installs only.
    # cloud_url is non-secret (core-platform's BURROW_CLOUD_URL);
    # link_token_ref names a customer secret rendered into core-platform's
    # secrets.env as BURROW_CLOUD_LINK_TOKEN. Both or neither: with both set
    # core's Platform.Hosting.CloudLink polls the cloud for its credit state.
    "hosting": {
        "cloud_url": _str(),
        "link_token_ref": _str(),
    },
    # Day-2 operations (ADR 0053). upgrade_channel is acted on: the host
    # updater's CHANNEL (templates.updater_settings; pinned when
    # images.refs.core-platform is set or images are preloaded). phone_home
    # stays reserved: validated, not acted on.
    "day2": {
        "upgrade_channel": _enum(UPGRADE_CHANNELS, "stable"),
        "phone_home": _bool(False),
    },
    # Native agents' capability profile: install config, realised by
    # packaging. Core never branches on it; the agent host reports it.
    "agents": {
        "profile": _enum(AGENT_PROFILES, "full_machine"),
        "login": _enum(AGENT_LOGINS, "api_key"),
        # Full root (core task 01a17b10 stage 3): false unless the install
        # explicitly enables it. contained: the container runtime socket is
        # mounted into the agent-host container (exactly one mount).
        # full_machine: the host is already root, so no mount; the host just
        # advertises full_root in its hello. Gates the admin_restart,
        # admin_deploy and admin_rollback tools.
        "full_root": _bool(False),
        # Core's starter allowance for Burrow (optional): a secret ref, read
        # from --customer-secrets like auth.client_secret_ref, for an
        # Anthropic API key. Rendered into core-platform's secrets.env as
        # STARTER_ANTHROPIC_API_KEY. The spend cap is set on the key at
        # Anthropic's console; nothing here or in core enforces one.
        "starter_api_key_ref": _str(),
    },
    # External feedback (core task 01a1a6a5 stage 4). NO default: unset means
    # "follow install.hosted", so a hosted install renders
    # FEEDBACK_POLICY=quarantined into core's environment and a self-hosted
    # one renders nothing. An explicit value wins either way.
    "feedback": {
        "enabled": Field("bool"),
    },
    # Runtime plugins (core ADR 0065). NO default: core's prod release loads
    # plugins from /data/platform/plugins when PLATFORM_PLUGINS_DIR is unset,
    # so absent or true renders nothing and every existing manifest renders
    # byte-unchanged. Only an explicit false renders the off switch.
    "plugins": {
        "enabled": Field("bool"),
    },
    # Sharing with Burrow (core task 01a1b678 stage 1): one switch per
    # `Platform.Sharing.registry/0` key. NO defaults: an absent key renders
    # exactly what it rendered before this table existed, so an existing
    # manifest is unchanged. `setup init` writes all four as explicit true
    # into a NEW manifest only. Each value seeds the install's row once;
    # after that the owner's switch in Settings wins.
    "sharing": {key: Field("bool") for key in SHARING_KEYS},
    # The install-wide system sender (core Platform.Mail.System): invite and
    # sign-in mail from the install itself. NO defaults except the TLS mode:
    # an absent smtp_host renders nothing and core's sender stays off.
    "system_mail": {
        "from": _str(),
        "smtp_host": _str(),
        "smtp_port": Field("int"),
        "smtp_username": _str(),
        "smtp_password_ref": _str(),
        "smtp_tls": _enum(SMTP_TLS_MODES, "starttls"),
    },
    # Web Push (VAPID) keys for core (core task 01a10315 stage 1).
    "push": {
        "vapid": _enum(VAPID_MODES, "off"),
    },
    # Vendor support access (core task 01a1b362 stage 3, ADR 0059). The vendor's
    # support system passes this block; nothing in code renders it by default.
    # ABSENT (validate.validate sets it to None) renders nothing at all, so
    # every manifest written before it renders byte-unchanged and core refuses
    # every grant (no vendor key: the grant route is a 404).
    "support": {
        # Seeds core's switch at FIRST migrate only (SUPPORT_ACCESS_DEFAULT).
        "access_default": _enum(SUPPORT_ACCESS_DEFAULTS, "off"),
        # Display name only (SUPPORT_VENDOR_NAME).
        "vendor_name": _str(),
        # The PUBLIC halves of the grant-signing keys (SUPPORT_VENDOR_KEYS).
        "vendor_grant_keys": ArrayOf({"kid": _str(), "public_key": _str()}),
        # The SSH user CA's PUBLIC key (ssh-ed25519 only). Set, the host gets
        # the burrow-support user, sshd drop-in and principals command; two
        # lines (newline-separated) during a CA rollover.
        "ssh_user_ca": _str(),
        # INSTALL_ID, "this install's id as the vendor knows it". Unset, it
        # is install.name.
        "install_id": _str(),
    },
}


class ManifestLoadError(Exception):
    """The file could not be read or is not TOML."""

    def __init__(self, code, message):
        super().__init__(message)
        self.code = code
        self.message = message


def load(path):
    """Read and parse a manifest file into a plain dict."""
    try:
        with open(path, "rb") as handle:
            return tomllib.load(handle)
    except OSError as exc:
        raise ManifestLoadError("unreadable_manifest", exc.strerror or str(exc)) from exc
    except tomllib.TOMLDecodeError as exc:
        raise ManifestLoadError("invalid_toml", str(exc)) from exc


def _defaults(spec):
    if isinstance(spec, Field):
        return spec.default
    if isinstance(spec, ArrayOf):
        return []
    return {key: _defaults(child) for key, child in spec.items()}


def normalize(raw, spec=SCHEMA):
    """Overlay ``raw`` on the schema defaults. Unknown keys are dropped.

    Only meaningful for a manifest that ``validate.validate`` accepted; it does
    not re-check types.
    """
    if isinstance(spec, Field):
        return raw
    if isinstance(spec, ArrayOf):
        return [normalize(item, spec.item) for item in raw]
    out = {}
    for key, child in spec.items():
        if isinstance(raw, dict) and key in raw:
            out[key] = normalize(raw[key], child)
        else:
            out[key] = _defaults(child)
    return out
