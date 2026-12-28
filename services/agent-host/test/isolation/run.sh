#!/bin/bash
# Run the agent host's tests on test-host: typecheck, the unit tests and the
# isolation tests inside a throwaway systemd container.
# Usage (on test-host): run.sh <checkout of services/agent-host> [mutant]
#   mutant  share_net     the sandbox keeps the host's network (src/sandbox.ts --share-net)
#           show_env_dir  the sandbox sees /etc/burrow-agents
#           script_in_run  the sandbox script goes back under /run (sandbox_exec.ts)
#           With a mutant only test/isolation_sandbox.test.ts runs, against the
#           mutated copy; the matching probes must fail.
# /run is noexec, as on Ubuntu 24.04.
# Extra podman run flags: ISO_PODMAN_FLAGS. On an SELinux host the sandbox tests
# need "--security-opt label=disable --security-opt unmask=/proc/*", or bwrap
# cannot mount /proc in this container. For this throwaway container only.
# Names: ISO_ID (default the task id).
# Every container and image name carries the id; all are removed on exit.
set -euo pipefail
SRC="$(cd "$1" && pwd)"
MUTANT="${2:-}"
ID="${ISO_ID:-01a10322-e24f-7001-8356-98259d347cbe}"
IMG="localhost/agent-host-isolation-$ID:latest"
CTR="agent-host-isolation-$ID${MUTANT:+-$MUTANT}"
cleanup() { podman rm -f "$CTR" >/dev/null 2>&1 || true; }
trap cleanup EXIT

case "$MUTANT" in
  "") mutate=true; tests="" ;;
  share_net) mutate="sed -i 's/if (mutation.shareNet === true)/if (true)/' src/sandbox.ts && grep -c 'if (true)' src/sandbox.ts"; tests="test/isolation_sandbox.test.ts" ;;
  show_env_dir) mutate="sed -i 's/if (mutation.showEnvDir === true)/if (true)/' src/sandbox.ts && grep -c 'if (true)' src/sandbox.ts"; tests="test/isolation_sandbox.test.ts" ;;
  script_in_run) mutate="sed -i 's|return .*sandbox-exec.;|return RUN_DIR + \"/\" + agentId + \"/sandbox-exec\";|' src/ids.ts && grep -n 'sandbox-exec' src/ids.ts"; tests="test/isolation_sandbox.test.ts" ;;
  *) echo "unknown mutant $MUTANT" >&2; exit 2 ;;
esac

podman build -q -t "$IMG" -f "$SRC/test/isolation/Containerfile" "$SRC" >/dev/null
# shellcheck disable=SC2086
podman run -d --name "$CTR" --systemd=always --tmpfs /run:rw,nosuid,nodev,noexec --tmpfs /tmp ${ISO_PODMAN_FLAGS:-} \
  -v "$SRC:/app:z,ro" "$IMG" >/dev/null
for _ in $(seq 1 60); do
  state="$(podman exec "$CTR" systemctl is-system-running 2>/dev/null || true)"
  case "$state" in running|degraded) break ;; esac
  sleep 1
done
echo "systemd: $state"
podman exec "$CTR" sh -c "cp -r /app /src && cd /src && rm -rf node_modules && $mutate && bun install --frozen-lockfile >/dev/null && bunx tsc --noEmit && echo TSC_OK && AGENT_HOST_ISOLATION=1 bun test $tests 2>&1"
