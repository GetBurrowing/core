#!/bin/sh
# Install the agent host's pinned tools, system-wide, as root
# (core task 01a10322 stage 3). Used by BOTH capability profiles:
#   contained     the Dockerfile, at image build time;
#   full_machine  burrow-agent-host-setup.service, on the host, at first boot.
#
# Usage: install-tools.sh <versions.env>
#
# Installs node (nodejs.org tarball, sha256-checked), bun (its GitHub release,
# sha256-checked), Claude Code and the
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
x86_64)
	node_arch=x64
	# bun's plain x64 build needs AVX2; its own installer looks the same way.
	if grep -q avx2 /proc/cpuinfo; then bun_target=linux-x64; else bun_target=linux-x64-baseline; fi
	;;
aarch64 | arm64) node_arch=arm64 bun_target=linux-aarch64 ;;
*) echo "install-tools: unsupported machine $(uname -m)" >&2; exit 1 ;;
esac

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT INT TERM

# Downloads only (core task 01a2accc): up to 5 tries, 2, 4, 8 and 16 s apart.
# One 503 ended an image build, and with it a release. npm and bun try their
# own downloads again. A checksum is compared once, after this.
retry() { # what command [arg...]
	r_what=$1 r_try=1 r_pause=${INSTALL_TOOLS_BACKOFF:-2}
	shift
	while :; do
		r_code=0
		"$@" </dev/null || r_code=$?
		[ "$r_code" -ne 0 ] || return 0
		if [ "$r_try" -ge 5 ]; then
			echo "install-tools: $r_what failed 5 times (last exit $r_code)" >&2
			return "$r_code"
		fi
		echo "install-tools: $r_what failed (try $r_try of 5, exit $r_code); trying again in ${r_pause}s" >&2
		sleep "$r_pause"
		r_try=$((r_try + 1))
		r_pause=$((r_pause * 2))
	done
}
fetch() { # url file
	retry "download of $1" curl -fsSL --connect-timeout 20 --max-time 600 -o "$2" "$1"
}
check_sha256() { # name: $tmp/<name> against its line in $tmp/SHASUMS256.txt
	want="$(grep "  $1\$" "$tmp/SHASUMS256.txt" | cut -d' ' -f1)"
	have="$(sha256sum "$tmp/$1" | cut -d' ' -f1)"
	[ -n "$want" ] && [ "$want" = "$have" ] && return 0
	echo "install-tools: $1 does not match its release's SHASUMS256.txt" >&2
	return 1
}

# node
if [ "$(/usr/local/bin/node --version 2>/dev/null || true)" != "v$NODE_VERSION" ]; then
	tarball="node-v$NODE_VERSION-linux-$node_arch.tar.xz"
	fetch "https://nodejs.org/dist/v$NODE_VERSION/$tarball" "$tmp/$tarball"
	fetch "https://nodejs.org/dist/v$NODE_VERSION/SHASUMS256.txt" "$tmp/SHASUMS256.txt"
	check_sha256 "$tarball"
	tar -xJf "$tmp/$tarball" -C /usr/local --strip-components=1 \
		--exclude=CHANGELOG.md --exclude=LICENSE --exclude=README.md
fi

# bun, straight from its GitHub release: its install script checks no checksum.
if [ "$(/usr/local/bin/bun --version 2>/dev/null || true)" != "$BUN_VERSION" ]; then
	bun_release="https://github.com/oven-sh/bun/releases/download/bun-v$BUN_VERSION"
	fetch "$bun_release/bun-$bun_target.zip" "$tmp/bun-$bun_target.zip"
	fetch "$bun_release/SHASUMS256.txt" "$tmp/SHASUMS256.txt"
	check_sha256 "bun-$bun_target.zip"
	unzip -oq "$tmp/bun-$bun_target.zip" -d "$tmp"
	# install, not a write in place: a running bun keeps its own file.
	install -m 0755 "$tmp/bun-$bun_target/bun" /usr/local/bin/bun.new
	mv /usr/local/bin/bun.new /usr/local/bin/bun
	ln -sf bun /usr/local/bin/bunx
fi

# Claude Code and Codex. Agents never update them: burrow-agent@.service sets
# DISABLE_AUTOUPDATER=1, and /usr/local is not theirs to write.
npm install --global --no-fund --no-audit --loglevel=error \
	"@anthropic-ai/claude-code@$CLAUDE_CODE_VERSION" "@openai/codex@$CODEX_VERSION"

# Codex sends no analytics to OpenAI (core task 01a2ad90); by itself it does with
# a person's own sign-in. In Codex's system-wide file, not in each agent's: an
# owner's own `analytics` entry wins over it and is never doubled, and Burrow
# doesn't see the agent's settings as changed. A file somebody else put there stays.
codex_config=/etc/codex/config.toml
if [ ! -e "$codex_config" ]; then
	mkdir -p "${codex_config%/*}"
	printf '# Set by Burrow for every agent here. An agent'"'"'s own [analytics] wins.\n[analytics]\nenabled = false\n' > "$codex_config"
	chmod 0755 "${codex_config%/*}" && chmod 0644 "$codex_config"
elif ! grep -q analytics "$codex_config"; then
	echo "install-tools: $codex_config is not Burrow's and says nothing about analytics; left as it is" >&2
fi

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
fetch "https://raw.githubusercontent.com/GetBurrowing/burrow-cli/$cli_ref/install.sh" \
	"$tmp/burrow-install.sh"
rm -f /usr/local/bin/burrow /usr/local/bin/suite
# burrow-cli's install.sh (9a8ef75 and later) reads BURROW_CLI_REF. It downloads
# the pinned commit and its dependencies, and moves them into place at the end,
# so the whole of it can run again.
retry "burrow-cli's installer" env PATH="/usr/local/bin:$PATH" BURROW_CLI_REF="$cli_ref" \
	XDG_BIN_HOME=/usr/local/bin XDG_DATA_HOME=/usr/local/share \
	sh "$tmp/burrow-install.sh" >/dev/null
chmod -R a+rX /usr/local/share/burrow

# pdftoppm and pdftotext: Claude Code reads a PDF of more than 10 pages with the
# first, and falls back on the second when a PDF is refused. The image has them
# from its Dockerfile, so this is for a full_machine host, once. Last and
# never fatal: agents run without it, and the next run tries again.
# NEEDRESTART_SUSPEND: installing it restarts none of the host's services.
#
# Only the downloads have a time limit. A dpkg that is killed while it unpacks
# refuses every later installation on the host, so that part has none, and with
# systemd it runs in a unit of its own: the units this script runs in end after
# 30 or 60 minutes, whatever took so long, and everything in them with it.
if ! command -v pdftoppm >/dev/null 2>&1 || ! command -v pdftotext >/dev/null 2>&1; then
	apart=""
	[ ! -d /run/systemd/system ] || apart="systemd-run --quiet --wait --collect"
	download() { timeout 300 apt-get -o DPkg::Lock::Timeout=120 "$@" </dev/null >/dev/null; }
	{
		download update &&
			download install --download-only -y --no-install-recommends poppler-utils &&
			$apart env DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 \
				apt-get -o DPkg::Lock::Timeout=120 install --no-download -y --no-install-recommends poppler-utils </dev/null >/dev/null
	} || echo "install-tools: poppler-utils could not be installed; agents cannot read PDFs of more than 10 pages" >&2
fi

echo "install-tools: node $(/usr/local/bin/node --version) bun $(/usr/local/bin/bun --version)" \
	"claude $CLAUDE_CODE_VERSION codex $CODEX_VERSION pi ${pi_version:-none} burrow $(/usr/local/bin/burrow --version)"
