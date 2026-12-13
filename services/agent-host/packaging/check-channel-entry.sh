#!/bin/sh
# Build-time check: the image's burrow-cli writes a Claude channel entry that
# Claude Code can actually spawn (core task 01a2398a stage 2).
#
# Why: burrow-cli 0.26.0 baked `~/.local/bin/burrow` into every agent's
# `burrow-channel` MCP entry. This image installs the launcher to
# /usr/local/bin and an agent's home has no ~/.local/bin, so Claude Code was
# handed a command that did not exist and no agent's channel ever spawned.
# Nothing failed: the image built, CI pushed it, every agent went deaf.
#
# Run from the Dockerfile as root, after the pinned tools are installed. It:
#   1. creates a throwaway user with a fresh home and NO ~/.local/bin;
#   2. as that user, seeds an agent folder the way src/agents.ts
#      writeConnection does (renderAgentRecord, invented runtime id and token);
#   3. runs /usr/local/bin/burrow claude with the agent unit's PATH
#      (src/units.ts) behind a `claude` stub that records the MCP entries it is
#      given (the real Claude Code never runs) and no terminal;
#   4. asserts the channel entry's command exists and is executable, that
#      `<command> --version` prints the installed CLI's version, and that
#      spawning the entry exactly as Claude would starts the channel server
#      (burrow channel-run writes its state file only once its child spawned);
#   5. deletes the user and its home.
# Any failure exits non-zero, so a broken CLI pin fails the image BUILD and CI
# never pushes it. Prints command paths and state words only, never env values.
#
# Usage: check-channel-entry.sh   (as root; no arguments)
set -eu

here="$(cd "$(dirname "$0")" && pwd)"
launcher=/usr/local/bin/burrow
bun=/usr/local/bin/bun

fail() {
	echo "check-channel-entry: FAIL: $*" >&2
	exit 1
}

[ "$(id -u)" = 0 ] || fail "must run as root (it creates and deletes a throwaway user)"
[ -x "$launcher" ] || fail "$launcher is not installed"
[ -x "$bun" ] || fail "$bun is not installed"

# The launcher's own library dir (install.sh renders it into the launcher).
lib="$(sed -n 's/^BURROW_LIB_DIR="\(.*\)"$/\1/p' "$launcher" | head -n 1)"
[ -n "$lib" ] && [ -f "$lib/src/cli.ts" ] || fail "cannot read BURROW_LIB_DIR from $launcher"

user="burrow-chk-$$"
home="/home/$user"
stubs="$(mktemp -d)"
cleanup() {
	userdel --remove "$user" >/dev/null 2>&1 || true
	rm -rf "$home" "$stubs"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

useradd --create-home --home-dir "$home" --shell /bin/sh "$user"
chmod 0700 "$home"
[ ! -e "$home/.local/bin" ] || fail "$home/.local/bin exists in a fresh home; the check would not test the image layout"

# Stubs, FIRST on PATH for the claude verb only. `claude` records and stores
# the MCP entries (check-channel-entry-claude.mjs); `git` leaves the channel
# plugin checkout alone (it is seeded, and is not what this checks).
cat >"$stubs/claude" <<EOF
#!/bin/sh
exec $bun $here/check-channel-entry-claude.mjs "\$@"
EOF
cat >"$stubs/git" <<'EOF'
#!/bin/sh
if [ "$1" = "clone" ]; then mkdir -p "$3/.git" "$3/src" "$3/node_modules"; : >"$3/src/index.ts"; exit 0; fi
if [ "$1" = "-C" ] && [ "$3" = "checkout" ]; then
	d="$2"
	for a in "$@"; do last="$a"; done
	printf '%s\n' "$last" >"$d/.git/HEAD"
fi
exit 0
EOF
chmod 0755 "$stubs" "$stubs/claude" "$stubs/git"

# Everything below runs AS THE AGENT USER, with the agent unit's environment
# (src/units.ts: HOME, USER, PATH; no secrets exist here to pass).
runuser -u "$user" -- env -i \
	HOME="$home" USER="$user" TERM=dumb \
	PATH="$home/.local/bin:/usr/local/bin:/usr/bin:/bin" \
	CHECK_STUBS="$stubs" CHECK_LAUNCHER="$launcher" CHECK_LIB="$lib" \
	"$bun" "$here/check-channel-entry.mjs" </dev/null ||
	fail "the channel entry check failed (above)"

echo "check-channel-entry: OK"
