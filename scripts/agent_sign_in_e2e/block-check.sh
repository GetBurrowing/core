#!/bin/bash
# Does services/agent-host/src/nonet.ts really keep `claude auth status` off
# the network on THIS machine? Core task 01a29d2c.
#
#   sudo bash scripts/agent_sign_in_e2e/block-check.sh
#
# Needs root, systemd, openssl, bun and the pinned Claude Code (a full_machine
# host has them all). BUN, CLAUDE and AGENT_HOST_SRC name other copies.
#
# SAFE ON A REAL HOST. Everything runs in one transient unit with a private,
# empty network, its own /etc/hosts and its own CA bundle, so nothing here can
# reach Anthropic or this host's services; block_check.ts refuses to start
# when that is not so. The logins are made up. It creates one user, that
# user's home and transient units, all with random names, and removes them.
#
# In a throwaway container that already has no network, whose api.anthropic.com,
# platform.claude.com, console.anthropic.com, claude.ai and claude.com are
# 127.0.0.1: add --throwaway-container. That one appends to the CA bundle.
#
# One line per check; exit 1 when any failed. A check this container cannot run
# is named as such ("could not check here"); on a real host it is a failure. No token or JSON is printed.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ "$(id -u)" = 0 ] || { echo "run it as root" >&2; exit 2; }
src="${AGENT_HOST_SRC:-$here/../../services/agent-host/src}"
[ -f "$src/nonet.ts" ] || src=/opt/burrow/agent-host/src
[ -f "$src/nonet.ts" ] || { echo "nonet.ts not found; set AGENT_HOST_SRC" >&2; exit 2; }
bun="$(readlink -f "${BUN:-/usr/local/bin/bun}")"
claude="$(readlink -f "${CLAUDE:-/usr/local/bin/claude}")"
[ -x "$bun" ] && [ -x "$claude" ] || { echo "bun or claude not found; set BUN and CLAUDE" >&2; exit 2; }

hex() { od -An -tx1 -N"$1" /dev/urandom | tr -d ' \n'; }
id="$(hex 4)-$(hex 2)-4$(hex 2 | cut -c2-4)-8$(hex 2 | cut -c2-4)-$(hex 6)"
user="agent-${id##*-}" # what services/agent-host/src/ids.ts calls it
home="/home/$user"
unit="sign-in-block-check-${id##*-}"
cleanup() {
  systemctl stop "$unit.service" 2>/dev/null || true
  userdel -r "$user" 2>/dev/null || true
  if id "$user" >/dev/null 2>&1 || [ -e "$home" ]; then echo "LEFT BEHIND: user $user or $home"; else echo "removed: user $user, $home, unit $unit"; fi
}
trap cleanup EXIT
useradd --create-home --shell /bin/bash "$user"
rig="$home/rig"
mkdir "$rig" "$rig/src"
cp "$src"/*.ts "$rig/src/"
cp "$here/block_check.ts" "$rig/"
cp "$bun" "$rig/bun"
cp "$claude" "$rig/claude"
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$rig/k.pem" -out "$rig/c.pem" -days 2 -subj /CN=stub \
  -addext "subjectAltName=DNS:api.anthropic.com,DNS:platform.claude.com,DNS:console.anthropic.com,DNS:claude.ai,DNS:claude.com" \
  -addext "basicConstraints=critical,CA:TRUE" 2>/dev/null
printf '127.0.0.1 localhost api.anthropic.com platform.claude.com console.anthropic.com claude.ai claude.com\n' > "$rig/hosts"
chmod -R a+rX "$rig"
chmod 0600 "$rig/k.pem"
chmod 0755 "$home"

commit="$(git -C "$here" rev-parse --short HEAD 2>/dev/null || echo "${COMMIT:-unknown}")"
echo "commit $commit, nonet.ts $(sha256sum "$src/nonet.ts" | cut -c1-12), $(. /etc/os-release && echo "$PRETTY_NAME"), $(uname -rm)"
run=("$rig/bun" run "$rig/block_check.ts" "$id" "$rig")
if [ "${1:-}" = "--throwaway-container" ]; then
  cat "$rig/c.pem" >> /etc/ssl/certs/ca-certificates.crt
  THROWAWAY_CONTAINER=1 "${run[@]}"
else
  systemd-run --quiet --pipe --wait --collect --unit="$unit" \
    -p PrivateNetwork=yes \
    -p "BindReadOnlyPaths=$rig/hosts:/etc/hosts" \
    -p "BindReadOnlyPaths=$rig/c.pem:/etc/ssl/certs/ca-certificates.crt" \
    "${run[@]}"
fi
