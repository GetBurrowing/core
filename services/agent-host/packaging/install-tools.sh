#!/bin/sh
# Install the agent host's pinned tools, system-wide, as root
# (core task 01a10322 stage 3). Used by BOTH capability profiles:
#   contained     the Dockerfile, at image build time;
#   full_machine  burrow-agent-host-setup.service, on the host, at first boot.
#
# Usage: install-tools.sh <versions.env>
#
# Installs node (nodejs.org tarball, sha256-checked), bun, Claude Code and the
# Codex CLI (npm, global), the pi coding agent (npm, global, no install
# scripts; the engine of the openai_compatible harness) with its third-party
# notices, and burrow-cli at a pinned commit. Everything lands
# under /usr/local so every agent user can run it and none can modify it.
# Idempotent: a tool already at its pinned version is left alone.
set -eu

versions="${1:?usage: install-tools.sh <versions.env>}"
# shellcheck disable=SC1090
. "$versions"
for name in NODE_VERSION BUN_VERSION CLAUDE_CODE_VERSION CODEX_VERSION; do
	eval "value=\${$name:-}"
	[ -n "$value" ] || { echo "install-tools: $name is not set in $versions" >&2; exit 1; }
done
# burrow-cli's pin. Blank is unset.
cli_ref="$(printf '%s' "${BURROW_CLI_REF:-}" | tr -d '[:space:]')"
[ -n "$cli_ref" ] || { echo "install-tools: BURROW_CLI_REF is not set in $versions" >&2; exit 1; }

case "$(uname -m)" in
x86_64) node_arch=x64 ;;
aarch64 | arm64) node_arch=arm64 ;;
*) echo "install-tools: unsupported machine $(uname -m)" >&2; exit 1 ;;
esac

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT INT TERM

# node
if [ "$(/usr/local/bin/node --version 2>/dev/null || true)" != "v$NODE_VERSION" ]; then
	tarball="node-v$NODE_VERSION-linux-$node_arch.tar.xz"
	curl -fsSL "https://nodejs.org/dist/v$NODE_VERSION/$tarball" -o "$tmp/$tarball"
	curl -fsSL "https://nodejs.org/dist/v$NODE_VERSION/SHASUMS256.txt" -o "$tmp/SHASUMS256.txt"
	want="$(grep "  $tarball\$" "$tmp/SHASUMS256.txt" | cut -d' ' -f1)"
	have="$(sha256sum "$tmp/$tarball" | cut -d' ' -f1)"
	if [ -z "$want" ] || [ "$want" != "$have" ]; then
		echo "install-tools: $tarball does not match nodejs.org's SHASUMS256.txt" >&2
		exit 1
	fi
	tar -xJf "$tmp/$tarball" -C /usr/local --strip-components=1 \
		--exclude=CHANGELOG.md --exclude=LICENSE --exclude=README.md
fi

# bun
if [ "$(/usr/local/bin/bun --version 2>/dev/null || true)" != "$BUN_VERSION" ]; then
	curl -fsSL https://bun.sh/install -o "$tmp/bun-install.sh"
	BUN_INSTALL=/usr/local bash "$tmp/bun-install.sh" "bun-v$BUN_VERSION" >/dev/null
	chmod 0755 /usr/local/bin/bun
fi

# Claude Code and Codex. Agents never update them: burrow-agent@.service sets
# DISABLE_AUTOUPDATER=1, and /usr/local is not theirs to write.
npm install --global --no-fund --no-audit --loglevel=error \
	"@anthropic-ai/claude-code@$CLAUDE_CODE_VERSION" "@openai/codex@$CODEX_VERSION"

# The pi coding agent, the openai_compatible harness's engine (core task
# 01a2337d). --ignore-scripts: nothing in its tree runs at install time. Its
# tree's licences and notices ship beside it (third-party-notices.mjs).
# Optional: a full_machine host's versions.env from before the pin has none,
# and its other tools must still install.
pi_version="$(printf '%s' "${PI_CODING_AGENT_VERSION:-}" | tr -d '[:space:]')"
if [ -n "$pi_version" ]; then
	npm install --global --ignore-scripts --no-fund --no-audit --loglevel=error \
		"@earendil-works/pi-coding-agent@$pi_version"
	notices=/usr/local/share/doc/burrow-agent-host
	mkdir -p "$notices"
	/usr/local/bin/node "$(dirname "$0")/third-party-notices.mjs" \
		"$(npm root --global)/@earendil-works/pi-coding-agent" "$notices/pi-coding-agent-THIRD_PARTY_NOTICES"
else
	echo "install-tools: PI_CODING_AGENT_VERSION is not set in $versions; openai_compatible agents cannot run here" >&2
fi

# burrow-cli, from the pinned commit. Its installer asks before replacing an
# existing `burrow`, so remove it first; stdin is /dev/null so no prompt can
# ever block a boot. The `suite` alias an older pin installed goes too: from
# 0.10.0 nothing here calls it.
curl -fsSL "https://raw.githubusercontent.com/GetBurrowing/burrow-cli/$cli_ref/install.sh" \
	-o "$tmp/burrow-install.sh"
rm -f /usr/local/bin/burrow /usr/local/bin/suite
# burrow-cli's install.sh (9a8ef75 and later) reads BURROW_CLI_REF.
PATH="/usr/local/bin:$PATH" BURROW_CLI_REF="$cli_ref" XDG_BIN_HOME=/usr/local/bin \
	XDG_DATA_HOME=/usr/local/share sh "$tmp/burrow-install.sh" </dev/null >/dev/null
chmod -R a+rX /usr/local/share/burrow

echo "install-tools: node $(/usr/local/bin/node --version) bun $(/usr/local/bin/bun --version)" \
	"claude $CLAUDE_CODE_VERSION codex $CODEX_VERSION pi ${pi_version:-none} burrow $(/usr/local/bin/burrow --version)"
