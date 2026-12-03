#!/usr/bin/env bash
# The 01a223a2 meetings rig (task 01a223a2 v3 stage 4). Run ON THE RIG HOST,
# next to a per-worktree dev BEAM. See README.md for the order.
#
#   rig.sh media-up          dev media server in its own named container
#   rig.sh wire              point the dev BEAM at it (in that BEAM's own VM)
#   rig.sh stub-up [--fail|--hang]   stub_model.py in its own named container
#   rig.sh chrome-up         headless Chrome with fake media devices
#   rig.sh rpc '<elixir>'    evaluate code inside the dev BEAM's VM
#   rig.sh down              remove ONLY what this rig created
#
# Required env: DEV_CONTAINER (dev-platform-<worktree>), DEV_PORT.
# Every container is named rig-01a223a2-*. The media key pair is generated
# per run into $RIG_DIR (mode 700) and is never printed; MEETING_AGENT_TOKEN
# lives only inside the dev VM and is read there by NAME.
set -euo pipefail

KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$KIT/../../../../.." && pwd)"
# The rig host's LAN address (where the dev BEAM publishes its port).
RIG_HOST_IP="${RIG_HOST_IP:?set RIG_HOST_IP to the rig host LAN address}"
RIG_DIR="${RIG_DIR:-$HOME/rig-01a223a2}"
MEDIA_PORT="${MEDIA_PORT:-7880}"
MEDIA_TCP_PORT="${MEDIA_TCP_PORT:-7881}"
MEDIA_UDP_PORT="${MEDIA_UDP_PORT:-7882}"
STUB_PORT="${STUB_PORT:-18080}"
CHROME_PORT="${CHROME_PORT:-19222}"
CHROME2_PORT="${CHROME2_PORT:-19224}"
DEV_PROXY_PORT="${DEV_PROXY_PORT:-14033}"
PROXY_IMAGE="${PROXY_IMAGE:-docker.io/alpine/socat:latest}"
STUB_IMAGE="${STUB_IMAGE:-docker.io/library/python:3.12-slim}"
CHROME_IMAGE="${CHROME_IMAGE:-docker.io/chromedp/headless-shell:latest}"
# The dev BEAM's container reaches the rig host's network by this name, not by
# the rig host's LAN address (which, inside the container, is the container itself).
# The rig's Chrome maps the same name to the rig host's loopback, so the one media url
# the dev BEAM hands out works for its own API calls and for the browser.
DEV_HOST_NAME="${DEV_HOST_NAME:-host.containers.internal}"

MEDIA_CTR=rig-01a223a2-media
STUB_CTR=rig-01a223a2-stub
CHROME_CTR=rig-01a223a2-chrome
CHROME2_CTR=rig-01a223a2-chrome2
PROXY_CTR=rig-01a223a2-devproxy
TRANSCRIBER_CTR=rig-01a223a2-transcriber

log() { echo "[rig] $*" >&2; }
die() { log "$*"; exit 1; }

# The media server image is the one the installer pins for the single-host
# Service; its CLI image is the same project's "-cli" image. Derived, so no
# product name is written in this kit.
media_server_image() {
  if [ -n "${MEDIA_SERVER_IMAGE:-}" ]; then echo "$MEDIA_SERVER_IMAGE"; return; fi
  grep -oE 'docker\.io/[a-z0-9]+/[a-z0-9]+-server:v[0-9.]+' \
    "$REPO_ROOT/deployment/installer/burrow_install/registry.py" | head -1
}

media_cli_image() {
  if [ -n "${MEDIA_CLI_IMAGE:-}" ]; then echo "$MEDIA_CLI_IMAGE"; return; fi
  local server
  server="$(media_server_image)"
  echo "${server%-server:*}-cli:latest"
}

need_dev() {
  [ -n "${DEV_CONTAINER:-}" ] || die "set DEV_CONTAINER (dev-platform-<worktree>)"
  [ -n "${DEV_PORT:-}" ] || die "set DEV_PORT (the port the dev BEAM's spawn printed)"
}

port_free() {
  local proto=$1 port=$2
  ! ss -H -l"${proto}"n "sport = :$port" 2>/dev/null | grep -q .
}

# Pull an image only when missing, and record it, so `down` untags only what
# this rig added.
ensure_image() {
  local image=$1
  if ! podman image exists "$image"; then
    log "pulling $image (recorded for teardown)"
    podman pull -q "$image" >/dev/null
    echo "$image" >>"$RIG_DIR/pulled-images"
  fi
}

rand_hex() { head -c "$1" /dev/urandom | od -An -tx1 | tr -d ' \n'; }

cmd_media_up() {
  need_dev
  mkdir -p "$RIG_DIR" && chmod 700 "$RIG_DIR"
  podman container exists "$MEDIA_CTR" && die "$MEDIA_CTR already exists; run down first"
  port_free t "$MEDIA_PORT" || die "tcp $MEDIA_PORT is in use on the rig host (another rig?)"
  port_free t "$MEDIA_TCP_PORT" || die "tcp $MEDIA_TCP_PORT is in use on the rig host"
  port_free u "$MEDIA_UDP_PORT" || die "udp $MEDIA_UDP_PORT is in use on the rig host"

  local key secret image
  key="rig$(rand_hex 6)"
  secret="$(rand_hex 32)"
  image="$(media_server_image)"
  [ -n "$image" ] || die "could not read the media server image from registry.py"
  ensure_image "$image"

  umask 077
  cat >"$RIG_DIR/media.yaml" <<YAML
port: $MEDIA_PORT
bind_addresses: ["0.0.0.0"]
rtc:
  tcp_port: $MEDIA_TCP_PORT
  udp_port: $MEDIA_UDP_PORT
  use_external_ip: false
  node_ip: $RIG_HOST_IP
keys:
  $key: $secret
webhook:
  api_key: $key
  urls:
    - http://$RIG_HOST_IP:$DEV_PORT/api/webhooks/livekit
logging:
  level: info
YAML
  # The names the media CLI reads; values stay in this file.
  cat >"$RIG_DIR/media.env" <<ENV
LIVEKIT_URL=ws://$RIG_HOST_IP:$MEDIA_PORT
LIVEKIT_API_KEY=$key
LIVEKIT_API_SECRET=$secret
ENV
  podman run -d --name "$MEDIA_CTR" --network host \
    -v "$RIG_DIR/media.yaml:/etc/rig-media.yaml:ro,Z" \
    "$image" --config /etc/rig-media.yaml >/dev/null
  log "$MEDIA_CTR up on $RIG_HOST_IP:$MEDIA_PORT (tcp $MEDIA_TCP_PORT, udp $MEDIA_UDP_PORT)"
}

# Evaluate Elixir inside the dev BEAM's own VM (its PubSub, ETS and app env),
# over distribution from a throwaway node in the same container.
cmd_rpc() {
  need_dev
  local code=${1:?usage: rig.sh rpc '<elixir>'}
  podman exec -i "$DEV_CONTAINER" sh -c 'cat > /tmp/rig_rpc.exs' <<'EXS'
{:ok, host} = :inet.gethostname()
node = :"#{System.get_env("RIG_NODE", "dev")}@#{host}"
true = Node.connect(node)
{result, _} = :erpc.call(node, Code, :eval_string, [System.fetch_env!("RIG_CODE")], 60_000)
if is_binary(result), do: IO.puts(result), else: IO.inspect(result, limit: 50)
EXS
  podman exec -e RIG_CODE="$code" "$DEV_CONTAINER" \
    sh -c 'cd /tmp && elixir --sname "rig$$" /tmp/rig_rpc.exs'
}

# Point the dev BEAM at the rig's media server and give it a MEETING_AGENT_TOKEN,
# inside its VM. The key file is copied in, read and deleted in one call.
cmd_wire() {
  need_dev
  [ -f "$RIG_DIR/media.env" ] || die "run media-up first"
  podman cp "$RIG_DIR/media.env" "$DEV_CONTAINER:/tmp/rig-media.env"
  cmd_rpc '
    path = "/tmp/rig-media.env"
    env =
      path
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Map.new(fn line -> [k, v] = String.split(line, "=", parts: 2); {k, v} end)
    File.rm!(path)
    Application.put_env(:platform, :livekit,
      url: "ws://'"$DEV_HOST_NAME:$MEDIA_PORT"'",
      api_key: env["LIVEKIT_API_KEY"],
      api_secret: env["LIVEKIT_API_SECRET"]
    )
    if System.get_env("MEETING_AGENT_TOKEN") in [nil, ""] do
      System.put_env("MEETING_AGENT_TOKEN", Base.url_encode64(:crypto.strong_rand_bytes(24)))
    end
    Platform.Meetings.Readiness.Cache.clear()
    "wired: media url set, key pair set, MEETING_AGENT_TOKEN present"
  ' | tail -1
}

cmd_stub_up() {
  mkdir -p "$RIG_DIR" && chmod 700 "$RIG_DIR"
  podman rm -f "$STUB_CTR" >/dev/null 2>&1 || true
  port_free t "$STUB_PORT" || die "tcp $STUB_PORT is in use on the rig host"
  ensure_image "$STUB_IMAGE"
  podman run -d --name "$STUB_CTR" --network host \
    -v "$KIT/stub_model.py:/rig/stub_model.py:ro,Z" \
    "$STUB_IMAGE" python3 -I /rig/stub_model.py --host 0.0.0.0 --port "$STUB_PORT" "$@" >/dev/null
  log "$STUB_CTR up on $RIG_HOST_IP:$STUB_PORT ${*:-(answers)}"
}

cmd_chrome_up() {
  need_dev
  mkdir -p "$RIG_DIR" && chmod 700 "$RIG_DIR"
  ensure_image "$CHROME_IMAGE"
  # One Chrome per person: a second browser context in one headless Chrome
  # hangs after it joins a call (review round 1), so person B gets their own.
  local ctr port
  for pair in "$CHROME_CTR:$CHROME_PORT" "$CHROME2_CTR:$CHROME2_PORT"; do
    ctr=${pair%%:*}
    port=${pair##*:}
    podman container exists "$ctr" && die "$ctr already exists; run down first"
    port_free t "$port" || die "tcp $port is in use on the rig host"
    podman run -d --name "$ctr" --network host \
      --entrypoint /headless-shell/headless-shell "$CHROME_IMAGE" \
      --no-sandbox --remote-debugging-address=127.0.0.1 --remote-debugging-port="$port" \
      --remote-allow-origins='*' --use-fake-device-for-media-stream \
      --use-fake-ui-for-media-stream --autoplay-policy=no-user-gesture-required \
      --user-data-dir="/tmp/$ctr-profile" \
      --host-resolver-rules="MAP $DEV_HOST_NAME 127.0.0.1" >/dev/null
  done
  # Camera and microphone need a secure context, and a plain-http LAN origin
  # is not one; loopback is. So the rig's pages load the dev server through
  # a loopback forward (this headless build ignores the insecure-origin flag).
  podman container exists "$PROXY_CTR" && die "$PROXY_CTR already exists; run down first"
  port_free t "$DEV_PROXY_PORT" || die "tcp $DEV_PROXY_PORT is in use on the rig host"
  ensure_image "$PROXY_IMAGE"
  podman run -d --name "$PROXY_CTR" --network host "$PROXY_IMAGE" \
    "TCP-LISTEN:$DEV_PROXY_PORT,bind=127.0.0.1,fork,reuseaddr" "TCP:$RIG_HOST_IP:$DEV_PORT" >/dev/null
  log "$CHROME_CTR (person A) CDP on 127.0.0.1:$CHROME_PORT, $CHROME2_CTR (person B) on 127.0.0.1:$CHROME2_PORT (rig host loopback; tunnel to reach them)"
  log "$PROXY_CTR up: pages load the dev server at http://127.0.0.1:$DEV_PROXY_PORT"
}

cmd_down() {
  for ctr in "$TRANSCRIBER_CTR" "$PROXY_CTR" "$CHROME_CTR" "$CHROME2_CTR" "$STUB_CTR" "$MEDIA_CTR"; do
    if podman rm -f "$ctr" >/dev/null 2>&1; then log "removed $ctr"; fi
  done
  if [ -f "$RIG_DIR/pulled-images" ]; then
    # podman reads no stdin here, so the loop sees every recorded image.
    while read -r image; do
      if podman rmi "$image" >/dev/null 2>&1 </dev/null; then
        log "untagged $image (this rig pulled it)"
      fi
    done < <(sort -u "$RIG_DIR/pulled-images")
  fi
  rm -rf "$RIG_DIR"
  log "rig down; the dev BEAM and its database are the spawn script's to tear down"
}

case "${1:-}" in
  media-up) cmd_media_up ;;
  wire) cmd_wire ;;
  stub-up) shift; cmd_stub_up "$@" ;;
  chrome-up) cmd_chrome_up ;;
  rpc) shift; cmd_rpc "$@" ;;
  down) cmd_down ;;
  # Sourced by transcriber_sim.sh for its names and helpers.
  __lib) ;;
  *) sed -n '2,15p' "$0"; exit 2 ;;
esac
